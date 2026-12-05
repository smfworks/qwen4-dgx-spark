#!/usr/bin/env bash
# Test verify-model.py and download-model.sh against a fake Hugging Face cache (real hashes,
# the Hub's cache layout) and a fake "hf" CLI. No network.
# shellcheck disable=SC2016  # single-quoted bash -c bodies
set -uo pipefail
# shellcheck source=tests/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
VM="$REPO_DIR/scripts/verify-model.py"
DL="$REPO_DIR/scripts/download-model.sh"
REV=4d35041fcd017a5608bd83bb65388757919d029c

echo "== verify-model.py"
SNAP="$(make_snapshot "$TMP/cache1" Qwen/Qwen4-35B-A3B-FP8 "$REV")"
check "good snapshot passes quick" bash -c 'python3 "$1" "$2" | grep -q "MODEL OK (quick)"' _ "$VM" "$SNAP"
check "good snapshot passes full" bash -c 'python3 "$1" "$2" --full | grep -q "MODEL OK (full)"' _ "$VM" "$SNAP"
check "blob that links on to a Xet-named file still verifies" bash -c 'python3 "$1" "$2" --full | grep -q "6 hashed"' _ "$VM" "$SNAP"

# a big (>64 MiB) shard: quick skips its sha256, full catches corruption
python3 - "$TMP/cache1" "$SNAP" <<'PY'
import hashlib, os, sys
root, snap = sys.argv[1:3]
blobs = os.path.join(os.path.dirname(os.path.dirname(snap)), "blobs")
data = b"\0" * (65 * 1024 * 1024)
name = hashlib.sha256(data).hexdigest()
open(os.path.join(blobs, name), "wb").write(data)
os.symlink(os.path.relpath(os.path.join(blobs, name), snap), os.path.join(snap, "big.safetensors"))
PY
big="$(readlink -f "$SNAP/big.safetensors")"
printf 'X' | dd of="$big" bs=1 seek=1000 conv=notrunc status=none
check "corrupted big file: quick still OK (size only)" bash -c 'python3 "$1" "$2" | grep -q "MODEL OK (quick)"' _ "$VM" "$SNAP"
check "corrupted big file: full reports sha256 mismatch" bash -c '! python3 "$1" "$2" --full > "$3"; grep -q "sha256 mismatch: big.safetensors" "$3"' _ "$VM" "$SNAP" "$TMP/out"
rm -f "$SNAP/big.safetensors" "$big"

# corrupt a small shard: quick catches it
s1="$(readlink -f "$SNAP/model-00001-of-00002.safetensors")"
cp "$s1" "$TMP/s1.bak"; printf 'Y' | dd of="$s1" bs=1 seek=10 conv=notrunc status=none
check "corrupted shard caught by quick" bash -c '! python3 "$1" "$2" > "$3"; grep -q "sha256 mismatch: model-00001" "$3"' _ "$VM" "$SNAP" "$TMP/out"
cp "$TMP/s1.bak" "$s1"
# corrupt a git (sha1) file
cfg="$(readlink -f "$SNAP/config.json")"; cp "$cfg" "$TMP/cfg.bak"; echo ' ' >> "$cfg"
check "edited config.json caught (git sha1)" bash -c '! python3 "$1" "$2" > "$3"; grep -q "git sha1 mismatch: config.json" "$3"' _ "$VM" "$SNAP" "$TMP/out"
cp "$TMP/cfg.bak" "$cfg"
# missing shard
mv "$SNAP/model-00002-of-00002.safetensors" "$TMP/s2link"
check "missing shard caught" bash -c '! python3 "$1" "$2" > "$3"; grep -q "shard missing: model-00002" "$3"' _ "$VM" "$SNAP" "$TMP/out"
mv "$TMP/s2link" "$SNAP/model-00002-of-00002.safetensors"
check "restored snapshot passes again" bash -c 'python3 "$1" "$2" --full | grep -q "MODEL OK"' _ "$VM" "$SNAP"
check "missing directory is MODEL BAD" bash -c '! python3 "$1" /nonexistent | grep -q "MODEL OK"' _ "$VM"

echo "== download-model.sh"
# fake hf: records its args, HF_HOME and whether the watchdog pause file existed, then builds the snapshot
cat > "$TMP/bin/hf" <<'EOS'
#!/usr/bin/env bash
echo "hf $* HF_HOME=$HF_HOME pause=$([[ -e "$PAUSE_FILE" ]] && echo yes || echo no)" >> "$FAKE/hf.log"
[[ -e "$FAKE/hf_fail" ]] && exit 3
mkdir -p "$HF_HOME" && cp -a "$FAKE/fixture/." "$HF_HOME/"
EOS
chmod +x "$TMP/bin/hf"
mkdir -p "$FAKE/fixture"; make_snapshot "$FAKE/fixture" Qwen/Qwen4-35B-A3B-FP8 "$REV" >/dev/null

out="$("$DL" 2>&1)"; rc=$?
check "download: exit 0 and MODEL OK" bash -c '[[ $1 -eq 0 ]] && grep -q "MODEL OK (quick)" <<< "$2"' _ "$rc" "$out"
check "download: pinned repo and revision passed to hf" grep -q "hf download Qwen/Qwen4-35B-A3B-FP8 --revision $REV HF_HOME=$HF_CACHE_DIR" "$FAKE/hf.log"
check "download: watchdog paused during download" grep -q "pause=yes" "$FAKE/hf.log"
check "download: pause file removed afterwards" test ! -e "$PAUSE_FILE"
out="$("$DL" --full 2>&1)"
check "download --full verifies every file" grep -q "MODEL OK (full)" <<< "$out"

echo "someone else" > "$PAUSE_FILE"
"$DL" >/dev/null 2>&1
check "existing pause file left alone" grep -q "someone else" "$PAUSE_FILE"
rm -f "$PAUSE_FILE"

touch "$FAKE/hf_fail"
check "hf failure propagates and pause file is removed" bash -c '! "$1" >/dev/null 2>&1 && [[ ! -e "$2" ]]' _ "$DL" "$PAUSE_FILE"
rm -f "$FAKE/hf_fail"

check "missing hf CLI is a clear error" bash -c 'HF_CLI=no-such-hf "$1" 2>&1 | grep -q "pipx install huggingface_hub"' _ "$DL"
check "not enough disk is refused" bash -c 'HF_CACHE_DIR="$2/empty" MIN_FREE_GIB=99999999 "$1" 2>&1 | grep -q "GiB free"' _ "$DL" "$TMP"
check "--verify-only with no snapshot fails" bash -c '! HF_CACHE_DIR="$2/none" "$1" --verify-only >/dev/null 2>&1' _ "$DL" "$TMP"
finish
