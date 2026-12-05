#!/usr/bin/env bash
# Test watchdog.sh against a fake nvidia-smi temperature, a fake /proc/meminfo and a fake docker,
# so a trip can be exercised without heating anything or stopping a real container.
# shellcheck disable=SC2016  # single-quoted bash -c bodies
set -uo pipefail
# shellcheck source=tests/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
WD="$REPO_DIR/scripts/watchdog.sh"
export MEMINFO="$TMP/meminfo" WATCH_INTERVAL=1
mem() { printf 'MemTotal:       127535000 kB\nMemAvailable:   %s kB\n' "$(( $1 * 1024 ))" > "$MEMINFO"; }
start() { set_container qwen4-35b-a3b-fp8 running; rm -f "$LOG_DIR/watchdog.log" "$FAKE/docker.log"; }

echo "== watchdog.sh"
mem 20800; echo 46 > "$FAKE/temp"; start
out="$("$WD" --once)"
check "--once prints temperature and memory" bash -c 'grep -q "gpu temp:      46 C" <<< "$1" && grep -q "20800 MiB" <<< "$1"' _ "$out"
check "--once stops nothing" bash -c '! grep -q "docker stop" "$1" 2>/dev/null' _ "$FAKE/docker.log"

# below both limits: keeps watching until killed
echo 84 > "$FAKE/temp"; start
timeout 2 "$WD" >/dev/null; rc=$?
check "84 C with LIMIT_C=85 keeps running (rc 124)" test "$rc" -eq 124
check "container still running after 84 C" container_is qwen4-35b-a3b-fp8 running
check "readings logged" grep -q "temp=84 avail_mib=20800" "$LOG_DIR/watchdog.log"

# at the limit: docker stop, exit 0
echo 85 > "$FAKE/temp"; start
timeout 5 "$WD" >/dev/null; rc=$?
check "85 C trips: exit 0" test "$rc" -eq 0
check "85 C trip stopped the container" container_is qwen4-35b-a3b-fp8 exited
check "trip logged as BREACH" grep -q "BREACH temp=85" "$LOG_DIR/watchdog.log"

# memory floor (12700 MiB): 12699 trips, 12700 does not
echo 50 > "$FAKE/temp"; mem 12700; start
timeout 2 "$WD" >/dev/null; rc=$?
check "12700 MiB available does not trip" test "$rc" -eq 124
mem 12411; start
timeout 5 "$WD" >/dev/null; rc=$?
check "12411 MiB (the Dec 4 reading) trips" bash -c '[[ $1 -eq 0 ]] && grep -q "BREACH temp=50 avail_mib=12411" "$2"' _ "$rc" "$LOG_DIR/watchdog.log"

# pause file: logs but does not stop
mem 12000; echo 90 > "$FAKE/temp"; start; touch "$PAUSE_FILE"
timeout 2 "$WD" >/dev/null; rc=$?
check "paused: still running after a breach" bash -c '[[ $1 -eq 124 ]]' _ "$rc"
check "paused: container not stopped" container_is qwen4-35b-a3b-fp8 running
check "paused: logged PAUSED" grep -q "PAUSED would stop" "$LOG_DIR/watchdog.log"
rm -f "$PAUSE_FILE"; mem 20000

# unreadable temperature five times in a row: stop (fail safe)
echo bad > "$FAKE/temp"; start
timeout 10 "$WD" >/dev/null; rc=$?
check "no temperature for 5 readings: stops" bash -c '[[ $1 -eq 0 ]] && grep -q "BREACH no GPU temperature" "$2"' _ "$rc" "$LOG_DIR/watchdog.log"

# container never appears
echo 50 > "$FAKE/temp"; set_container qwen4-35b-a3b-fp8 exited
WAIT_SECS=2 timeout 10 "$WD" >/dev/null; rc=$?
check "container never running: exit 1" test "$rc" -eq 1

# container stops by itself: watchdog exits 0
start
( "$WD" >/dev/null ) & pid=$!
/bin/sleep 0.5; set_container qwen4-35b-a3b-fp8 exited
wait "$pid"; rc=$?
check "container stopped elsewhere: watchdog exits 0" bash -c '[[ $1 -eq 0 ]] && grep -q "no longer running" "$2"' _ "$rc" "$LOG_DIR/watchdog.log"

check "non-numeric LIMIT_C rejected" bash -c '! LIMIT_C=hot "$1" --once >/dev/null 2>&1' _ "$WD"
check "zero WATCH_INTERVAL rejected" bash -c '! WATCH_INTERVAL=0 "$1" --once >/dev/null 2>&1' _ "$WD"
finish
