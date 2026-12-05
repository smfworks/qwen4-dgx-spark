#!/usr/bin/env bash
# Test install-services.sh into temporary directories with a fake systemctl. Also checks the
# rendered units with systemd-analyze when it is available.
# shellcheck disable=SC2016  # single-quoted bash -c bodies
set -uo pipefail
# shellcheck source=tests/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
IS="$REPO_DIR/scripts/install-services.sh"
export INSTALL_DIR="$TMP/install" QWEN4_SPARK_CONFIG="$TMP/home/.config/qwen4-spark/qwen4-spark.env" SUDO_CMD=""
DEST="$TMP/units"; mkdir -p "$DEST"

echo "== install-services.sh"
"$IS" --dest "$DEST" --dry-run >/dev/null 2>&1; rc=$?
check "dry run: exit 0" test "$rc" -eq 0
check "dry run: writes nothing" bash -c '[[ ! -e "$1" && -z "$(ls -A "$2")" && ! -e "$3" ]]' _ "$INSTALL_DIR" "$DEST" "$QWEN4_SPARK_CONFIG"

"$IS" --dest "$DEST" --disable-unit qwen38-flash-next-tf.service --enable --start >/dev/null 2>&1; rc=$?
check "install: exit 0" test "$rc" -eq 0
check "scripts installed and executable" test -x "$INSTALL_DIR/scripts/run-server.sh" -a -x "$INSTALL_DIR/scripts/watchdog.sh" -a -x "$INSTALL_DIR/scripts/smoke-test.py"
check "config written from the example" cmp -s "$REPO_DIR/config/qwen4-spark.env.example" "$QWEN4_SPARK_CONFIG"
for u in qwen4-spark.service qwen4-spark-watchdog.service; do
  check "$u rendered with no placeholders" bash -c '[[ -f "$1" ]] && ! grep -q "@[A-Z_]*@" "$1"' _ "$DEST/$u"
done
check "server unit runs run-server.sh --boot as this user" bash -c 'grep -qx "ExecStart=$2/scripts/run-server.sh --boot" "$1" && grep -qx "User=$(id -un)" "$1"' _ "$DEST/qwen4-spark.service" "$INSTALL_DIR"
check "server unit stops the right container" grep -qx "ExecStop=/usr/bin/docker stop qwen4-35b-a3b-fp8" "$DEST/qwen4-spark.service"
check "units point at the config file" grep -qx "Environment=QWEN4_SPARK_CONFIG=$QWEN4_SPARK_CONFIG" "$DEST/qwen4-spark-watchdog.service"
check "watchdog unit runs watchdog.sh" grep -qx "ExecStart=$INSTALL_DIR/scripts/watchdog.sh" "$DEST/qwen4-spark-watchdog.service"
check "old unit disabled (not stopped)" bash -c 'grep -qx "systemctl disable qwen38-flash-next-tf.service" "$1" && ! grep -q "stop qwen38" "$1"' _ "$FAKE/systemctl.log"
check "daemon-reload, enable, start issued" bash -c 'grep -q "daemon-reload" "$1" && grep -q "enable qwen4-spark.service qwen4-spark-watchdog.service" "$1" && grep -q "start qwen4-spark-watchdog.service" "$1"' _ "$FAKE/systemctl.log"

echo "# my edits" >> "$QWEN4_SPARK_CONFIG"
"$IS" --dest "$DEST" >/dev/null 2>&1
check "existing config is never overwritten" grep -q "# my edits" "$QWEN4_SPARK_CONFIG"
"$IS" --dest "$TMP/new-units-dir" >/dev/null 2>&1
check "missing --dest directory is created" test -f "$TMP/new-units-dir/qwen4-spark.service"
check "unknown argument rejected" bash -c '! "$1" --bogus >/dev/null 2>&1' _ "$IS"

# Unit syntax: systemd-analyze needs a running systemd. Where it can run, unit-file errors fail the test.
if command -v systemd-analyze >/dev/null 2>&1; then
  sa="$(systemd-analyze verify "$DEST/qwen4-spark.service" "$DEST/qwen4-spark-watchdog.service" 2>&1)"
  if grep -q "Failed to create directory\|Permission denied\|System has not been booted" <<< "$sa"; then
    echo "  (systemd-analyze cannot run here; unit syntax check skipped)"
  else
    check "systemd-analyze verify: no unit-file errors" bash -c '! grep -Eqi "unknown (key|section)|invalid|syntax|bad unit" <<< "$1"' _ "$sa"
  fi
else
  echo "  (systemd-analyze not installed; unit syntax check skipped)"
fi
finish
