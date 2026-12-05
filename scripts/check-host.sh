#!/usr/bin/env bash
# shellcheck disable=SC2015  # "test && ok || fail" is intended: ok/info/warn always return 0
# Read-only preflight for running Qwen4-35B-A3B-FP8 with vLLM on an NVIDIA DGX Spark (GB10).
# Changes nothing. Prints one line per check (OK / WARN / FAIL / INFO) and a final
# "RESULT: ready" or "RESULT: not ready". Exit code 0 when there is no FAIL.
#
# Usage: scripts/check-host.sh
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/common.sh
source "$SCRIPT_DIR/common.sh"
MIN_MEM_GIB="${MIN_MEM_GIB:-110}"
MIN_FREE_GIB="${MIN_FREE_GIB:-70}"
MEMINFO="${MEMINFO:-/proc/meminfo}"   # overridable for tests

fails=0
ok()   { printf 'OK    %s\n' "$*"; }
warn() { printf 'WARN  %s\n' "$*"; }
fail() { printf 'FAIL  %s\n' "$*"; fails=$((fails + 1)); }
info() { printf 'INFO  %s\n' "$*"; }

arch="$(uname -m)"
[[ "$arch" == "aarch64" ]] && ok "CPU architecture $arch" || fail "CPU architecture is $arch; the DGX Spark image is arm64 (aarch64)"

if command -v nvidia-smi >/dev/null 2>&1 && gpu="$(nvidia-smi --query-gpu=name,driver_version --format=csv,noheader 2>/dev/null | head -1)" && [[ -n "$gpu" ]]; then
  if [[ "$gpu" == *GB10* ]]; then ok "GPU: $gpu"; else warn "GPU: $gpu (this recipe was tested on a GB10 only)"; fi
  t="$(nvidia-smi --query-gpu=temperature.gpu --format=csv,noheader,nounits 2>/dev/null | head -1 | tr -d ' ')"
  if [[ "$t" =~ ^[0-9]+$ ]]; then
    (( t < LIMIT_C )) && ok "GPU temperature $t C (watchdog limit $LIMIT_C C)" || fail "GPU temperature $t C is at or above the $LIMIT_C C limit"
  else
    warn "could not read GPU temperature (the watchdog needs it)"
  fi
else
  fail "nvidia-smi missing or not working (NVIDIA driver not loaded?)"
fi

mem_kb="$(awk '/^MemTotal:/ { print $2 }' "$MEMINFO")"
avail_mib="$(awk '/^MemAvailable:/ { print int($2 / 1024) }' "$MEMINFO")"
mem_gib=$(( mem_kb / 1048576 ))
(( mem_gib >= MIN_MEM_GIB )) && ok "memory ${mem_gib} GiB total" || fail "memory ${mem_gib} GiB total; need about ${MIN_MEM_GIB} GiB (128 GB unified)"
info "MemAvailable now ${avail_mib} MiB (watchdog floor ${MEM_FLOOR_MIB} MiB)"

if ! command -v docker >/dev/null 2>&1; then
  fail "docker not installed"
elif ! docker info >/dev/null 2>&1; then
  fail "docker not reachable as $(id -un) (add the user to the docker group, then log in again)"
else
  ok "docker $(docker version --format '{{.Server.Version}}' 2>/dev/null) reachable"
  runtimes="$(docker info --format '{{json .Runtimes}}' 2>/dev/null)"
  cdi="$(docker info --format '{{json .CDISpecDirs}}' 2>/dev/null)"
  if [[ "$runtimes" == *nvidia* ]] || command -v nvidia-ctk >/dev/null 2>&1; then
    ok "NVIDIA Container Toolkit present ($(nvidia-ctk --version 2>/dev/null | head -1 || echo 'runtime registered'))"
  elif [[ "$cdi" == *cdi* ]]; then
    warn "no nvidia runtime registered; CDI dirs exist, --gpus all may still work"
  else
    fail "NVIDIA Container Toolkit not found (docker --gpus all will fail)"
  fi
  if docker image inspect "$IMAGE" >/dev/null 2>&1; then
    a="$(docker image inspect -f '{{.Architecture}}' "$IMAGE")"
    [[ "$a" == "arm64" ]] && ok "image $IMAGE present (arm64)" || fail "image $IMAGE is $a, need arm64"
  else
    info "image $IMAGE not pulled yet (scripts/pull-image.sh)"
  fi
  state="$(docker inspect -f '{{.State.Status}}' "$CONTAINER_NAME" 2>/dev/null || echo missing)"
  info "container $CONTAINER_NAME: $state"
  for c in $CONFLICT_CONTAINERS; do
    cs="$(docker inspect -f '{{.State.Status}}' "$c" 2>/dev/null || echo missing)"
    if [[ "$cs" == "running" ]]; then
      fail "conflicting container $c is running (stop it before starting $CONTAINER_NAME)"
    else
      ok "conflicting container $c is $cs"
    fi
    rp="$(docker inspect -f '{{.HostConfig.RestartPolicy.Name}}' "$c" 2>/dev/null || true)"
    [[ "$rp" == "always" ]] && warn "$c has restart policy 'always' and will come back at boot (docker update --restart=no $c)"
  done
fi

if ss -Hltn "sport = :$PORT" 2>/dev/null | grep -q .; then
  if [[ "${state:-}" == "running" ]]; then
    ok "port $PORT in use by $CONTAINER_NAME"
  else
    fail "port $PORT is in use by something else (ss -ltnp 'sport = :$PORT')"
  fi
else
  ok "port $PORT free"
fi

snap="$(snapshot_dir)"
if [[ -f "$snap/config.json" ]]; then
  ok "model snapshot present: $snap ($(du -shL "$snap" 2>/dev/null | cut -f1))"
else
  mkdir_target="$HF_CACHE_DIR"; [[ -d "$mkdir_target" ]] || mkdir_target="$(dirname "$HF_CACHE_DIR")"
  free_gib="$(df -Pk "$mkdir_target" 2>/dev/null | awk 'NR==2 { printf "%d", $4 / 1048576 }')"
  if (( ${free_gib:-0} >= MIN_FREE_GIB )); then
    ok "model not downloaded yet; ${free_gib} GiB free for it (need ${MIN_FREE_GIB})"
  else
    fail "model not downloaded and only ${free_gib:-?} GiB free under $mkdir_target (need ${MIN_FREE_GIB})"
  fi
fi

for unit in qwen4-spark.service qwen4-spark-watchdog.service; do
  st="$(systemctl is-enabled "$unit" 2>/dev/null || true)"
  info "systemd $unit: ${st:-not installed}"
done
command -v hf >/dev/null 2>&1 && ok "hf CLI present" || info "hf CLI not found (needed only for scripts/download-model.sh)"
command -v python3 >/dev/null 2>&1 && ok "python3 present" || fail "python3 missing (smoke test and model verify need it)"

echo
if (( fails == 0 )); then echo "RESULT: ready"; exit 0; fi
echo "RESULT: not ready ($fails FAIL)"; exit 1
