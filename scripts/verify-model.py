#!/usr/bin/env python3
"""Verify a Hugging Face cache snapshot of Qwen/Qwen4-35B-A3B-FP8 without the network.

The Hugging Face cache names every blob after its own hash: large (LFS) files after their
SHA-256, small (git) files after their git blob SHA-1. So the snapshot can be checked
against the hashes the Hub published, offline.

  quick (default): every file resolves, every shard named in model.safetensors.index.json
                   exists and is non-empty, shard bytes cover the index total_size, and every
                   small file (git SHA-1, plus LFS files under 64 MiB) hashes correctly.
  --full:          additionally SHA-256 every LFS file, including all 33 weight shards
                   (about 57 GiB of reading; a few minutes on NVMe).

Usage: scripts/verify-model.py SNAPSHOT_DIR [--full]
Exit 0 and "MODEL OK" when everything checks out, exit 1 and "MODEL BAD" otherwise.
"""
import hashlib
import json
import os
import re
import sys

SHA256_RE = re.compile(r"^[0-9a-f]{64}$")
SHA1_RE = re.compile(r"^[0-9a-f]{40}$")
QUICK_LFS_LIMIT = 64 * 1024 * 1024


def file_hash(path, algo, git_blob=False):
    h = hashlib.new(algo)
    if git_blob:
        h.update(b"blob %d\0" % os.path.getsize(path))
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(8 * 1024 * 1024), b""):
            h.update(chunk)
    return h.hexdigest()


def main(argv):
    args = [a for a in argv if not a.startswith("--")]
    full = "--full" in argv
    if len(args) != 1 or any(a not in ("--full",) for a in argv if a.startswith("--")):
        print("usage: verify-model.py SNAPSHOT_DIR [--full]", file=sys.stderr)
        return 2
    snap = args[0]
    problems = []
    if not os.path.isdir(snap):
        print(f"MODEL BAD: snapshot directory not found: {snap}")
        return 1
    if not os.path.isfile(os.path.join(snap, "config.json")):
        problems.append("config.json missing")

    index_path = os.path.join(snap, "model.safetensors.index.json")
    shards = []
    total_size = 0
    if os.path.isfile(index_path):
        with open(index_path) as f:
            index = json.load(f)
        shards = sorted(set(index.get("weight_map", {}).values()))
        total_size = int(index.get("metadata", {}).get("total_size", 0))
    else:
        problems.append("model.safetensors.index.json missing")

    shard_bytes = 0
    for s in shards:
        p = os.path.join(snap, s)
        if not os.path.exists(p):
            problems.append(f"shard missing: {s}")
        elif os.path.getsize(p) == 0:
            problems.append(f"shard empty: {s}")
        else:
            shard_bytes += os.path.getsize(p)
    if shards and shard_bytes < total_size:
        problems.append(f"shards hold {shard_bytes} bytes, index says {total_size}")

    checked = skipped = files = 0
    total_bytes = 0
    for root, _dirs, names in os.walk(snap):
        for name in sorted(names):
            p = os.path.join(root, name)
            rel = os.path.relpath(p, snap)
            files += 1
            if not os.path.exists(p):
                problems.append(f"broken link: {rel}")
                continue
            size = os.path.getsize(p)
            total_bytes += size
            if not os.path.islink(p):
                skipped += 1  # not an HF-cache blob link (e.g. a --local-dir download): no hash to compare
                continue
            # The snapshot link points at a blob named after the hash the Hub published. Read only
            # that first link: some blobs are themselves links to a file named by its Xet hash.
            blob = os.path.basename(os.readlink(p))
            if SHA1_RE.match(blob):
                if file_hash(p, "sha1", git_blob=True) != blob:
                    problems.append(f"git sha1 mismatch: {rel}")
                checked += 1
            elif SHA256_RE.match(blob):
                if full or size <= QUICK_LFS_LIMIT:
                    if file_hash(p, "sha256") != blob:
                        problems.append(f"sha256 mismatch: {rel}")
                    checked += 1
                else:
                    skipped += 1
            else:
                skipped += 1

    mode = "full" if full else "quick"
    gib = total_bytes / 2**30
    if problems:
        for pr in problems:
            print(f"  problem: {pr}")
        print(f"MODEL BAD ({mode}): {len(problems)} problem(s) in {snap}")
        return 1
    print(f"MODEL OK ({mode}): {files} files, {len(shards)} shards, {gib:.1f} GiB, "
          f"{checked} hashed, {skipped} not hashed")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
