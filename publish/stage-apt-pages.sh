#!/usr/bin/env bash
# Mac host. Prepares and stages the APT index update for one suite and one new .deb.
#
#   prepare  Unsigned step. Reads the current index of one suite from a git ref and writes the new
#            main/binary-amd64/Packages, Release and PROVENANCE.json into --out-dir.
#            The signing step (outside this repository, with its own keys) signs Release and
#            produces InRelease and Release.gpg. No private key or keychain item is used here.
#
#   stage    Takes the signed directory and writes the index files of one suite on a NEW LOCAL
#            branch. It also adds the new .deb to the shared pool, unless the same bytes are already
#            there. It creates one local commit and NEVER pushes.
#
# Suites: "stable" and "pilot". --suite is required (no default). Each suite keeps its index under dists/<suite>/.
# Both suites share one pool: pool/main/c/conet-node/.
#
# Bash 3.2 compatible (the default bash on macOS). Python 3 is used for file parsing.
set -euo pipefail

PROG=$(basename "$0")
DEFAULT_BASE_REF="origin/apt-pages"
POOL_PREFIX="pool/main/c/conet-node/"
PILOT_LABEL="CoNET-SI Rust Pilot"

die() {
  echo "$PROG: $*" >&2
  exit 1
}

usage() {
  cat <<'USAGE'
Usage:
  stage-apt-pages.sh prepare --repo DIR --deb FILE --build-record FILE --build-record-ext FILE \
      --out-dir DIR --repository-url URL --host-class TEXT --suite pilot|stable \
      [--init-from-stable] [--base-ref REF]
  stage-apt-pages.sh stage --repo DIR --deb FILE --signed-dir DIR --branch NAME \
      (--keyring FILE | --skip-signature-check) --suite pilot|stable [--base-ref REF]

--suite has no default: give pilot or stable. Default --base-ref origin/apt-pages
--init-from-stable: only with --suite pilot, and only while dists/pilot is absent on the base ref.
stage never pushes. Signature verification needs a PUBLIC keyring in binary (gpg) form.
USAGE
}

check_suite() {
  case "$1" in
    pilot|stable) ;;
    *) usage >&2; die "--suite is required and must be pilot or stable, got: '$1'" ;;
  esac
}

cmd_prepare() {
  local repo="" deb="" rec="" ext="" out="" repo_url="" host_class="" base_ref="$DEFAULT_BASE_REF"
  local suite="" init_from_stable=0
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
      --suite) suite="${2:-}"; shift 2 ;;
      --init-from-stable) init_from_stable=1; shift ;;
      -h|--help) usage; exit 0 ;;
      *) usage >&2; die "unknown prepare argument: $1" ;;
    esac
  done
  check_suite "$suite"
  if [ "$init_from_stable" -eq 1 ] && [ "$suite" != "pilot" ]; then
    die "--init-from-stable is valid only with --suite pilot"
  fi
  [ -d "$repo" ] || die "--repo must be an existing git clone"
  [ -f "$deb" ] || die "--deb file not found"
  [ -f "$rec" ] || die "--build-record file not found"
  [ -f "$ext" ] || die "--build-record-ext file not found"
  [ -n "$out" ] || die "--out-dir is required"
  [ -n "$repo_url" ] || die "--repository-url is required"
  [ -n "$host_class" ] || die "--host-class is required"
  git -C "$repo" rev-parse --verify --quiet "${base_ref}^{commit}" >/dev/null || die "cannot resolve $base_ref"
  mkdir -p "$out"

  python3 -I - "$repo" "$base_ref" "$deb" "$rec" "$ext" "$out" "$repo_url" "$host_class" "$suite" "$init_from_stable" <<'PY'
import datetime
import email.utils
import hashlib
import io
import json
import subprocess
import sys
import tarfile
from pathlib import Path

repo, base_ref, deb_path, rec_path, ext_path, out_dir, repo_url, host_class, suite, init_flag = sys.argv[1:11]
init_from_stable = init_flag == "1"
POOL = "pool/main/c/conet-node/"
PACKAGES_REL = "main/binary-amd64/Packages"
DIST = "dists/" + suite + "/"
PILOT_LABEL = "CoNET-SI Rust Pilot"


def fail(msg):
    raise SystemExit("prepare: " + msg)


def sha(data):
    return hashlib.sha256(data).hexdigest()


def git_blob(path):
    # Bytes of base_ref:path, or None when the path is absent there.
    proc = subprocess.run(["git", "-C", repo, "cat-file", "blob", f"{base_ref}:{path}"], capture_output=True)
    return proc.stdout if proc.returncode == 0 else None


def git_required(path):
    data = git_blob(path)
    if data is None:
        fail(f"cannot read {base_ref}:{path}")
    return data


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


def release_header(text, now, overrides):
    # Header fields of the base Release, up to its SHA256 section. Date is refreshed and the
    # fields in overrides are replaced or added.
    lines, seen = [], set()
    for line in text.split("\n"):
        if line == "SHA256:":
            break
        if line.startswith("Date:"):
            lines.append("Date: " + now)
            continue
        key = line.split(":", 1)[0]
        if key in overrides:
            lines.append(f"{key}: {overrides[key]}")
            seen.add(key)
        else:
            lines.append(line)
    for key, value in overrides.items():
        if key not in seen:
            lines.append(f"{key}: {value}")
    return lines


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
dist_present = git_blob(DIST + "Release") is not None
overrides = {}
if init_from_stable:
    if dist_present or git_blob(DIST + PACKAGES_REL) is not None or git_blob(DIST + "PROVENANCE.json") is not None:
        fail(f"{base_ref} already has {DIST}; --init-from-stable refuses to overwrite it")
    old_packages = b""
    old_prov = None
    old_release = git_required("dists/stable/Release")
    overrides = {"Suite": suite, "Codename": suite, "Label": PILOT_LABEL}
else:
    if not dist_present:
        hint = " (the first pilot publish needs --init-from-stable)" if suite == "pilot" else ""
        fail(f"{base_ref} has no {DIST}{hint}")
    old_packages = git_required(DIST + PACKAGES_REL)
    old_release = git_required(DIST + "Release")
    old_prov = json.loads(git_required(DIST + "PROVENANCE.json").decode("utf-8"))

old_text = old_packages.decode("utf-8")
if any(line == f"Version: {version}" for line in old_text.splitlines()):
    fail("this version is already in the index")
pool_bytes = git_blob(filename)
reuse_pool = pool_bytes is not None
if reuse_pool and (sha(pool_bytes) != rec_deb["sha256"] or len(pool_bytes) != rec_deb["bytes"]):
    fail(f"{filename} is already on {base_ref} with different bytes; refusing")

stanza = control.rstrip("\n") + "\n" + f"Filename: {filename}\nSize: {len(deb_bytes)}\nSHA256: {rec_deb['sha256']}\n"
packages = ((stanza + "\n" + old_text) if old_text else stanza).encode("utf-8")

now = email.utils.format_datetime(datetime.datetime.now(datetime.timezone.utc), usegmt=True)
release_lines = release_header(old_release.decode("utf-8"), now, overrides)

previous = []
if old_prov is not None:
    previous = [old_prov["current"]] + old_prov.get("previous", [])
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
        "filename": DIST + PACKAGES_REL,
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
new_prov = {"current": new_current, "previous": previous}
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
    "suite": suite,
    "init_from_stable": init_from_stable,
    "reused_pool_entry": reuse_pool,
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
print(f"prepared suite={suite} version={version} filename={filename} pool_reused={'yes' if reuse_pool else 'no'}")
print(f"Packages sha256={sha(packages)}")
print(f"Release sha256={sha(release)}")
print(f"PROVENANCE.json sha256={sha(provenance)}")
PY
  echo "$PROG: prepare finished for suite $suite; the signing step signs $out/Release (not in this repository)"
}

cmd_stage() {
  local repo="" deb="" signed="" branch="" keyring="" skip_sig=0 base_ref="$DEFAULT_BASE_REF"
  local suite=""
  while [ $# -gt 0 ]; do
    case "$1" in
      --repo) repo="${2:-}"; shift 2 ;;
      --deb) deb="${2:-}"; shift 2 ;;
      --signed-dir) signed="${2:-}"; shift 2 ;;
      --branch) branch="${2:-}"; shift 2 ;;
      --keyring) keyring="${2:-}"; shift 2 ;;
      --skip-signature-check) skip_sig=1; shift ;;
      --suite) suite="${2:-}"; shift 2 ;;
      --base-ref) base_ref="${2:-}"; shift 2 ;;
      -h|--help) usage; exit 0 ;;
      *) usage >&2; die "unknown stage argument: $1" ;;
    esac
  done
  check_suite "$suite"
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

  # 2. the signed set must belong to this suite and be self-consistent before anything is written
  local verified filename version_line reuse
  verified=$(python3 -I - "$signed" "$deb" "$repo" "$base_sha" "$suite" <<'PY'
import hashlib
import json
import subprocess
import sys
from pathlib import Path

signed, deb_path = Path(sys.argv[1]), Path(sys.argv[2])
repo, base_sha, suite = sys.argv[3], sys.argv[4], sys.argv[5]
PACKAGES_REL = "main/binary-amd64/Packages"
DIST = "dists/" + suite + "/"


def fail(msg):
    raise SystemExit("stage: " + msg)


def sha(data):
    return hashlib.sha256(data).hexdigest()


def base_blob(path):
    proc = subprocess.run(["git", "-C", repo, "cat-file", "blob", f"{base_sha}:{path}"], capture_output=True)
    return proc.stdout if proc.returncode == 0 else None


for rel in ("InRelease", "Release", "Release.gpg", "PROVENANCE.json", PACKAGES_REL):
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
for rel in ("PROVENANCE.json", PACKAGES_REL):
    data = (signed / rel).read_bytes()
    if listed.get(rel) != (sha(data), len(data)):
        fail(f"Release does not list {rel} with its current digest")
deb_bytes = deb_path.read_bytes()
deb_sha = sha(deb_bytes)
packages_text = (signed / PACKAGES_REL).read_text(encoding="utf-8")
hits = []
for stanza in packages_text.split("\n\n"):
    lines = stanza.splitlines()
    if lines and f"SHA256: {deb_sha}" in lines:
        hits.append(lines)
if len(hits) != 1:
    fail("Packages must carry exactly one stanza for this .deb")
fn = [l[len("Filename: "):] for l in hits[0] if l.startswith("Filename: ")]
if len(fn) != 1 or not fn[0].endswith("/" + deb_path.name) or ".." in fn[0]:
    fail("Filename in Packages does not name this .deb")
if f"Size: {len(deb_bytes)}" not in hits[0]:
    fail("Size in Packages does not match the .deb")
prov = json.loads((signed / "PROVENANCE.json").read_text(encoding="utf-8"))
cur = prov["current"]
pkg = cur["package"]
if pkg["sha256"] != deb_sha or pkg["filename"] != fn[0] or pkg["bytes"] != len(deb_bytes):
    fail("PROVENANCE.json current entry does not match the .deb")
index_name = cur.get("index", {}).get("filename")
if index_name != DIST + PACKAGES_REL:
    fail(f"PROVENANCE.json index.filename is {index_name!r}, not {DIST + PACKAGES_REL!r}; "
         f"the signed set was not prepared for --suite {suite}")
version = pkg["version"]
if f"Version: {version}" not in hits[0]:
    fail("the stanza for this .deb does not carry its version")
if sum(1 for line in packages_text.splitlines() if line == f"Version: {version}") != 1:
    fail("signed Packages must carry this version exactly once")
old_index = base_blob(DIST + PACKAGES_REL)
if old_index is not None and any(line == f"Version: {version}" for line in old_index.decode("utf-8").splitlines()):
    fail(f"{DIST + PACKAGES_REL} on the base already carries version {version}")
pool_bytes = base_blob(fn[0])
if pool_bytes is None:
    reuse = False
elif sha(pool_bytes) == deb_sha and len(pool_bytes) == len(deb_bytes):
    reuse = True
else:
    fail(f"{fn[0]} is already on the base with different bytes; refusing")
print("filename=" + fn[0])
print("version=" + version)
print("reuse=" + ("1" if reuse else "0"))
PY
  ) || die "signed set failed the consistency check"
  filename=$(printf '%s\n' "$verified" | grep '^filename=' | cut -d= -f2-)
  version_line=$(printf '%s\n' "$verified" | grep '^version=' | cut -d= -f2-)
  reuse=$(printf '%s\n' "$verified" | grep '^reuse=' | cut -d= -f2-)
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

  # 4. expected change set: an index file is M when the base already has it, A otherwise.
  #    The .deb is A unless the same bytes are already in the shared pool (reuse=1).
  local index_list="InRelease PROVENANCE.json Release Release.gpg main/binary-amd64/Packages"
  local expected="" new_paths="" status rel
  for rel in $index_list; do
    if git -C "$repo" cat-file -e "${base_sha}:dists/${suite}/${rel}" 2>/dev/null; then
      status=M
    else
      status=A
      new_paths="$new_paths dists/${suite}/${rel}"
    fi
    expected="${expected}${status}"$'\t'"dists/${suite}/${rel}"$'\n'
  done
  if [ "$reuse" = "0" ]; then
    expected="${expected}A"$'\t'"${filename}"$'\n'
    new_paths="$new_paths $filename"
  fi
  expected=$(printf '%s' "$expected" | LC_ALL=C sort)

  # 5. write the files on a new local branch
  git -C "$repo" checkout -q -b "$branch" "$base_sha" || die "cannot create branch $branch"
  mkdir -p "$repo/dists/${suite}/main/binary-amd64"
  for rel in $index_list; do
    cp "$signed/$rel" "$repo/dists/${suite}/${rel}"
    git -C "$repo" add -- "dists/${suite}/${rel}"
  done
  if [ "$reuse" = "0" ]; then
    mkdir -p "$(dirname "$repo/$filename")"
    cp "$deb" "$repo/$filename"
    git -C "$repo" add -- "$filename"
  else
    echo "$PROG: $filename already in the shared pool with the same bytes; pool not written"
  fi

  # 6. the staged change set must be exactly the expected one
  local actual post n new_sha
  actual=$(git -C "$repo" diff --cached --name-status | LC_ALL=C sort)
  if [ "$actual" != "$expected" ]; then
    echo "$PROG: staged changes were:" >&2
    printf '%s\n' "$actual" >&2
    git -C "$repo" reset -q --hard "$base_sha"
    for rel in $new_paths; do
      rm -f "$repo/$rel"
    done
    die "staged changes are not exactly the expected set; nothing committed"
  fi
  echo "$PROG: staged changes match the expected set"

  # 7. one local commit. No push.
  git -C "$repo" commit -q -m "Stage APT ${suite} index for ${version_line} (local commit, not pushed)"
  new_sha=$(git -C "$repo" rev-parse HEAD)
  post=$(git -C "$repo" diff --name-status "$base_sha" HEAD | LC_ALL=C sort)
  [ "$post" = "$expected" ] || die "committed change set differs from the expected set"
  n=$(printf '%s\n' "$expected" | grep -c .)
  echo "branch=$branch"
  echo "commit=$new_sha"
  echo "base=$base_sha"
  echo "suite=$suite"
  if [ "$reuse" = "1" ]; then
    echo "changes=$n (index/signature only; .deb reused from the shared pool)"
  else
    echo "changes=$n (index/signature plus one new .deb)"
  fi
  echo "$PROG: not pushed"
}

case "${1:-}" in
  prepare) shift; cmd_prepare "$@" ;;
  stage) shift; cmd_stage "$@" ;;
  -h|--help) usage; exit 0 ;;
  "") usage >&2; exit 2 ;;
  *) usage >&2; die "unknown subcommand: $1" ;;
esac
