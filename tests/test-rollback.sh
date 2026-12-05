#!/usr/bin/env bash
# Test rollback.sh with fake docker, curl and systemctl.
# shellcheck disable=SC2016  # single-quoted bash -c bodies
set -uo pipefail
# shellcheck source=tests/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
RB="$REPO_DIR/scripts/rollback.sh"
export ROLLBACK_WAIT_SECS=5
reset() { rm -f "$FAKE"/c_* "$FAKE"/*.log "$FAKE/api_up" "$FAKE/sys_enabled"; }

echo "== rollback.sh"
check "ROLLBACK_CONTAINER is required" bash -c '! "$1" >/dev/null 2>&1 && "$1" 2>&1 | grep -q "set ROLLBACK_CONTAINER"' _ "$RB"
check "same name as CONTAINER_NAME refused" bash -c '! ROLLBACK_CONTAINER=qwen4-35b-a3b-fp8 "$1" >/dev/null 2>&1' _ "$RB"

reset; set_container qwen4-35b-a3b-fp8 running; set_container qwen38-flash-next-tf exited
out="$(ROLLBACK_CONTAINER=qwen38-flash-next-tf "$RB" --dry-run 2>&1)"; rc=$?
check "dry run: exit 0" test "$rc" -eq 0
check "dry run: lists the four docker actions" bash -c '[[ $(grep -c "would run: docker" <<< "$1") -eq 4 ]]' _ "$out"
check "dry run: changes nothing" bash -c 'container_is(){ [[ "$(cat "$1")" == "$2" ]]; }; container_is "$2/c_qwen4-35b-a3b-fp8" running && container_is "$2/c_qwen38-flash-next-tf" exited' _ x "$FAKE"

reset; set_container qwen4-35b-a3b-fp8 running; set_container qwen38-flash-next-tf exited; touch "$FAKE/api_up" "$FAKE/sys_enabled"
out="$(ROLLBACK_CONTAINER=qwen38-flash-next-tf "$RB" 2>&1)"; rc=$?
check "rollback: exit 0" test "$rc" -eq 0
check "rollback: new container stopped" container_is qwen4-35b-a3b-fp8 exited
check "rollback: new container restart=no" grep -qx no "$FAKE/c_qwen4-35b-a3b-fp8.restart"
check "rollback: old container running" container_is qwen38-flash-next-tf running
check "rollback: old container restart=unless-stopped" grep -qx unless-stopped "$FAKE/c_qwen38-flash-next-tf.restart"
check "rollback: warns about the enabled boot unit" grep -q "qwen4-spark.service is enabled" <<< "$out"
check "rollback: nothing removed" bash -c '! grep -q "^docker rm" "$1"' _ "$FAKE/docker.log"

reset; set_container qwen4-35b-a3b-fp8 running
printf '#!/bin/bash\necho running > "$FAKE/c_qwen38-flash-next-tf"\n' > "$TMP/old-run.sh"; touch "$FAKE/api_up"
ROLLBACK_CONTAINER=qwen38-flash-next-tf ROLLBACK_RUN_SCRIPT="$TMP/old-run.sh" "$RB" >/dev/null 2>&1; rc=$?
check "missing old container recreated by ROLLBACK_RUN_SCRIPT" bash -c '[[ $1 -eq 0 ]]' _ "$rc"
check "recreated container running" container_is qwen38-flash-next-tf running

reset; set_container qwen4-35b-a3b-fp8 running
check "missing old container without a run script fails" bash -c '! ROLLBACK_CONTAINER=qwen38-flash-next-tf "$1" >/dev/null 2>&1' _ "$RB"

reset; set_container qwen4-35b-a3b-fp8 running; set_container qwen38-flash-next-tf exited
check "old server never answers: fails with a hint" bash -c 'ROLLBACK_CONTAINER=qwen38-flash-next-tf "$1" 2>&1 | grep -q "did not answer"' _ "$RB"
finish
