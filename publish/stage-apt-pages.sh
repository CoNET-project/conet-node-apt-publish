#!/usr/bin/env bash
# Mac host. Prepares and stages the APT "apt-pages" branch update for one new .deb.
#
#   prepare  Unsigned step. Reads the current apt-pages index from a git ref and writes the new
#            main/binary-amd64/Packages, dists/stable/Release and PROVENANCE.json into --out-dir.
#            The signing step (outside this repository, with its own keys) signs Release and
#            produces InRelease and Release.gpg. No private key or keychain item is used here.
#
#   stage    Takes the signed directory and writes exactly six changes on a NEW LOCAL branch:
#            five index/signature files plus one new .deb. Older .deb files and the old index
#            entries are left untouched. It creates one local commit and NEVER pushes.
#
# Bash 3.2 compatible (the default bash on macOS). Python 3 is used for file parsing.
set -euo pipefail

PROG=$(basename "$0")
DEFAULT_BASE_REF="origin/apt-pages"
POOL_PREFIX="pool/main/c/conet-node/"

die() {
  echo "$PROG: $*" >&2
  exit 1
}

usage() {
  cat <<'USAGE'
Usage:
  stage-apt-pages.sh prepare --repo DIR --deb FILE --build-record FILE --build-record-ext FILE \
      --out-dir DIR --repository-url URL --host-class TEXT [--base-ref REF]
  stage-apt-pages.sh stage --repo DIR --deb FILE --signed-dir DIR --branch NAME \
      (--keyring FILE | --skip-signature-check) [--base-ref REF]

Defaults: --base-ref origin/apt-pages
stage never pushes. Signature verification needs a PUBLIC keyring in binary (gpg) form.
USAGE
}

cmd_prepare() {
  local repo="" deb="" rec="" ext="" out="" repo_url="" host_class="" base_ref="$DEFAULT_BASE_REF"
  while [ $# -gt 0 ]; do
    case "$1" in
      --repo) repo="${2:-}"; shift 2 ;;
      --deb) deb="${2:-}"; shift 2 ;;
      --build-record) rec="${2:-}"; shift 2 ;;
      --build-record-ext) ext="${2:-}"; shift 2 ;;
      --out-dir) out="${2:-}"; shift 2 ;;
      --repository-url) repo_url="${2:-}"; shift 2 ;;
      --host-class) host_class="${2:-}"; shift 2 ;;
      --base-ref) base_ref="${2:-}"; shift 2 ;;
      -h|--help) usage; exit 0 ;;
      *) usage >&2; die "unknown prepare argument: $1" ;;
    esac
  done
  [ -d "$repo" ] || die "--repo must be an existing git clone"
  [ -f "$deb" ] || die "--deb file not found"
  [ -f "$rec" ] || die "--build-record file not found"
  [ -f "$ext" ] || die "--build-record-ext file not found"
  [ -n "$out" ] || die "--out-dir is required"
  [ -n "$repo_url" ] || die "--repository-url is required"
  [ -n "$host_class" ] || die "--host-class is required"
  mkdir -p "$out"

  python3 -I - "$repo" "$base_ref" "$deb" "$rec" "$ext" "$out" "$repo_url" "$host_class" <<'PY'
import datetime
import email.utils
import hashlib
import io
import json
import subprocess
import sys
import tarfile
from pathlib import Path

repo, base_ref, deb_path, rec_path, ext_path, out_dir, repo_url, host_class = sys.argv[1:9]
POOL = "pool/main/c/conet-node/"
PACKAGES_REL = "main/binary-amd64/Packages"


def fail(msg):
    raise SystemExit("prepare: " + msg)


def sha(data):
    return hashlib.sha256(data).hexdigest()


def git_show(path):
    proc = subprocess.run(["git", "-C", repo, "show", f"{base_ref}:{path}"], capture_output=True)
    if proc.returncode != 0:
        fail(f"cannot read {base_ref}:{path}: {proc.stderr.decode('utf-8', 'replace').strip()}")
    return proc.stdout


def git_pool_names():
    proc = subprocess.run(["git", "-C", repo, "ls-tree", "-r", "--name-only", base_ref, "--", "pool"],
                          capture_output=True)
    if proc.returncode != 0:
        fail("cannot list pool on the base ref")
    return set(proc.stdout.decode("utf-8").splitlines())


def read_ar_members(data):
    if data[:8] != b"!<arch>\n":
        fail("package is not an ar archive")
    members, pos = {}, 8
    while pos + 60 <= len(data):
        header = data[pos:pos + 60]
        name = header[0:16].decode("ascii").strip().rstrip("/")
        size = int(header[48:58].decode("ascii").strip())
        members[name] = data[pos + 60:pos + 60 + size]
        pos += 60 + size + (size % 2)
    return members


def control_text(deb_bytes):
    members = read_ar_members(deb_bytes)
    ctrl = [v for k, v in members.items() if k.startswith("control.tar")]
    if len(ctrl) != 1:
        fail("package must carry exactly one control.tar member")
    with tarfile.open(fileobj=io.BytesIO(ctrl[0]), mode="r:*") as tf:
        for member in tf.getmembers():
            if member.name.lstrip("./") == "control":
                return tf.extractfile(member).read().decode("utf-8")
    fail("control file missing inside the package")


def parse_rec(path):
    values, elfs, deb = {}, {}, None
    for line in Path(path).read_text(encoding="utf-8").splitlines():
        parts = line.split()
        if not parts:
            continue
        if parts[0] == "elf" and len(parts) >= 6:
            elfs[parts[1]] = {"sha256": parts[3], "bytes": int(parts[5])}
        elif parts[0] == "deb" and len(parts) >= 6:
            deb = {"name": parts[1], "sha256": parts[3], "bytes": int(parts[5])}
        elif parts[0] in ("version", "commit", "source_date_epoch"):
            values[parts[0]] = parts[1]
    return values, elfs, deb


def control_field(text, key):
    prefix = key + ":"
    for line in text.splitlines():
        if line.startswith(prefix):
            return line[len(prefix):].strip()
    return None


ext = json.loads(Path(ext_path).read_text(encoding="utf-8"))
if ext.get("mode") != "FORMAL":
    fail(f"build mode is {ext.get('mode')!r}; only FORMAL builds may be published")
rec_vals, rec_elfs, rec_deb = parse_rec(rec_path)
for key in ("version", "commit", "source_date_epoch"):
    if key not in rec_vals:
        fail(f"BUILD-RECORD.txt lacks {key}")
if rec_vals["commit"] != ext.get("commit"):
    fail("BUILD-RECORD and BUILD-RECORD-EXT disagree on the commit")
if not rec_deb or set(rec_elfs) != {"conet-node", "conet-signer"}:
    fail("BUILD-RECORD.txt lacks the deb or the two ELF lines")

deb_bytes = Path(deb_path).read_bytes()
if rec_deb["name"] != Path(deb_path).name:
    fail("deb file name differs from the build record")
if sha(deb_bytes) != rec_deb["sha256"] or len(deb_bytes) != rec_deb["bytes"]:
    fail("deb digest or size differs from the build record")

control = control_text(deb_bytes)
version = rec_vals["version"]
if control_field(control, "Package") != "conet-node" or control_field(control, "Version") != version:
    fail("control fields do not match the build record")
if control_field(control, "Architecture") != "amd64":
    fail("control Architecture is not amd64")
for reserved in ("Filename", "Size", "SHA256"):
    if control_field(control, reserved) is not None:
        fail(f"control must not carry {reserved}; it is added by this step")
depends = control_field(control, "Depends") or ""

filename = POOL + rec_deb["name"]
old_packages = git_show("dists/stable/" + PACKAGES_REL)
old_provenance_text = git_show("dists/stable/PROVENANCE.json")
old_release = git_show("dists/stable/Release")
if f"Version: {version}\n" in old_packages.decode("utf-8"):
    fail("this version is already in the index")
if filename in git_pool_names():
    fail("this .deb name is already in the pool")

stanza = control.rstrip("\n") + "\n" + f"Filename: {filename}\nSize: {len(deb_bytes)}\nSHA256: {rec_deb['sha256']}\n"
packages = (stanza + "\n" + old_packages.decode("utf-8")).encode("utf-8")

now = email.utils.format_datetime(datetime.datetime.now(datetime.timezone.utc), usegmt=True)
release_lines = []
for line in old_release.decode("utf-8").split("\n"):
    if line == "SHA256:":
        break
    if line.startswith("Date:"):
        release_lines.append("Date: " + now)
    else:
        release_lines.append(line)

old_prov = json.loads(old_provenance_text.decode("utf-8"))
new_current = {
    "artifacts": {
        name: {"bytes": rec_elfs[name]["bytes"], "sha256": rec_elfs[name]["sha256"]}
        for name in ("conet-node", "conet-signer")
    },
    "build": {
        "host_class": host_class,
        "build_record_sha256": sha(Path(rec_path).read_bytes()),
        "build_record_ext_sha256": sha(Path(ext_path).read_bytes()),
        "mode": "FORMAL",
        "source_date_epoch": int(rec_vals["source_date_epoch"]),
    },
    "index": {
        "bytes": len(packages),
        "filename": "dists/stable/" + PACKAGES_REL,
        "sha256": sha(packages),
    },
    "package": {
        "architecture": "amd64",
        "bytes": len(deb_bytes),
        "depends": depends,
        "filename": filename,
        "name": "conet-node",
        "sha256": rec_deb["sha256"],
        "version": version,
    },
    "qualification": {"isolated_apt_upgrade": "PENDING"},
    "source": {
        "cargo_lock_sha256": ext.get("cargo_lock_sha256"),
        "commit": rec_vals["commit"],
        "repository": repo_url,
        "tree": ext.get("tree"),
    },
}
new_prov = {"current": new_current, "previous": [old_prov["current"]] + old_prov.get("previous", [])}
provenance = (json.dumps(new_prov, sort_keys=True, separators=(",", ":"), ensure_ascii=True) + "\n").encode("utf-8")

release_lines.append("SHA256:")
release_lines.append(f" {sha(provenance)} {len(provenance)} PROVENANCE.json")
release_lines.append(f" {sha(packages)} {len(packages)} {PACKAGES_REL}")
release = ("\n".join(release_lines) + "\n").encode("utf-8")

out = Path(out_dir)
(out / PACKAGES_REL).parent.mkdir(parents=True, exist_ok=True)
(out / PACKAGES_REL).write_bytes(packages)
(out / "Release").write_bytes(release)
(out / "PROVENANCE.json").write_bytes(provenance)
record = {
    "filename": filename,
    "version": version,
    "commit": rec_vals["commit"],
    "deb_sha256": rec_deb["sha256"],
    "files": {
        PACKAGES_REL: {"sha256": sha(packages), "bytes": len(packages)},
        "Release": {"sha256": sha(release), "bytes": len(release)},
        "PROVENANCE.json": {"sha256": sha(provenance), "bytes": len(provenance)},
    },
    "base_ref_packages_sha256": sha(old_packages),
}
(out / "PREPARE-RECORD.json").write_text(json.dumps(record, indent=2, sort_keys=True) + "\n", encoding="utf-8")
print(f"prepared version={version} filename={filename}")
print(f"Packages sha256={sha(packages)}")
print(f"Release sha256={sha(release)}")
print(f"PROVENANCE.json sha256={sha(provenance)}")
PY
  echo "$PROG: prepare finished; the signing step signs $out/Release (not in this repository)"
}

cmd_stage() {
  local repo="" deb="" signed="" branch="" keyring="" skip_sig=0 base_ref="$DEFAULT_BASE_REF"
  while [ $# -gt 0 ]; do
    case "$1" in
      --repo) repo="${2:-}"; shift 2 ;;
      --deb) deb="${2:-}"; shift 2 ;;
      --signed-dir) signed="${2:-}"; shift 2 ;;
      --branch) branch="${2:-}"; shift 2 ;;
      --keyring) keyring="${2:-}"; shift 2 ;;
      --skip-signature-check) skip_sig=1; shift ;;
      --base-ref) base_ref="${2:-}"; shift 2 ;;
      -h|--help) usage; exit 0 ;;
      *) usage >&2; die "unknown stage argument: $1" ;;
    esac
  done
  [ -d "$repo" ] || die "--repo must be an existing git clone"
  [ -f "$deb" ] || die "--deb file not found"
  [ -d "$signed" ] || die "--signed-dir not found"
  [ -n "$branch" ] || die "--branch is required"
  if [ -z "$keyring" ] && [ "$skip_sig" -eq 0 ]; then
    die "give --keyring (public keyring) or --skip-signature-check"
  fi

  # 1. the repository must be clean and the branch must be new
  [ -z "$(git -C "$repo" status --porcelain)" ] || die "repository has local changes; refusing to stage"
  if git -C "$repo" rev-parse --verify --quiet "refs/heads/$branch" >/dev/null; then
    die "local branch $branch already exists"
  fi
  local base_sha
  base_sha=$(git -C "$repo" rev-parse --verify "${base_ref}^{commit}") || die "cannot resolve $base_ref"

  # 2. the signed set must be self-consistent before anything is written
  local verified filename version_line
  verified=$(python3 -I - "$signed" "$deb" <<'PY'
import hashlib
import json
import sys
from pathlib import Path

signed, deb_path = Path(sys.argv[1]), Path(sys.argv[2])


def fail(msg):
    raise SystemExit("stage: " + msg)


def sha(data):
    return hashlib.sha256(data).hexdigest()


for rel in ("InRelease", "Release", "Release.gpg", "PROVENANCE.json", "main/binary-amd64/Packages"):
    if not (signed / rel).is_file():
        fail(f"signed directory lacks {rel}")
release = (signed / "Release").read_bytes()
if release not in (signed / "InRelease").read_bytes():
    fail("InRelease does not carry the Release text")
listed, in_sha = {}, False
for line in release.decode("utf-8").splitlines():
    if line == "SHA256:":
        in_sha = True
        continue
    if in_sha and line.startswith(" "):
        digest, size, path = line.split()
        listed[path] = (digest, int(size))
    elif in_sha:
        in_sha = False
for rel in ("PROVENANCE.json", "main/binary-amd64/Packages"):
    data = (signed / rel).read_bytes()
    if listed.get(rel) != (sha(data), len(data)):
        fail(f"Release does not list {rel} with its current digest")
deb_bytes = deb_path.read_bytes()
deb_sha = sha(deb_bytes)
stanzas = [s for s in (signed / "main/binary-amd64/Packages").read_text(encoding="utf-8").split("\n\n") if s.strip()]
hits = []
for s in stanzas:
    lines = s.splitlines()
    if f"SHA256: {deb_sha}" in lines:
        hits.append(lines)
if len(hits) != 1:
    fail("Packages must carry exactly one stanza for this .deb")
fn = [l[len("Filename: "):] for l in hits[0] if l.startswith("Filename: ")]
if len(fn) != 1 or not fn[0].endswith("/" + deb_path.name) or ".." in fn[0]:
    fail("Filename in Packages does not name this .deb")
if f"Size: {len(deb_bytes)}" not in hits[0]:
    fail("Size in Packages does not match the .deb")
prov = json.loads((signed / "PROVENANCE.json").read_text(encoding="utf-8"))
pkg = prov["current"]["package"]
if pkg["sha256"] != deb_sha or pkg["filename"] != fn[0] or pkg["bytes"] != len(deb_bytes):
    fail("PROVENANCE.json current entry does not match the .deb")
print("filename=" + fn[0])
print("version=" + pkg["version"])
PY
  ) || die "signed set failed the consistency check"
  filename=$(printf '%s\n' "$verified" | grep '^filename=' | cut -d= -f2-)
  version_line=$(printf '%s\n' "$verified" | grep '^version=' | cut -d= -f2-)
  case "$filename" in
    "$POOL_PREFIX"*) ;;
    *) die "unexpected pool path: $filename" ;;
  esac

  # 3. signature check with the PUBLIC keyring only
  if [ -n "$keyring" ]; then
    gpgv --keyring "$keyring" "$signed/InRelease" >/dev/null 2>&1 || die "gpgv rejected InRelease"
    gpgv --keyring "$keyring" "$signed/Release.gpg" "$signed/Release" >/dev/null 2>&1 || die "gpgv rejected Release.gpg"
    echo "$PROG: gpgv verified InRelease and Release.gpg"
  else
    echo "$PROG: WARNING signature check skipped (--skip-signature-check); not for release use"
  fi

  # 4. write the six changes on a new local branch
  git -C "$repo" checkout -q -b "$branch" "$base_sha" || die "cannot create branch $branch"
  local index_files="dists/stable/InRelease dists/stable/PROVENANCE.json dists/stable/Release dists/stable/Release.gpg dists/stable/main/binary-amd64/Packages"
  cp "$signed/InRelease" "$repo/dists/stable/InRelease"
  cp "$signed/PROVENANCE.json" "$repo/dists/stable/PROVENANCE.json"
  cp "$signed/Release" "$repo/dists/stable/Release"
  cp "$signed/Release.gpg" "$repo/dists/stable/Release.gpg"
  cp "$signed/main/binary-amd64/Packages" "$repo/dists/stable/main/binary-amd64/Packages"
  mkdir -p "$(dirname "$repo/$filename")"
  cp "$deb" "$repo/$filename"
  # shellcheck disable=SC2086
  git -C "$repo" add -- $index_files "$filename"

  # 5. exactly six changes: five index/signature files modified, one .deb added
  local actual expected
  actual=$(git -C "$repo" diff --cached --name-status | LC_ALL=C sort)
  expected=$(printf 'M\tdists/stable/InRelease\nM\tdists/stable/PROVENANCE.json\nM\tdists/stable/Release\nM\tdists/stable/Release.gpg\nM\tdists/stable/main/binary-amd64/Packages\nA\t%s\n' "$filename" | LC_ALL=C sort)
  if [ "$actual" != "$expected" ]; then
    git -C "$repo" reset -q
    git -C "$repo" checkout -q -- dists/stable
    rm -f "$repo/$filename"
    echo "$PROG: staged changes were:" >&2
    printf '%s\n' "$actual" >&2
    die "staged changes are not exactly the expected six; nothing committed"
  fi
  echo "$PROG: exactly six changes staged"

  # 6. one local commit. No push.
  git -C "$repo" commit -q -m "Stage APT pages for ${version_line} (local commit, not pushed)"
  local new_sha
  new_sha=$(git -C "$repo" rev-parse HEAD)
  local post
  post=$(git -C "$repo" diff --name-status "$base_sha" HEAD | LC_ALL=C sort)
  [ "$post" = "$expected" ] || die "committed change set differs from the expected six"
  echo "branch=$branch"
  echo "commit=$new_sha"
  echo "base=$base_sha"
  echo "changes=6 (5 index/signature modified, 1 deb added)"
  echo "$PROG: not pushed"
}

case "${1:-}" in
  prepare) shift; cmd_prepare "$@" ;;
  stage) shift; cmd_stage "$@" ;;
  -h|--help) usage; exit 0 ;;
  "") usage >&2; exit 2 ;;
  *) usage >&2; die "unknown subcommand: $1" ;;
esac
