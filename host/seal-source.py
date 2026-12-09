#!/usr/bin/env python3
"""Host side: seal a clean, committed checkout into a transferable source bundle.

Usage:
  seal-source.py --repo DIR --commit REV --base REV --out-dir DIR

Writes into --out-dir (the directory must not already hold these two files):
  frozen-source.bundle            git bundle whose only ref is HEAD (the sealed commit, full history)
  SOURCE-TRANSFER-MANIFEST.json   commit, tree, base, diff list against base, and digests;
                                  it contains no host paths

Refuses (non-zero exit, nothing written to --out-dir) unless:
  - `git status --porcelain --untracked-files=all` is empty;
  - HEAD of --repo equals --commit;
  - `git bundle verify` passes and the bundle's HEAD is the sealed commit.
"""
import argparse
import hashlib
import json
import re
import subprocess
import tempfile
from pathlib import Path

BUNDLE_NAME = "frozen-source.bundle"
MANIFEST_NAME = "SOURCE-TRANSFER-MANIFEST.json"
SHA_RE = re.compile(r"^[0-9a-f]{40}$")


def git(repo, *args):
    """Run git inside repo and return raw stdout; any failure stops the run."""
    proc = subprocess.run(["git", "-C", str(repo), *args], capture_output=True)
    if proc.returncode != 0:
        msg = proc.stderr.decode("utf-8", "replace").strip()
        raise SystemExit(f"git {' '.join(args)} failed (rc={proc.returncode}): {msg}")
    return proc.stdout


def sha256_hex(data):
    return hashlib.sha256(data).hexdigest()


def resolve_commit(repo, rev):
    out = git(repo, "rev-parse", "--verify", f"{rev}^{{commit}}").decode().strip()
    if not SHA_RE.match(out):
        raise SystemExit(f"cannot resolve {rev!r} to a full commit id")
    return out


def main(argv=None):
    ap = argparse.ArgumentParser(description="Seal a clean checkout into a source bundle and manifest.")
    ap.add_argument("--repo", required=True, type=Path, help="clean local clone to seal")
    ap.add_argument("--commit", required=True, help="commit to seal; must equal HEAD")
    ap.add_argument("--base", required=True, help="previous release commit; the diff list is base..commit")
    ap.add_argument("--out-dir", required=True, type=Path, help="output directory (created if missing)")
    a = ap.parse_args(argv)

    repo = a.repo
    if git(repo, "status", "--porcelain", "--untracked-files=all").strip():
        raise SystemExit("checkout is not clean (uncommitted or untracked changes); refusing to seal")
    commit = resolve_commit(repo, a.commit)
    head = git(repo, "rev-parse", "--verify", "HEAD").decode().strip()
    if head != commit:
        raise SystemExit(f"HEAD {head} is not the commit to seal {commit}")
    base = resolve_commit(repo, a.base)

    tree = git(repo, "rev-parse", "--verify", f"{commit}^{{tree}}").decode().strip()
    lock_bytes = git(repo, "show", f"{commit}:Cargo.lock")
    ls_tree_bytes = git(repo, "ls-tree", "-r", commit)
    diff_lines = git(repo, "diff", "--name-status", base, commit).decode("utf-8", "replace").splitlines()
    has_toolchain = bool(git(repo, "ls-tree", commit, "--", "rust-toolchain.toml").strip())
    toolchain_sha = None
    if has_toolchain:
        toolchain_sha = sha256_hex(git(repo, "show", f"{commit}:rust-toolchain.toml"))

    out_dir = a.out_dir
    out_dir.mkdir(parents=True, exist_ok=True)
    final_bundle = out_dir / BUNDLE_NAME
    final_manifest = out_dir / MANIFEST_NAME
    if final_bundle.exists() or final_manifest.exists():
        raise SystemExit("output already exists in --out-dir; use an empty directory")

    # Build inside a scratch directory on the same volume, then move both files into place.
    with tempfile.TemporaryDirectory(prefix=".seal-", dir=str(out_dir)) as scratch:
        tmp_bundle = Path(scratch) / BUNDLE_NAME
        tmp_manifest = Path(scratch) / MANIFEST_NAME
        git(repo, "bundle", "create", str(tmp_bundle), "HEAD")
        git(repo, "bundle", "verify", str(tmp_bundle))
        heads = [line.split() for line in git(repo, "bundle", "list-heads", str(tmp_bundle)).decode().splitlines()]
        if [commit, "HEAD"] not in heads:
            raise SystemExit("bundle HEAD does not equal the sealed commit")

        manifest = {
            "base": base,
            "bundle_relpath": BUNDLE_NAME,
            "bundle_sha256": sha256_hex(tmp_bundle.read_bytes()),
            "cargo_lock_sha256": sha256_hex(lock_bytes),
            "commit": commit,
            "git_diff_name_status": diff_lines,
            "ls_tree_sha256": sha256_hex(ls_tree_bytes),
            "rust_toolchain_sha256": toolchain_sha,
            "tree": tree,
        }
        tmp_manifest.write_text(json.dumps(manifest, indent=2, sort_keys=True) + "\n", encoding="utf-8")
        tmp_bundle.replace(final_bundle)
        tmp_manifest.replace(final_manifest)

    print(f"sealed commit={commit}")
    print(f"tree={tree}")
    print(f"bundle_sha256={manifest['bundle_sha256']}")
    print(f"cargo_lock_sha256={manifest['cargo_lock_sha256']}")
    print(f"ls_tree_sha256={manifest['ls_tree_sha256']}")
    print(f"diff_entries={len(diff_lines)}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
