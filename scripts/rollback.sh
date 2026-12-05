#!/usr/bin/env bash
# Roll back from the Qwen4 container to the server that ran before it.
#
# Stops CONTAINER_NAME (and sets its restart policy to "no" so docker will not bring it back),
# then starts ROLLBACK_CONTAINER with restart policy "unless-stopped" and waits for its API on
# PORT. If ROLLBACK_CONTAINER no longer exists and ROLLBACK_RUN_SCRIPT is set, that script is
# run to recreate it. Nothing is deleted: the Qwen4 container stays for a roll-forward
# (scripts/run-server.sh starts it again).
#
# Usage:
#   ROLLBACK_CONTAINER=<old-container> scripts/rollback.sh [--dry-run]
# Settings: ROLLBACK_CONTAINER (required), ROLLBACK_RUN_SCRIPT, ROLLBACK_WAIT_SECS (default 600).
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/common.sh
source "$SCRIPT_DIR/common.sh"
ROLLBACK_CONTAINER="${ROLLBACK_CONTAINER:-}"
ROLLBACK_RUN_SCRIPT="${ROLLBACK_RUN_SCRIPT:-}"
ROLLBACK_WAIT_SECS="${ROLLBACK_WAIT_SECS:-600}"

die() { echo "rollback: $*" >&2; exit 1; }
say() { echo "rollback: $*"; }

DRY=0
case "${1:-}" in
  "") ;;
  --dry-run) DRY=1 ;;
  -h|--help) sed -n '2,12p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 0 ;;
  *) die "unknown argument: $1 (try --help)" ;;
esac
[[ -n "$ROLLBACK_CONTAINER" ]] || die "set ROLLBACK_CONTAINER to the name of the previous server's container"
[[ "$ROLLBACK_CONTAINER" != "$CONTAINER_NAME" ]] || die "ROLLBACK_CONTAINER is the same as CONTAINER_NAME"

run() { if (( DRY == 1 )); then echo "would run: $*"; else "$@" >/dev/null; fi; }
exists() { docker inspect "$1" >/dev/null 2>&1; }

if exists "$CONTAINER_NAME"; then
  say "stopping $CONTAINER_NAME"
  run docker update --restart=no "$CONTAINER_NAME"
  run docker stop "$CONTAINER_NAME"
else
  say "$CONTAINER_NAME does not exist; nothing to stop"
fi

if exists "$ROLLBACK_CONTAINER"; then
  say "starting $ROLLBACK_CONTAINER"
  run docker update --restart=unless-stopped "$ROLLBACK_CONTAINER"
  run docker start "$ROLLBACK_CONTAINER"
elif [[ -n "$ROLLBACK_RUN_SCRIPT" ]]; then
  [[ -f "$ROLLBACK_RUN_SCRIPT" ]] || die "ROLLBACK_RUN_SCRIPT not found: $ROLLBACK_RUN_SCRIPT"
  say "$ROLLBACK_CONTAINER is missing; recreating it with $ROLLBACK_RUN_SCRIPT"
  if (( DRY == 1 )); then echo "would run: bash $ROLLBACK_RUN_SCRIPT"; else bash "$ROLLBACK_RUN_SCRIPT"; fi
else
  die "$ROLLBACK_CONTAINER does not exist and ROLLBACK_RUN_SCRIPT is not set"
fi

if (( DRY == 1 )); then say "dry run: would now wait for http://127.0.0.1:$PORT/v1/models"; exit 0; fi

say "waiting for http://127.0.0.1:$PORT/v1/models (up to ${ROLLBACK_WAIT_SECS}s)"
waited=0
until curl -fsS -m 5 "http://127.0.0.1:$PORT/v1/models" >/dev/null 2>&1; do
  (( waited >= ROLLBACK_WAIT_SECS )) && die "previous server did not answer within ${ROLLBACK_WAIT_SECS}s; check: docker logs --tail 80 $ROLLBACK_CONTAINER"
  sleep 5; waited=$((waited + 5))
done
say "previous server is answering: $(curl -fsS -m 5 "http://127.0.0.1:$PORT/v1/models")"
if systemctl is-enabled qwen4-spark.service >/dev/null 2>&1; then
  say "NOTE: qwen4-spark.service is enabled and would start $CONTAINER_NAME again at boot"
  say "      (its conflict check refuses while $ROLLBACK_CONTAINER runs). To make the rollback permanent:"
  say "      sudo systemctl disable qwen4-spark.service qwen4-spark-watchdog.service"
fi
say "clients must switch their model id back to the previous server's served name"
