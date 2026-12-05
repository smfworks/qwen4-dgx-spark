#!/usr/bin/env bash
# Pull the vLLM Qwen4 image at the exact digest we run, and tag it as IMAGE.
#
# Usage:
#   scripts/pull-image.sh             pull IMAGE's repository at IMAGE_DIGEST, tag it as IMAGE, check it
#   scripts/pull-image.sh --tag       pull the moving tag IMAGE instead (newer builds; not what we tested)
#   scripts/pull-image.sh --check     no network: check the local IMAGE (arm64? matches IMAGE_DIGEST?)
#
# The image is about 27 GB. On our box the first attempt used the "qwen4-arm64-cu132" tag; the
# multi-arch "qwen4" tag resolves to the same arm64 image and is what the container runs.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/common.sh
source "$SCRIPT_DIR/common.sh"

die() { echo "pull-image: $*" >&2; exit 1; }
say() { echo "pull-image: $*"; }

MODE=pinned
case "${1:-}" in
  "") ;;
  --tag) MODE=tag ;;
  --check) MODE=check ;;
  -h|--help) sed -n '2,10p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 0 ;;
  *) die "unknown argument: $1 (try --help)" ;;
esac

REPO="${IMAGE%:*}"
[[ "$REPO" != "$IMAGE" ]] || die "IMAGE must include a tag (got '$IMAGE')"
[[ "$IMAGE_DIGEST" =~ ^sha256:[0-9a-f]{64}$ ]] || die "IMAGE_DIGEST must look like sha256:<64 hex>, got '$IMAGE_DIGEST'"

case "$MODE" in
  pinned)
    say "pulling $REPO@$IMAGE_DIGEST"
    docker pull "$REPO@$IMAGE_DIGEST"
    docker tag "$REPO@$IMAGE_DIGEST" "$IMAGE"
    ;;
  tag)
    say "pulling moving tag $IMAGE (not the digest this recipe was tested with)"
    docker pull "$IMAGE"
    ;;
esac

docker image inspect "$IMAGE" >/dev/null 2>&1 || die "image $IMAGE is not present locally"
arch="$(docker image inspect -f '{{.Architecture}}' "$IMAGE")"
digests="$(docker image inspect -f '{{join .RepoDigests " "}}' "$IMAGE")"
size_gb="$(docker image inspect -f '{{.Size}}' "$IMAGE" | awk '{ printf "%.1f", $1 / 1e9 }')"
say "image $IMAGE: arch=$arch size=${size_gb} GB"
[[ "$arch" == "arm64" ]] || die "image architecture is '$arch', the DGX Spark needs arm64"
if [[ " $digests " == *"@$IMAGE_DIGEST "* ]]; then
  say "digest matches the tested one ($IMAGE_DIGEST)"
else
  say "WARNING: digest differs from the tested one. local: ${digests:-none}  tested: $IMAGE_DIGEST"
  [[ "$MODE" == "tag" ]] || exit 1
fi
