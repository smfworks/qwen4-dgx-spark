#!/usr/bin/env bash
# Thermal and memory watchdog for the Qwen4 vLLM container.
#
# Every WATCH_INTERVAL seconds (default 3) it reads the GPU temperature (nvidia-smi) and
# MemAvailable (/proc/meminfo). If the GPU reaches LIMIT_C (default 85) or MemAvailable falls
# below MEM_FLOOR_MIB (default 12700 MiB, about 12.4 GiB), it runs "docker stop" on
# CONTAINER_NAME and exits 0. Nothing restarts the model after a trip: a person decides.
#
# While PAUSE_FILE exists it keeps logging but never stops anything. Create it before a big
# download or copy that will squeeze page cache (scripts/download-model.sh does this for you):
# on our box the previous watchdog stopped the old server during the Qwen4 weight download.
#
# Usage:
#   scripts/watchdog.sh          wait for the container (up to WAIT_SECS, default 360), then watch it
#   scripts/watchdog.sh --once   print one reading and what would happen, change nothing, exit 0
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/common.sh
source "$SCRIPT_DIR/common.sh"
WAIT_SECS="${WAIT_SECS:-360}"
MEMINFO="${MEMINFO:-/proc/meminfo}"   # overridable for tests

die() { echo "watchdog: $*" >&2; exit 1; }

ONCE=0
case "${1:-}" in
  "") ;;
  --once) ONCE=1 ;;
  -h|--help) sed -n '2,16p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 0 ;;
  *) die "unknown argument: $1 (try --help)" ;;
esac

[[ "$LIMIT_C" =~ ^[0-9]+$ ]] || die "LIMIT_C must be an integer, got '$LIMIT_C'"
[[ "$MEM_FLOOR_MIB" =~ ^[0-9]+$ ]] || die "MEM_FLOOR_MIB must be an integer, got '$MEM_FLOOR_MIB'"
[[ "$WATCH_INTERVAL" =~ ^[1-9][0-9]*$ ]] || die "WATCH_INTERVAL must be a positive integer, got '$WATCH_INTERVAL'"

read_temp() {
  local t
  t="$(nvidia-smi --query-gpu=temperature.gpu --format=csv,noheader,nounits 2>/dev/null | head -1 | tr -d ' ')"
  [[ "$t" =~ ^[0-9]+$ ]] || return 1
  echo "$t"
}
read_avail_mib() { awk '/^MemAvailable:/ { print int($2 / 1024) }' "$MEMINFO"; }
running() { [[ "$(docker inspect -f '{{.State.Running}}' "$CONTAINER_NAME" 2>/dev/null || true)" == "true" ]]; }
stamp() { date -Is; }

if (( ONCE == 1 )); then
  t="$(read_temp || echo '?')"
  a="$(read_avail_mib)"
  echo "container:     $CONTAINER_NAME ($(running && echo running || echo 'not running'))"
  echo "gpu temp:      $t C (stop at >= $LIMIT_C C)"
  echo "mem available: $a MiB (stop below $MEM_FLOOR_MIB MiB)"
  echo "pause file:    $PAUSE_FILE ($([[ -e "$PAUSE_FILE" ]] && echo 'PRESENT: watchdog would only log' || echo absent))"
  echo "log:           $LOG_DIR/watchdog.log"
  exit 0
fi

mkdir -p "$LOG_DIR"
LOG="$LOG_DIR/watchdog.log"
log() { echo "$(stamp) $*" | tee -a "$LOG"; }

waited=0
until running; do
  if (( waited >= WAIT_SECS )); then
    log "container $CONTAINER_NAME not running after ${WAIT_SECS}s; exiting 1"
    exit 1
  fi
  sleep 2; waited=$((waited + 2))
done

log "watching $CONTAINER_NAME (stop if GPU >= ${LIMIT_C} C or MemAvailable < ${MEM_FLOOR_MIB} MiB; pause file $PAUSE_FILE)"
bad_reads=0
while running; do
  a="$(read_avail_mib)"
  if ! t="$(read_temp)"; then
    bad_reads=$((bad_reads + 1))
    log "WARN could not read GPU temperature ($bad_reads in a row)"
    if (( bad_reads >= 5 )); then
      log "BREACH no GPU temperature for 5 readings: docker stop $CONTAINER_NAME"
      docker stop "$CONTAINER_NAME" >/dev/null
      exit 0
    fi
    sleep "$WATCH_INTERVAL"; continue
  fi
  bad_reads=0
  echo "$(date +%T) temp=$t avail_mib=$a" >> "$LOG"
  if (( t >= LIMIT_C || a < MEM_FLOOR_MIB )); then
    if [[ -e "$PAUSE_FILE" ]]; then
      log "PAUSED would stop: temp=$t avail_mib=$a (pause file present)"
    else
      log "BREACH temp=$t avail_mib=$a: docker stop $CONTAINER_NAME"
      docker stop "$CONTAINER_NAME" >/dev/null
      exit 0
    fi
  fi
  sleep "$WATCH_INTERVAL"
done

log "container $CONTAINER_NAME is no longer running; exiting"
exit 0
