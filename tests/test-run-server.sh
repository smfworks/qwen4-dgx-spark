#!/usr/bin/env bash
# Test run-server.sh against fake docker/ss/curl/nvidia-smi (see tests/lib.sh).
# The golden file is the exact docker run we used on our DGX Spark on 2026-12-04, with the home
# directory replaced by /home/spark-user.
# shellcheck disable=SC2016  # single-quoted bash -c bodies
set -uo pipefail
# shellcheck source=tests/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
RS="$REPO_DIR/scripts/run-server.sh"
SNAP_REV=4d35041fcd017a5608bd83bb65388757919d029c
reset() { rm -f "$FAKE"/c_* "$FAKE"/*.log "$FAKE/api_up" "$FAKE/port_busy"; }

echo "== run-server.sh"
HF_CACHE_DIR=/home/spark-user/.cache/huggingface VLLM_CACHE_DIR=/home/spark-user/.cache/vllm-qwen4 \
  "$RS" --print-cmd > "$TMP/print.txt"
check "--print-cmd matches our live docker run exactly" diff -u "$REPO_DIR/tests/golden/live-docker-run.txt" "$TMP/print.txt"
EXTRA_VLLM_ARGS="--language-model-only --foo 1" "$RS" --print-cmd > "$TMP/extra.txt"
check "EXTRA_VLLM_ARGS appended at the end" bash -c 'tail -3 "$1" | tr "\n" " " | grep -qx -- "--language-model-only --foo 1 "' _ "$TMP/extra.txt"
check "bad PORT rejected" bash -c '! PORT=abc "$1" --print-cmd 2>/dev/null' _ "$RS"
check "bad GPU_MEMORY_UTILIZATION rejected" bash -c '! GPU_MEMORY_UTILIZATION=1.5 "$1" --print-cmd 2>/dev/null' _ "$RS"
check "unknown argument rejected" bash -c '! "$1" --bogus 2>/dev/null' _ "$RS"

# missing container, missing model
reset
out="$("$RS" --no-wait 2>&1)"; rc=$?
check "missing model: exits non-zero" test "$rc" -ne 0
check "missing model: points at download-model.sh" grep -q "download-model.sh" <<< "$out"

# missing container, model present: creates it and waits until the API answers
make_snapshot "$HF_CACHE_DIR" Qwen/Qwen4-35B-A3B-FP8 "$SNAP_REV" >/dev/null
reset; touch "$FAKE/api_up"
out="$("$RS" 2>&1)"; rc=$?
check "create: exit 0" test "$rc" -eq 0
check "create: docker run issued" grep -q "^docker run -d --name qwen4-35b-a3b-fp8" "$FAKE/docker.log"
check "create: waited for readiness" grep -q "ready:" <<< "$out"
check "create: vLLM cache dir made" test -d "$VLLM_CACHE_DIR"

# already running: no start, no run
reset; set_container qwen4-35b-a3b-fp8 running; touch "$FAKE/api_up"
out="$("$RS" 2>&1)"; rc=$?
check "running: exit 0 and says so" bash -c '[[ $1 -eq 0 ]] && grep -q "already running" <<< "$2"' _ "$rc" "$out"
check "running: no docker start/run" bash -c '! grep -Eq "^docker (start|run)" "$1"' _ "$FAKE/docker.log"

# stopped: docker start
reset; set_container qwen4-35b-a3b-fp8 exited
"$RS" --no-wait >/dev/null 2>&1; rc=$?
check "stopped: started with docker start" bash -c '[[ $1 -eq 0 ]] && grep -q "^docker start qwen4-35b-a3b-fp8" "$2"' _ "$rc" "$FAKE/docker.log"

# conflict container running: refuse
reset; set_container qwen4-35b-a3b-fp8 exited; set_container qwen38-flash-next-tf running
out="$(CONFLICT_CONTAINERS="qwen38-flash-next-tf" "$RS" --no-wait 2>&1)"; rc=$?
check "conflict: refused" bash -c '[[ $1 -ne 0 ]] && grep -q "conflicting container .qwen38-flash-next-tf." <<< "$2"' _ "$rc" "$out"
check "conflict: nothing started" bash -c '! grep -q "^docker start" "$1"' _ "$FAKE/docker.log"

# port held by something else: refuse
reset; set_container qwen4-35b-a3b-fp8 exited; touch "$FAKE/port_busy"
out="$("$RS" --no-wait 2>&1)"; rc=$?
check "port busy: refused" bash -c '[[ $1 -ne 0 ]] && grep -q "port 8888 is already in use" <<< "$2"' _ "$rc" "$out"

# recreate: rm -f then run
reset; set_container qwen4-35b-a3b-fp8 exited
"$RS" --recreate --no-wait >/dev/null 2>&1
check "recreate: removed then ran" bash -c 'grep -n "" "$1" | grep -E "docker (rm -f|run)" | head -2 | grep -q "rm -f" && grep -q "^docker run" "$1"' _ "$FAKE/docker.log"

# boot: waits for docker + GPU, starts, does not wait for the API
reset; set_container qwen4-35b-a3b-fp8 exited
out="$("$RS" --boot 2>&1)"; rc=$?
check "boot: exit 0 without API" test "$rc" -eq 0
check "boot: no readiness wait" bash -c '! grep -q "waiting for" <<< "$1"' _ "$out"
touch "$FAKE/docker_down"
check "boot: docker never ready fails" bash -c '! "$1" --boot 2>/dev/null' _ "$RS"
rm -f "$FAKE/docker_down"

# container dies while waiting
reset; set_container qwen4-35b-a3b-fp8 exited
out="$(READY_WAIT_SECS=10 "$RS" 2>&1 & pid=$!; /bin/sleep 0.3; echo exited > "$FAKE/c_qwen4-35b-a3b-fp8"; wait $pid)"; rc=$?
check "dies while waiting: error mentions docker logs" bash -c '[[ $1 -ne 0 ]] && grep -q "docker logs" <<< "$2"' _ "$rc" "$out"

# status
reset; set_container qwen4-35b-a3b-fp8 running; touch "$FAKE/api_up"
check "status: running and api up" bash -c '"$1" --status | tr "\n" " " | grep -q "(running) api: up"' _ "$RS"

finish
