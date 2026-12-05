#!/usr/bin/env bash
# Download the pinned Qwen/Qwen4-35B-A3B-FP8 snapshot into the Hugging Face cache, then verify it.
#
# Usage:
#   scripts/download-model.sh                 download (resumable) then quick-verify
#   scripts/download-model.sh --full          download then verify every byte (SHA-256 of all shards)
#   scripts/download-model.sh --verify-only   no download; quick-verify what is on disk (add --full for all bytes)
#
# Needs the "hf" CLI (pipx install huggingface_hub, or uv tool install huggingface_hub).
# HF_TOKEN is optional (the repo is public; a token only raises rate limits) and is never printed.
#
# While it downloads it creates PAUSE_FILE so scripts/watchdog.sh only logs instead of
# stopping a running model: on our box a 57 GiB download pushed MemAvailable under the
# 12.4 GiB floor and the old watchdog stopped the old server. The file is removed on exit.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/common.sh
source "$SCRIPT_DIR/common.sh"
HF_CLI="${HF_CLI:-hf}"
MIN_FREE_GIB="${MIN_FREE_GIB:-70}"

die() { echo "download-model: $*" >&2; exit 1; }
say() { echo "download-model: $*"; }

DOWNLOAD=1; VERIFY_ARGS=()
for a in "$@"; do
  case "$a" in
    --full) VERIFY_ARGS=(--full) ;;
    --verify-only) DOWNLOAD=0 ;;
    -h|--help) sed -n '2,14p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) die "unknown argument: $a (try --help)" ;;
  esac
done

SNAP="$(snapshot_dir)"

if (( DOWNLOAD == 1 )); then
  command -v "$HF_CLI" >/dev/null 2>&1 || die "'$HF_CLI' not found. Install it: pipx install huggingface_hub (or: uv tool install huggingface_hub)"
  mkdir -p "$HF_CACHE_DIR"
  if [[ ! -f "$SNAP/config.json" ]]; then
    free_gib="$(df -Pk "$HF_CACHE_DIR" | awk 'NR==2 { printf "%d", $4 / 1048576 }')"
    (( free_gib >= MIN_FREE_GIB )) || die "only ${free_gib} GiB free under $HF_CACHE_DIR; need ${MIN_FREE_GIB} GiB (57 GiB model + headroom)"
  fi
  if [[ ! -e "$PAUSE_FILE" ]]; then
    mkdir -p "$(dirname "$PAUSE_FILE")"
    echo "paused by download-model.sh pid $$ at $(date -Is)" > "$PAUSE_FILE"
    trap 'rm -f "$PAUSE_FILE"' EXIT
    say "watchdog paused for the download ($PAUSE_FILE)"
  else
    say "pause file already present ($PAUSE_FILE); leaving it as it is"
  fi
  say "downloading $HF_REPO at $HF_REVISION into $HF_CACHE_DIR/hub (57 GiB; re-run to resume)"
  HF_HOME="$HF_CACHE_DIR" "$HF_CLI" download "$HF_REPO" --revision "$HF_REVISION"
fi

[[ -d "$SNAP" ]] || die "snapshot not found at $SNAP"
say "verifying $SNAP"
python3 "$SCRIPT_DIR/verify-model.py" "$SNAP" "${VERIFY_ARGS[@]}"
