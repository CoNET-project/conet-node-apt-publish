#!/usr/bin/env python3
"""Generate or check SHA256SUMS for release scripts plus frozen-qa tooling.

Coverage (tracked paths only, sorted by path, excludes SHA256SUMS itself):

    guest/build-release.sh
    guest/guest-preflight.sh
    guest/provision-guest.sh
    host/export-artifacts.sh
    host/guest-lifecycle.sh
    host/seal-source.py
    host/stage-and-build.sh
    publish/stage-apt-pages.sh
    tests/frozen-qa-check/README.md
    tests/frozen-qa-check/check.py
    tests/frozen-qa-check/identifiers.json
    tools/gen-sha256sums.py
    tools/gen-sha256sums.sh

Matches the historical hand-maintained SHA256SUMS layout (sha256 + two spaces +
path), extended in APT-CHK2 to include the frozen-qa checker and this generator.
Does not rewrite the in-repo SHA256SUMS unless --write is passed.

Usage:

    python3 -I tools/gen-sha256sums.py --repo <repo> [--commit HEAD]
    python3 -I tools/gen-sha256sums.py --repo <repo> --check
    python3 -I tools/gen-sha256sums.py --repo <repo> --write
    bash tools/gen-sha256sums.sh --check

Reads committed blobs when --commit is set; otherwise reads the working tree
files (for local dry-run against a dirty tree).
"""

import argparse
import hashlib
import os
import subprocess
import sys

GIT_BIN = "/usr/bin/git"
GIT_ENV = {
    "PATH": "/usr/bin:/bin",
    "LANG": "C",
    "LC_ALL": "C",
    "GIT_CONFIG_NOSYSTEM": "1",
    "GIT_CONFIG_GLOBAL": os.devnull,
    "GIT_TERMINAL_PROMPT": "0",
}

# Canonical coverage. Keep sorted. Do not add SHA256SUMS itself.
COVERED = (
    "guest/build-release.sh",
    "guest/guest-preflight.sh",
    "guest/provision-guest.sh",
    "host/export-artifacts.sh",
    "host/guest-lifecycle.sh",
    "host/seal-source.py",
    "host/stage-and-build.sh",
    "publish/stage-apt-pages.sh",
    "tests/frozen-qa-check/README.md",
    "tests/frozen-qa-check/check.py",
    "tests/frozen-qa-check/identifiers.json",
    "tools/gen-sha256sums.py",
    "tools/gen-sha256sums.sh",
)
SUMS_NAME = "SHA256SUMS"


def run_git(repo, args):
    cmd = [GIT_BIN, "-C", repo] + list(args)
    proc = subprocess.run(
        cmd,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        env=GIT_ENV,
        check=False,
    )
    if proc.returncode != 0:
        raise SystemExit("git %s failed (exit %d)" % (args[0], proc.returncode))
    return proc.stdout


def blob_bytes(repo, commit, path):
    raw = run_git(repo, ["cat-file", "-p", "%s:%s" % (commit, path)])
    return raw


def worktree_bytes(repo, path):
    full = os.path.join(repo, path)
    with open(full, "rb") as handle:
        return handle.read()


def digest_hex(data):
    return hashlib.sha256(data).hexdigest()


def render_sums(repo, commit=None):
    lines = []
    for path in COVERED:
        if commit:
            data = blob_bytes(repo, commit, path)
        else:
            data = worktree_bytes(repo, path)
        lines.append("%s  %s" % (digest_hex(data), path))
    return "\n".join(lines) + "\n"


def read_existing(repo, commit=None):
    path = os.path.join(repo, SUMS_NAME)
    if commit:
        return blob_bytes(repo, commit, SUMS_NAME).decode("utf-8")
    with open(path, "r", encoding="utf-8") as handle:
        return handle.read()


def main(argv=None):
    parser = argparse.ArgumentParser(description="Generate or check SHA256SUMS for apt-publish scripts.")
    parser.add_argument("--repo", required=True, help="Path to the apt-publish git repository")
    parser.add_argument("--commit", default=None, help="Read blobs from this commit (default: work tree)")
    parser.add_argument("--check", action="store_true", help="Compare generated text to existing SHA256SUMS")
    parser.add_argument("--write", action="store_true", help="Write SHA256SUMS in the work tree (APT-CHK2 only)")
    parser.add_argument("-o", "--output", default=None, help="Write generated text to this path (dry-run)")
    args = parser.parse_args(argv)

    if args.check and args.write:
        raise SystemExit("use either --check or --write, not both")

    generated = render_sums(args.repo, args.commit)

    if args.check:
        existing = read_existing(args.repo, args.commit)
        if generated == existing:
            sys.stdout.write("SHA256SUMS: OK (%d files)\n" % len(COVERED))
            return 0
        sys.stdout.write("SHA256SUMS: MISMATCH\n")
        sys.stdout.write("--- existing\n")
        sys.stdout.write(existing)
        sys.stdout.write("+++ generated\n")
        sys.stdout.write(generated)
        return 1

    if args.write:
        out_path = os.path.join(args.repo, SUMS_NAME)
        with open(out_path, "w", encoding="utf-8") as handle:
            handle.write(generated)
        sys.stdout.write("wrote %s (%d files)\n" % (SUMS_NAME, len(COVERED)))
        return 0

    if args.output:
        with open(args.output, "w", encoding="utf-8") as handle:
            handle.write(generated)
        sys.stdout.write("wrote %s (%d files)\n" % (args.output, len(COVERED)))
        return 0

    sys.stdout.write(generated)
    return 0


if __name__ == "__main__":
    sys.exit(main())
