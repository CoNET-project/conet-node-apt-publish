#!/usr/bin/env python3
"""frozen-qa-check: find QA identifiers in one frozen apt-publish commit.

Usage (run with -I, standard library only):

    python3 -I tests/frozen-qa-check/check.py --repo <git-repo> --commit <sha>

The checker reads only committed objects of the requested commit (git ls-tree
and git cat-file --batch). It never reads the working tree or any built
artifact. The identifier manifest (identifiers.json) and this file are read from
the checker's own directory.

Exit status: 0 = no hits, 1 = one or more hits, 2 = usage or git error.
Output: a header line, one "HIT <file>:<line> <identifier>" line per hit, and a
RESULT line. Line contents are never printed.

This repository is shell/Python release scripts only. There is no Rust, so Rust
cfg gates are not implemented. Self-exemption for this checker directory uses
exact_allowances and line_allowances (file + identifier + max_hits / line text).
The whole tests/frozen-qa-check/ tree is NOT path-excluded.
"""

import argparse
import bisect
import hashlib
import json
import os
import re
import subprocess
import sys

CHECKER_VERSION = "1.1.0"
GIT_BIN = "/usr/bin/git"
GIT_ENV = {
    "PATH": "/usr/bin:/bin",
    "LANG": "C",
    "LC_ALL": "C",
    "GIT_CONFIG_NOSYSTEM": "1",
    "GIT_CONFIG_GLOBAL": os.devnull,
    "GIT_NO_REPLACE_OBJECTS": "1",
    "GIT_TERMINAL_PROMPT": "0",
}
HERE = os.path.dirname(os.path.abspath(__file__))
MANIFEST_PATH = os.path.join(HERE, "identifiers.json")
KNOWN_KINDS = ("literal", "regex")


class CheckError(Exception):
    pass


def run_git(repo, args, stdin_bytes=b""):
    cmd = [GIT_BIN, "-C", repo] + list(args)
    try:
        proc = subprocess.run(
            cmd,
            input=stdin_bytes,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            env=GIT_ENV,
            timeout=600,
            check=False,
        )
    except (OSError, subprocess.SubprocessError) as exc:
        raise CheckError("git %s could not run (%s)" % (args[0], exc.__class__.__name__))
    if proc.returncode != 0:
        raise CheckError("git %s failed (exit %d)" % (args[0], proc.returncode))
    return proc.stdout


def _require_keys(obj, keys, where):
    for key in keys:
        if key not in obj:
            raise CheckError("%s missing %s" % (where, key))


def load_manifest():
    try:
        with open(MANIFEST_PATH, "rb") as handle:
            manifest = json.loads(handle.read().decode("utf-8"))
    except (OSError, ValueError) as exc:
        raise CheckError("manifest unreadable (%s)" % exc.__class__.__name__)
    if not isinstance(manifest, dict):
        raise CheckError("manifest root must be an object")
    required = (
        "manifest_version",
        "identifiers",
        "allowed_locations",
        "packaging_recipes",
        "structural",
        "exact_allowances",
        "line_allowances",
        "named_blocks",
    )
    _require_keys(manifest, required, "manifest")
    if not isinstance(manifest["identifiers"], list) or not manifest["identifiers"]:
        raise CheckError("manifest identifiers must be a non-empty list")
    ids = []
    for index, entry in enumerate(manifest["identifiers"]):
        where = "identifiers[%d]" % index
        if not isinstance(entry, dict):
            raise CheckError("%s must be an object" % where)
        _require_keys(entry, ("id", "kind", "pattern"), where)
        if entry["kind"] not in KNOWN_KINDS:
            raise CheckError("%s kind unknown" % where)
        if not isinstance(entry["id"], str) or not entry["id"]:
            raise CheckError("%s id must be a non-empty string" % where)
        if not isinstance(entry["pattern"], str) or not entry["pattern"]:
            raise CheckError("%s pattern must be a non-empty string" % where)
        ids.append(entry["id"])
    if len(ids) != len(set(ids)):
        raise CheckError("manifest has duplicate identifier ids")
    id_set = set(ids)

    for index, rule in enumerate(manifest["exact_allowances"]):
        where = "exact_allowances[%d]" % index
        if not isinstance(rule, dict):
            raise CheckError("%s must be an object" % where)
        _require_keys(rule, ("path", "identifier", "max_hits"), where)
        if rule["identifier"] not in id_set:
            raise CheckError("%s names an identifier that is not in the manifest" % where)
        try:
            max_hits = int(rule["max_hits"])
        except (TypeError, ValueError):
            raise CheckError("%s max_hits must be an integer" % where)
        if max_hits < 0:
            raise CheckError("%s max_hits must be >= 0" % where)

    for index, rule in enumerate(manifest["line_allowances"]):
        where = "line_allowances[%d]" % index
        if not isinstance(rule, dict):
            raise CheckError("%s must be an object" % where)
        _require_keys(rule, ("path", "identifier", "line_text", "max_hits"), where)
        if rule["identifier"] not in id_set:
            raise CheckError("%s names an identifier that is not in the manifest" % where)
        try:
            max_hits = int(rule["max_hits"])
        except (TypeError, ValueError):
            raise CheckError("%s max_hits must be an integer" % where)
        if max_hits < 0:
            raise CheckError("%s max_hits must be >= 0" % where)
        if not isinstance(rule["line_text"], str):
            raise CheckError("%s line_text must be a string" % where)
    return manifest


def line_digest(text):
    return hashlib.sha256(text.strip().encode("utf-8")).hexdigest()


def compile_identifiers(manifest):
    compiled = []
    for entry in manifest["identifiers"]:
        kind = entry["kind"]
        if kind == "literal":
            regex = r"(?<![A-Za-z0-9_])" + re.escape(entry["pattern"]) + r"(?![A-Za-z0-9_])"
        elif kind == "regex":
            regex = entry["pattern"]
        else:
            raise CheckError("manifest identifier kind unknown")
        try:
            compiled.append((entry["id"], re.compile(regex)))
        except re.error as exc:
            raise CheckError("manifest identifier %s regex error (%s)" % (entry["id"], exc))
    return compiled


def parse_ls_tree(raw):
    entries = []
    for record in raw.split(b"\x00"):
        if not record:
            continue
        tab = record.find(b"\t")
        if tab < 0:
            raise CheckError("malformed ls-tree record")
        meta = record[:tab].split(b" ")
        if len(meta) != 3:
            raise CheckError("malformed ls-tree metadata")
        mode, typ, oid = (part.decode("ascii") for part in meta)
        path = record[tab + 1:].decode("utf-8", errors="surrogateescape")
        entries.append((mode, typ, oid, path))
    return entries


def read_blobs(repo, oids):
    unique = sorted(set(oids))
    if not unique:
        return {}
    raw = run_git(repo, ["cat-file", "--batch"], ("\n".join(unique) + "\n").encode("ascii"))
    blobs = {}
    pos = 0
    for oid in unique:
        eol = raw.find(b"\n", pos)
        if eol < 0:
            raise CheckError("cat-file output truncated")
        header = raw[pos:eol].split(b" ")
        pos = eol + 1
        if len(header) != 3 or header[0].decode("ascii") != oid or header[1] != b"blob":
            raise CheckError("object is not a readable blob")
        try:
            size = int(header[2])
        except ValueError:
            raise CheckError("cat-file size is not an integer")
        if size < 0:
            raise CheckError("cat-file size is negative")
        if pos + size + 1 > len(raw):
            raise CheckError("cat-file output truncated")
        blobs[oid] = raw[pos:pos + size]
        if raw[pos + size:pos + size + 1] != b"\n":
            raise CheckError("cat-file blob missing trailing newline")
        pos += size + 1
    return blobs


def allowed_location(path, manifest):
    for rule in manifest["allowed_locations"]:
        if re.search(rule["regex"], path):
            return rule["id"]
    return None


def is_packaging_recipe(path, manifest):
    for rule in manifest["packaging_recipes"]:
        if re.search(rule["regex"], path):
            return True
    return False


def named_block_intervals(text, manifest, path):
    out = []
    for block in manifest["named_blocks"]:
        if block["path"] != path:
            continue
        m = re.search(block["start_regex"], text, re.M)
        if m is None:
            continue
        depth = 0
        opened = False
        end = None
        j = m.end()
        while j < len(text):
            c = text[j]
            if c in "([{":
                depth += 1
                opened = True
            elif c in ")]}":
                depth -= 1
                if opened and depth == 0:
                    end = j + 1
                    break
            elif c == "\n" and not opened:
                end = j
                break
            j += 1
        if end is None:
            end = len(text)
        out.append((m.start(), end))
    return out


def in_intervals(pos, intervals):
    for start, end in intervals:
        if start <= pos < end:
            return True
    return False


def exact_budget(path, manifest):
    budget = {}
    for rule in manifest["exact_allowances"]:
        if rule["path"] == path:
            budget[rule["identifier"]] = budget.get(rule["identifier"], 0) + int(rule["max_hits"])
    return budget


def scan_text(path, text, compiled, manifest):
    hits = []
    allowed = named_block_intervals(text, manifest, path)
    budget = exact_budget(path, manifest)
    line_rules = [rule for rule in manifest["line_allowances"] if rule["path"] == path]
    line_budget = [int(rule["max_hits"]) for rule in line_rules]
    line_digests = [line_digest(rule["line_text"]) for rule in line_rules]
    text_lines = text.split("\n")
    newlines = [m.start() for m in re.finditer("\n", text)]
    for ident, regex in compiled:
        for m in regex.finditer(text):
            pos = m.start()
            if allowed and in_intervals(pos, allowed):
                continue
            line_idx = bisect.bisect_right(newlines, pos)
            if budget.get(ident, 0) > 0:
                budget[ident] -= 1
                continue
            if line_rules:
                digest = line_digest(text_lines[line_idx])
                allowed_here = False
                for k, rule in enumerate(line_rules):
                    if rule["identifier"] != ident or line_digests[k] != digest or line_budget[k] <= 0:
                        continue
                    line_budget[k] -= 1
                    allowed_here = True
                    break
                if allowed_here:
                    continue
            hits.append((path, line_idx + 1, ident))
    return hits


def structural_hits(path, text, manifest):
    hits = []
    structural = manifest["structural"]
    if is_packaging_recipe(path, manifest):
        for line_no, line in enumerate(text.split("\n"), 1):
            if "--features" in line and "--features" in structural["recipe_forbidden"]:
                hits.append((path, line_no, "structural:recipe-features"))
            if "test-fault" in line and "test-fault" in structural["recipe_forbidden"]:
                hits.append((path, line_no, "structural:recipe-test-fault"))
    return hits


def parse_ls_tree_paths(entries):
    """Return (oid, path) for regular file blobs only.

    Fail closed on gitlinks (160000 commit), symlinks (120000), and any other
    non-regular tree entry. Silent skip would hide QA code behind a submodule.
    """
    blob_items = []
    for mode, typ, oid, path in entries:
        if typ != "blob" or mode == "120000":
            raise CheckError("unsupported tree entry %s %s %s" % (mode, typ, path))
        if mode not in ("100644", "100755"):
            raise CheckError("unsupported tree entry %s %s %s" % (mode, typ, path))
        blob_items.append((oid, path))
    return blob_items


def scan(repo, commit_arg):
    if not re.fullmatch(r"[0-9a-f]{7,40}", commit_arg):
        raise CheckError("commit must be 7 to 40 lowercase hexadecimal characters")
    manifest = load_manifest()
    compiled = compile_identifiers(manifest)
    full = run_git(repo, ["rev-parse", "--verify", "--quiet", commit_arg + "^{commit}"]).decode("ascii").strip()
    if not re.fullmatch(r"[0-9a-f]{40}", full):
        raise CheckError("commit did not resolve to a full object name")
    entries = parse_ls_tree(run_git(repo, ["ls-tree", "-r", "-z", "--full-tree", full]))
    blob_items = parse_ls_tree_paths(entries)
    blobs = read_blobs(repo, [oid for oid, _path in blob_items])
    hits = []
    for oid, path in blob_items:
        data = blobs[oid]
        if b"\x00" in data:
            raise CheckError("binary blob contains NUL: %s" % path)
        text = data.decode("utf-8", errors="replace")
        if allowed_location(path, manifest) is None:
            hits.extend(scan_text(path, text, compiled, manifest))
        hits.extend(structural_hits(path, text, manifest))
    return full, manifest, hits


def printable(path):
    return path.encode("utf-8", errors="backslashreplace").decode("utf-8")


def main(argv=None):
    parser = argparse.ArgumentParser(description="Find QA identifiers in a frozen apt-publish commit.")
    parser.add_argument("--repo", required=True)
    parser.add_argument("--commit", required=True)
    args = parser.parse_args(argv)
    try:
        full, manifest, hits = scan(args.repo, args.commit)
    except CheckError as exc:
        sys.stderr.write("frozen-qa-check ERROR: %s\n" % exc)
        return 2
    hits.sort(key=lambda item: (item[0], item[1], item[2]))
    sys.stdout.write(
        "frozen-qa-check checker=%s manifest=%s commit=%s hits=%d\n"
        % (CHECKER_VERSION, manifest["manifest_version"], full, len(hits))
    )
    for path, line_no, ident in hits:
        sys.stdout.write("HIT %s:%d %s\n" % (printable(path), line_no, ident))
    sys.stdout.write("RESULT %s\n" % ("PASS" if not hits else "FAIL"))
    return 0 if not hits else 1


if __name__ == "__main__":
    sys.exit(main())
