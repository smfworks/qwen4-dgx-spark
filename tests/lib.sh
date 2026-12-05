# shellcheck shell=bash
# shellcheck disable=SC2034  # REPO_DIR and friends are used by the tests that source this file
# Shared helpers for the GPU-free tests: a check() counter and fake docker, nvidia-smi, ss,
# curl, systemctl, uname and hf commands whose behaviour is driven by files in $FAKE.
# Nothing here talks to a real docker daemon, GPU or systemd.

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP="$(mktemp -d)"
FAKE="$TMP/fake"
mkdir -p "$FAKE" "$TMP/bin" "$TMP/home"
trap 'rm -rf "$TMP"' EXIT
fails=0

check() {
  local name="$1"; shift
  if "$@"; then echo "  ok   $name"; else echo "  FAIL $name"; fails=$((fails + 1)); fi
}
finish() {
  echo
  if (( fails == 0 )); then echo "ALL PASSED"; exit 0; fi
  echo "$fails FAILED"; exit 1
}

# Isolate every test from the real machine.
export HOME="$TMP/home"
export QWEN4_SPARK_CONFIG="$TMP/no-config.env"
export LOG_DIR="$TMP/logs"
export PAUSE_FILE="$TMP/pause"
export HF_CACHE_DIR="$TMP/hf"
export VLLM_CACHE_DIR="$TMP/vllm-cache"
export FAKE
export PATH="$TMP/bin:$PATH"

# Container state files: $FAKE/c_<name> holds "running" or "exited".
set_container() { echo "$2" > "$FAKE/c_$1"; }
container_is() { [[ -f "$FAKE/c_$1" && "$(cat "$FAKE/c_$1")" == "$2" ]]; }

cat > "$TMP/bin/docker" <<'EOF'
#!/usr/bin/env bash
echo "docker $*" >> "$FAKE/docker.log"
st() { cat "$FAKE/c_$1" 2>/dev/null; }
case "$1" in
  info)
    [[ -e "$FAKE/docker_down" ]] && exit 1
    if [[ "${2:-}" == "--format" ]]; then
      case "$3" in *Runtimes*) echo '{"nvidia":{},"runc":{}}' ;; *) echo '[]' ;; esac
    fi
    exit 0 ;;
  version) echo "29.6.2"; exit 0 ;;
  inspect)
    if [[ "$2" == "-f" ]]; then fmt="$3"; name="$4"; else fmt=""; name="$2"; fi
    [[ -f "$FAKE/c_$name" ]] || { echo "Error: No such object: $name" >&2; exit 1; }
    case "$fmt" in
      *State.Running*) [[ "$(st "$name")" == running ]] && echo true || echo false ;;
      *State.Status*) st "$name" ;;
      *RestartPolicy*) cat "$FAKE/c_$name.restart" 2>/dev/null || echo unless-stopped ;;
      "") echo "[{}]" ;;
    esac
    exit 0 ;;
  run)
    name=""; prev=""
    for a in "$@"; do [[ "$prev" == "--name" ]] && name="$a"; prev="$a"; done
    echo running > "$FAKE/c_$name"; echo "fakeid"; exit 0 ;;
  start) [[ -f "$FAKE/c_$2" ]] || exit 1; echo running > "$FAKE/c_$2"; echo "$2"; exit 0 ;;
  stop) [[ -f "$FAKE/c_$2" ]] || exit 1; echo exited > "$FAKE/c_$2"; echo "$2"; exit 0 ;;
  rm) rm -f "$FAKE/c_$3"; exit 0 ;;
  update) echo "${2#--restart=}" > "$FAKE/c_$3.restart"; exit 0 ;;
  pull) [[ -e "$FAKE/pull_fail" ]] && exit 1; exit 0 ;;
  tag) exit 0 ;;
  image)
    # image inspect [-f FMT] IMAGE
    [[ -f "$FAKE/image_arch" ]] || exit 1
    if [[ "$3" == "-f" ]]; then
      case "$4" in
        *Architecture*) cat "$FAKE/image_arch" ;;
        *RepoDigests*) cat "$FAKE/image_digests" 2>/dev/null; echo ;;
        *Size*) echo 26719141505 ;;
      esac
    fi
    exit 0 ;;
esac
exit 0
EOF

cat > "$TMP/bin/nvidia-smi" <<'EOF'
#!/usr/bin/env bash
[[ -e "$FAKE/nvsmi_fail" ]] && exit 1
case "$*" in
  *temperature.gpu*) t="$(cat "$FAKE/temp" 2>/dev/null || echo 46)"; [[ "$t" == bad ]] && echo "[N/A]" || echo "$t" ;;
  *name,driver_version*) echo "NVIDIA GB10, 580.178.04" ;;
esac
exit 0
EOF

cat > "$TMP/bin/ss" <<'EOF'
#!/usr/bin/env bash
[[ -e "$FAKE/port_busy" ]] && echo "LISTEN 0 2048 0.0.0.0:8888 0.0.0.0:*"
exit 0
EOF

cat > "$TMP/bin/curl" <<'EOF'
#!/usr/bin/env bash
echo "curl $*" >> "$FAKE/curl.log"
[[ -e "$FAKE/api_up" ]] || exit 7
echo '{"object":"list","data":[{"id":"Qwen/Qwen4-35B-A3B-FP8"}]}'
EOF

cat > "$TMP/bin/systemctl" <<'EOF'
#!/usr/bin/env bash
echo "systemctl $*" >> "$FAKE/systemctl.log"
[[ "$1" == "is-enabled" ]] && { [[ -e "$FAKE/sys_enabled" ]] && { echo enabled; exit 0; }; exit 1; }
exit 0
EOF

cat > "$TMP/bin/uname" <<'EOF'
#!/usr/bin/env bash
[[ "${1:-}" == "-m" ]] && { cat "$FAKE/arch" 2>/dev/null || echo aarch64; exit 0; }
/usr/bin/uname "$@"
EOF

cat > "$TMP/bin/sleep" <<'EOF'
#!/usr/bin/env bash
# Tests run sleeps 50x faster.
/bin/sleep "$(awk -v s="${1:-1}" 'BEGIN { printf "%.3f", s / 50 }')"
EOF

chmod +x "$TMP/bin/"*

# A fake Hugging Face cache snapshot whose blobs are named after their real hashes, like the
# Hub's own cache layout. Usage: make_snapshot ROOT REPO REVISION
make_snapshot() {
  python3 - "$@" <<'PY'
import hashlib, json, os, sys
root, repo, rev = sys.argv[1:4]
base = os.path.join(root, "hub", "models--" + repo.replace("/", "--"))
blobs = os.path.join(base, "blobs"); snap = os.path.join(base, "snapshots", rev)
os.makedirs(blobs, exist_ok=True); os.makedirs(os.path.join(snap, "tokenizer-compat"), exist_ok=True)
def add(rel, data, lfs):
    if lfs:
        name = hashlib.sha256(data).hexdigest()
    else:
        name = hashlib.sha1(b"blob %d\0" % len(data) + data).hexdigest()
    with open(os.path.join(blobs, name), "wb") as f:
        f.write(data)
    link = os.path.join(snap, rel)
    os.symlink(os.path.relpath(os.path.join(blobs, name), os.path.dirname(link)), link)
s1 = b"\x01" * 4096; s2 = b"\x02" * 8192
index = {"metadata": {"total_size": 12000}, "weight_map": {"a": "model-00001-of-00002.safetensors", "b": "model-00002-of-00002.safetensors"}}
add("config.json", b'{"model_type": "qwen4_moe"}', False)
add("model.safetensors.index.json", json.dumps(index).encode(), False)
add("model-00001-of-00002.safetensors", s1, True)
add("model-00002-of-00002.safetensors", s2, True)
add("tokenizer-compat/vocab.json", b'{"a": 1}', False)
# A blob that is itself a link to a file named after a different (Xet) hash, as seen on the Spark.
data = b"tiktoken-data" * 100
lfs = hashlib.sha256(data).hexdigest()
with open(os.path.join(blobs, "f" * 64), "wb") as f:
    f.write(data)
os.symlink("f" * 64, os.path.join(blobs, lfs))
os.symlink(os.path.relpath(os.path.join(blobs, lfs), snap), os.path.join(snap, "tiktoken.model"))
print(snap)
PY
}
