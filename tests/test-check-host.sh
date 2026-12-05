#!/usr/bin/env bash
# Test check-host.sh with fake uname, nvidia-smi, docker, ss and meminfo.
# shellcheck disable=SC2016  # single-quoted bash -c bodies
set -uo pipefail
# shellcheck source=tests/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
CH="$REPO_DIR/scripts/check-host.sh"
export MEMINFO="$TMP/meminfo" CONFLICT_CONTAINERS=qwen38-flash-next-tf
printf 'MemTotal:       127535000 kB\nMemAvailable:   21300000 kB\n' > "$MEMINFO"
echo arm64 > "$FAKE/image_arch"
make_snapshot "$HF_CACHE_DIR" Qwen/Qwen4-35B-A3B-FP8 4d35041fcd017a5608bd83bb65388757919d029c >/dev/null

echo "== check-host.sh"
set_container qwen4-35b-a3b-fp8 running; set_container qwen38-flash-next-tf exited; touch "$FAKE/port_busy"
out="$("$CH")"; rc=$?
check "healthy Spark: RESULT ready, exit 0" bash -c '[[ $1 -eq 0 ]] && grep -q "RESULT: ready" <<< "$2"' _ "$rc" "$out"
check "reports the GB10" grep -q "OK    GPU: NVIDIA GB10" <<< "$out"
check "port held by our container is OK" grep -q "OK    port 8888 in use by qwen4-35b-a3b-fp8" <<< "$out"

set_container qwen38-flash-next-tf running
out="$("$CH")"; rc=$?
check "conflicting container running: FAIL" bash -c '[[ $1 -ne 0 ]] && grep -q "FAIL  conflicting container qwen38-flash-next-tf is running" <<< "$2"' _ "$rc" "$out"
set_container qwen38-flash-next-tf exited

set_container qwen4-35b-a3b-fp8 exited
out="$("$CH")"; rc=$?
check "port held by something else: FAIL" bash -c '[[ $1 -ne 0 ]] && grep -q "FAIL  port 8888 is in use by something else" <<< "$2"' _ "$rc" "$out"
rm -f "$FAKE/port_busy"

echo x86_64 > "$FAKE/arch"
check "x86_64: FAIL" bash -c '"$1" | grep -q "FAIL  CPU architecture is x86_64"' _ "$CH"
rm -f "$FAKE/arch"

echo 85 > "$FAKE/temp"
check "GPU at 85 C: FAIL" bash -c '"$1" | grep -q "FAIL  GPU temperature 85 C"' _ "$CH"
rm -f "$FAKE/temp"

printf 'MemTotal:       65000000 kB\nMemAvailable:   21300000 kB\n' > "$MEMINFO"
check "64 GB machine: FAIL" bash -c '"$1" | grep -q "FAIL  memory 61 GiB total"' _ "$CH"
printf 'MemTotal:       127535000 kB\nMemAvailable:   21300000 kB\n' > "$MEMINFO"

touch "$FAKE/docker_down"
check "docker unreachable: FAIL" bash -c '"$1" | grep -q "FAIL  docker not reachable"' _ "$CH"
rm -f "$FAKE/docker_down"

touch "$FAKE/nvsmi_fail"
check "no NVIDIA driver: FAIL" bash -c '"$1" | grep -q "FAIL  nvidia-smi missing"' _ "$CH"
rm -f "$FAKE/nvsmi_fail"

check "never calls docker run/start/stop" bash -c '! grep -Eq "^docker (run|start|stop|rm|update|pull)" "$1"' _ "$FAKE/docker.log"
finish
