#!/usr/bin/env bash
# Install the scripts, the config file and the two systemd system units:
#   qwen4-spark.service           starts the vLLM container at boot (with the collision guard)
#   qwen4-spark-watchdog.service  85 C / 12.4 GiB watchdog for that container
#
# Usage:
#   scripts/install-services.sh [--dest DIR] [--disable-unit NAME]... [--enable] [--start] [--dry-run]
#
#   --dest DIR            where unit files go (default /etc/systemd/system; uses sudo when not writable)
#   --disable-unit NAME   "systemctl disable" an older unit that would also start a server on the
#                         same port at boot (ours: qwen38-flash-next-tf.service). Repeatable.
#                         Disables only; it does not stop anything that is running.
#   --enable              enable both units for boot
#   --start               start both units now (the server unit is a no-op if the container runs)
#   --dry-run             print what would happen; write nothing
#
# Scripts are copied to INSTALL_DIR (default ~/qwen4-spark). The config is copied to
# QWEN4_SPARK_CONFIG (default ~/.config/qwen4-spark/qwen4-spark.env) only if it does not exist yet.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
# shellcheck source=scripts/common.sh
source "$SCRIPT_DIR/common.sh"
INSTALL_DIR="${INSTALL_DIR:-$HOME/qwen4-spark}"
SYSTEMCTL="${SYSTEMCTL:-systemctl}"

die() { echo "install-services: $*" >&2; exit 1; }
say() { echo "install-services: $*"; }

DEST=/etc/systemd/system; ENABLE=0; START=0; DRY=0; DISABLE=()
while (( $# > 0 )); do
  case "$1" in
    --dest) [[ $# -ge 2 ]] || die "--dest needs a directory"; DEST="$2"; shift ;;
    --disable-unit) [[ $# -ge 2 ]] || die "--disable-unit needs a unit name"; DISABLE+=("$2"); shift ;;
    --enable) ENABLE=1 ;;
    --start) START=1 ;;
    --dry-run) DRY=1 ;;
    -h|--help) sed -n '2,19p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) die "unknown argument: $1 (try --help)" ;;
  esac
  shift
done

SUDO=""
if [[ -n "${SUDO_CMD+x}" ]]; then SUDO="$SUDO_CMD"
elif [[ -d "$DEST" && ! -w "$DEST" ]] || [[ ! -d "$DEST" && ! -w "$(dirname "$DEST")" ]]; then SUDO="sudo"; fi

run() { if (( DRY == 1 )); then echo "would run: $*"; else "$@"; fi; }
priv() { if [[ -n "$SUDO" ]]; then run "$SUDO" "$@"; else run "$@"; fi; }

USER_NAME="$(id -un)"; GROUP_NAME="$(id -gn)"

# 1. scripts
say "installing scripts to $INSTALL_DIR/scripts"
run mkdir -p "$INSTALL_DIR/scripts"
for f in "$REPO_DIR"/scripts/*.sh "$REPO_DIR"/scripts/*.py; do
  run install -m 0755 "$f" "$INSTALL_DIR/scripts/"
done

# 2. config (never overwritten)
if [[ -f "$QWEN4_SPARK_CONFIG" ]]; then
  say "keeping existing config $QWEN4_SPARK_CONFIG"
else
  say "writing config $QWEN4_SPARK_CONFIG from config/qwen4-spark.env.example"
  run mkdir -p "$(dirname "$QWEN4_SPARK_CONFIG")"
  run install -m 0644 "$REPO_DIR/config/qwen4-spark.env.example" "$QWEN4_SPARK_CONFIG"
fi

# 3. units
render() {
  sed -e "s|@USER@|$USER_NAME|g" -e "s|@GROUP@|$GROUP_NAME|g" -e "s|@HOME@|$HOME|g" \
      -e "s|@INSTALL_DIR@|$INSTALL_DIR|g" -e "s|@CONFIG@|$QWEN4_SPARK_CONFIG|g" \
      -e "s|@CONTAINER_NAME@|$CONTAINER_NAME|g" -e "s|@PORT@|$PORT|g" \
      -e "s|@LIMIT_C@|$LIMIT_C|g" -e "s|@MEM_FLOOR_MIB@|$MEM_FLOOR_MIB|g" "$1"
}
TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
[[ -d "$DEST" ]] || priv mkdir -p "$DEST"
for unit in qwen4-spark.service qwen4-spark-watchdog.service; do
  render "$REPO_DIR/systemd/$unit.in" > "$TMP/$unit"
  if grep -q '@[A-Z_]*@' "$TMP/$unit"; then die "unrendered placeholder left in $unit"; fi
  say "installing $DEST/$unit"
  priv install -m 0644 "$TMP/$unit" "$DEST/$unit"
done

# 4. old units, reload, enable, start
for u in "${DISABLE[@]}"; do
  say "disabling $u at boot (not stopping it)"
  priv "$SYSTEMCTL" disable "$u"
done
priv "$SYSTEMCTL" daemon-reload
if (( ENABLE == 1 )); then
  priv "$SYSTEMCTL" enable qwen4-spark.service qwen4-spark-watchdog.service
fi
if (( START == 1 )); then
  priv "$SYSTEMCTL" start qwen4-spark.service
  priv "$SYSTEMCTL" start qwen4-spark-watchdog.service
fi
say "done. Check: systemctl status qwen4-spark.service qwen4-spark-watchdog.service --no-pager"
