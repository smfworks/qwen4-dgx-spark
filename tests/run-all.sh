#!/usr/bin/env bash
# Run every GPU-free check in this repo: bash -n, shellcheck, Python compile, and the tests/
# suites (fake docker, nvidia-smi, ss, curl, systemctl and hf; see tests/lib.sh). Nothing here
# touches a real container, GPU, model or systemd unit, so it is safe on any Linux box.
#
# Usage: tests/run-all.sh
set -uo pipefail
REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$REPO_DIR" || exit 1
rc=0

echo "== bash -n"
for f in scripts/*.sh tests/*.sh; do bash -n "$f" || rc=1; done
echo "== shellcheck"
if command -v shellcheck >/dev/null 2>&1; then
  shellcheck -x scripts/*.sh tests/*.sh || rc=1
else
  echo "(shellcheck not installed, skipped)"
fi
echo "== python"
python3 -m py_compile scripts/smoke-test.py scripts/bench.py scripts/verify-model.py || rc=1
rm -rf scripts/__pycache__
python3 scripts/smoke-test.py --help >/dev/null || rc=1
for t in tests/test-*.sh; do
  echo "== $t"
  "$t" || rc=1
done
echo
(( rc == 0 )) && echo "ALL CHECKS PASSED" || echo "SOME CHECKS FAILED"
exit "$rc"
