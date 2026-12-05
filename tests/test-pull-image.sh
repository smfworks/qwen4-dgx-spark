#!/usr/bin/env bash
# Test pull-image.sh with a fake docker.
# shellcheck disable=SC2016  # single-quoted bash -c bodies
set -uo pipefail
# shellcheck source=tests/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
PI="$REPO_DIR/scripts/pull-image.sh"
D=sha256:63a160daa7b2c7eac713d2097c6d84d52d4ccf9a935788acdd610a563d39d286

echo "== pull-image.sh"
echo arm64 > "$FAKE/image_arch"; echo "vllm/vllm-openai@$D" > "$FAKE/image_digests"
out="$("$PI" 2>&1)"; rc=$?
check "pinned pull: exit 0, digest matches" bash -c '[[ $1 -eq 0 ]] && grep -q "digest matches" <<< "$2"' _ "$rc" "$out"
check "pinned pull: pulls repo@digest and tags it" bash -c 'grep -qx "docker pull vllm/vllm-openai@$2" "$1" && grep -qx "docker tag vllm/vllm-openai@$2 vllm/vllm-openai:qwen4" "$1"' _ "$FAKE/docker.log" "$D"

rm -f "$FAKE/docker.log"
"$PI" --check >/dev/null 2>&1; rc=$?
check "--check: exit 0 and no network" bash -c '[[ $1 -eq 0 ]] && ! grep -q "docker pull" "$2"' _ "$rc" "$FAKE/docker.log"

echo "vllm/vllm-openai@sha256:$(printf '0%.0s' {1..64})" > "$FAKE/image_digests"
check "--check: different digest fails" bash -c '! "$1" --check >/dev/null 2>&1' _ "$PI"
check "--tag: different digest only warns" bash -c '"$1" --tag 2>&1 | grep -q "WARNING: digest differs"' _ "$PI"
echo "vllm/vllm-openai@$D" > "$FAKE/image_digests"

echo amd64 > "$FAKE/image_arch"
check "amd64 image refused" bash -c '"$1" --check 2>&1 | grep -q "needs arm64"' _ "$PI"
echo arm64 > "$FAKE/image_arch"

touch "$FAKE/pull_fail"
check "pull failure propagates" bash -c '! "$1" >/dev/null 2>&1' _ "$PI"
rm -f "$FAKE/pull_fail"
check "IMAGE without a tag refused" bash -c '! IMAGE=vllm/vllm-openai "$1" --check >/dev/null 2>&1' _ "$PI"
check "malformed IMAGE_DIGEST refused" bash -c '! IMAGE_DIGEST=latest "$1" --check >/dev/null 2>&1' _ "$PI"
finish
