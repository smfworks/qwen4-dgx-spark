#!/usr/bin/env bash
# Create or start the Qwen4-35B-A3B-FP8 vLLM container on a DGX Spark.
#
# Usage:
#   scripts/run-server.sh               start the container (create it if missing), wait until it answers
#   scripts/run-server.sh --no-wait     same, but return as soon as docker has started it
#   scripts/run-server.sh --recreate    remove the existing container and create it again (after changing flags)
#   scripts/run-server.sh --boot        for the systemd unit: wait for docker and the GPU, then start without waiting
#   scripts/run-server.sh --print-cmd   print the exact "docker run" argument list, one per line, and exit
#   scripts/run-server.sh --status      print container state and whether the API answers
#
# Refuses to start if a container listed in CONFLICT_CONTAINERS is running, or if something
# other than our container already listens on PORT. Settings: see config/qwen4-spark.env.example.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/common.sh
source "$SCRIPT_DIR/common.sh"

die() { echo "run-server: $*" >&2; exit 1; }
say() { echo "run-server: $*"; }

MODE=up; WAIT=1
for a in "$@"; do
  case "$a" in
    --no-wait) WAIT=0 ;;
    --recreate) MODE=recreate ;;
    --boot) MODE=boot; WAIT=0 ;;
    --print-cmd) MODE=print ;;
    --status) MODE=status ;;
    -h|--help) sed -n '2,15p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) die "unknown argument: $a (try --help)" ;;
  esac
done

[[ "$PORT" =~ ^[0-9]+$ ]] || die "PORT must be a number, got '$PORT'"
[[ "$MAX_MODEL_LEN" =~ ^[0-9]+$ ]] || die "MAX_MODEL_LEN must be a number, got '$MAX_MODEL_LEN'"
[[ "$MAX_NUM_SEQS" =~ ^[0-9]+$ ]] || die "MAX_NUM_SEQS must be a number, got '$MAX_NUM_SEQS'"
[[ "$NUM_SPECULATIVE_TOKENS" =~ ^[0-9]+$ ]] || die "NUM_SPECULATIVE_TOKENS must be a number"
[[ "$GPU_MEMORY_UTILIZATION" =~ ^0?\.[0-9]+$|^1(\.0+)?$ ]] || die "GPU_MEMORY_UTILIZATION must be between 0 and 1, got '$GPU_MEMORY_UTILIZATION'"

build_args() {
  local spec
  spec="{\"method\":\"mtp\",\"num_speculative_tokens\":$NUM_SPECULATIVE_TOKENS,\"index_share_for_mtp_iteration\":true}"
  ARGS=(run -d
    --name "$CONTAINER_NAME"
    --restart unless-stopped
    --network host
    --ipc host
    --gpus all
    -v "$HF_CACHE_DIR:/root/.cache/huggingface"
    -v "$VLLM_CACHE_DIR:/root/.cache/vllm"
    --ulimit memlock=-1:-1
    --ulimit stack=67108864:67108864
    -e "VLLM_ENGINE_READY_TIMEOUT_S=$ENGINE_READY_TIMEOUT_S"
    -e HF_HUB_OFFLINE=1
    "$IMAGE"
    "$(container_snapshot_dir)"
    --served-model-name "$SERVED_MODEL_NAME"
    --host "$HOST"
    --port "$PORT"
    --trust-remote-code
    --enable-prefix-caching
    --tensor-parallel-size 1
    --max-model-len "$MAX_MODEL_LEN"
    --max-num-seqs "$MAX_NUM_SEQS"
    --kv-cache-dtype "$KV_CACHE_DTYPE"
    --attention-config.indexer_kv_dtype "$INDEXER_KV_DTYPE"
    --gpu-memory-utilization "$GPU_MEMORY_UTILIZATION"
    --disable-flashinfer-autotune
    --enable-auto-tool-choice
    --tool-call-parser "$TOOL_CALL_PARSER"
    --reasoning-parser "$REASONING_PARSER"
    --speculative-config "$spec")
  if [[ -n "$EXTRA_VLLM_ARGS" ]]; then
    local extra
    read -r -a extra <<< "$EXTRA_VLLM_ARGS"
    ARGS+=("${extra[@]}")
  fi
}

container_state() {
  # prints: running | stopped | missing
  local s
  if ! s="$(docker inspect -f '{{.State.Running}}' "$CONTAINER_NAME" 2>/dev/null)"; then
    echo missing
  elif [[ "$s" == "true" ]]; then
    echo running
  else
    echo stopped
  fi
}

port_in_use() { ss -Hltn "sport = :$PORT" 2>/dev/null | grep -q .; }
api_up() { curl -fsS -m 5 "http://127.0.0.1:$PORT/v1/models" >/dev/null 2>&1; }

check_conflicts() {
  local c
  for c in $CONFLICT_CONTAINERS; do
    if [[ "$(docker inspect -f '{{.State.Running}}' "$c" 2>/dev/null || true)" == "true" ]]; then
      die "conflicting container '$c' is running (it would fight for port $PORT and the unified memory). Stop it first: docker stop $c"
    fi
  done
}

wait_ready() {
  local waited=0
  say "waiting for http://127.0.0.1:$PORT/v1/models (up to ${READY_WAIT_SECS}s; a first start takes about 3-4 min, longer right after a download)"
  until api_up; do
    if [[ "$(container_state)" != "running" ]]; then
      die "container $CONTAINER_NAME stopped while starting; see: docker logs --tail 80 $CONTAINER_NAME"
    fi
    if (( waited >= READY_WAIT_SECS )); then
      die "no answer after ${READY_WAIT_SECS}s; see: docker logs --tail 80 $CONTAINER_NAME"
    fi
    sleep 5; waited=$((waited + 5))
    (( waited % 60 == 0 )) && say "still waiting (${waited}s)"
  done
  say "ready: $(curl -fsS -m 5 "http://127.0.0.1:$PORT/v1/models")"
}

create_container() {
  local snap
  snap="$(snapshot_dir)"
  [[ -f "$snap/config.json" ]] || die "model snapshot not found at $snap; run scripts/download-model.sh first"
  mkdir -p "$VLLM_CACHE_DIR"
  build_args
  say "creating $CONTAINER_NAME from $IMAGE"
  docker "${ARGS[@]}" >/dev/null
}

start_or_create() {
  check_conflicts
  local state
  state="$(container_state)"
  if [[ "$state" == "running" ]]; then
    say "$CONTAINER_NAME is already running"
    return 0
  fi
  if port_in_use; then
    die "port $PORT is already in use by something other than $CONTAINER_NAME (check: ss -ltnp 'sport = :$PORT'; docker ps)"
  fi
  if [[ "$state" == "stopped" ]]; then
    say "starting existing container $CONTAINER_NAME"
    docker start "$CONTAINER_NAME" >/dev/null
  else
    create_container
  fi
}

case "$MODE" in
  print)
    build_args
    printf '%s\n' docker "${ARGS[@]}"
    exit 0
    ;;
  status)
    echo "container: $CONTAINER_NAME ($(container_state))"
    if api_up; then echo "api: up on port $PORT"; else echo "api: not answering on port $PORT"; fi
    exit 0
    ;;
  boot)
    for _ in $(seq 1 60); do
      docker info >/dev/null 2>&1 && nvidia-smi >/dev/null 2>&1 && break
      sleep 2
    done
    docker info >/dev/null 2>&1 || die "docker is not ready"
    nvidia-smi >/dev/null 2>&1 || die "nvidia-smi is not ready"
    start_or_create
    ;;
  recreate)
    check_conflicts
    if [[ "$(container_state)" != "missing" ]]; then
      say "removing existing container $CONTAINER_NAME"
      docker rm -f "$CONTAINER_NAME" >/dev/null
    fi
    port_in_use && die "port $PORT is still in use after removing $CONTAINER_NAME"
    create_container
    ;;
  up)
    start_or_create
    ;;
esac

if (( WAIT == 1 )); then wait_ready; fi
