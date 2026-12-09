#!/usr/bin/env bash
# Guest side, OFFLINE. Builds the release binaries from the sealed bundle, packages them with the
# project's scripts/build_deb.py, and writes BUILD-RECORD.txt and BUILD-RECORD-EXT.json.
#
# Requires a guest prepared by provision-guest.sh and a passing guest-preflight.sh. The build
# does not use the network: crates come from the locked, checksum-verified local cache.
# Any failed check stops the run; nothing is "fixed up" and continued.
#
# Build settings: empty target directory, --locked --offline, the cross target only, no cargo
# feature flags, a cleared environment (env -i) that carries only the variables named in
# BUILD-RECORD-EXT.json, and no SOURCE_DATE_EPOCH for cargo (build_deb.py sets it for dpkg-deb only).
# Path-remapping flags (remap-path-prefix, trim-paths) are deliberately not used.
#
# Usage: see usage() below.
set -euo pipefail
umask 0022

usage() {
  cat <<'USAGE'
Usage: build-release.sh [options]

  --bundle FILE                 frozen-source.bundle (required)
  --expect-bundle-sha256 H      (required)
  --expect-commit SHA           (required)
  --expect-tree SHA             (required)
  --expect-cargo-lock-sha256 H  (required)
  --expect-ls-tree-sha256 H     (required)
  --expect-crates N             number of registry packages in Cargo.lock (required)
  --clone-dir DIR               absolute path of the fresh clone; must not exist (required)
  --cargo-home DIR              absolute CARGO_HOME prepared by provision-guest.sh (required)
  --rustup-home DIR             absolute RUSTUP_HOME (required)
  --out-dir DIR                 absolute output directory; must exist or be creatable (required)
  --script-dir DIR             directory with the guest scripts (required)
  --expect-sha256 NAME=H        expected digest of a guest script; repeat per script (required)
  --replaces VERSION            version the new package must sort above (required)
  --mode MODE                   VALIDATION-ONLY or FORMAL (required)
  --target TRIPLE               default x86_64-unknown-linux-gnu
USAGE
}

BUNDLE=""
EXPECT_BUNDLE=""
EXPECT_COMMIT=""
EXPECT_TREE=""
EXPECT_LOCK=""
EXPECT_LSTREE=""
EXPECT_CRATES=""
CLONE_DIR=""
CARGO_HOME_DIR=""
RUSTUP_HOME_DIR=""
OUT_DIR=""
SCRIPT_DIR=""
REPLACES=""
MODE=""
TARGET="x86_64-unknown-linux-gnu"
CROSS_CC="x86_64-linux-gnu-gcc"
CROSS_CXX="x86_64-linux-gnu-g++"
CROSS_AR="x86_64-linux-gnu-ar"
EXPECT_RUSTC_COMMIT="48a229cea"
EXPECT_CARGO_COMMIT="797e8a9bc"
SCRIPT_PAIRS=()

while [ $# -gt 0 ]; do
  case "$1" in
    --bundle) BUNDLE="${2:-}"; shift 2 ;;
    --expect-bundle-sha256) EXPECT_BUNDLE="${2:-}"; shift 2 ;;
    --expect-commit) EXPECT_COMMIT="${2:-}"; shift 2 ;;
    --expect-tree) EXPECT_TREE="${2:-}"; shift 2 ;;
    --expect-cargo-lock-sha256) EXPECT_LOCK="${2:-}"; shift 2 ;;
    --expect-ls-tree-sha256) EXPECT_LSTREE="${2:-}"; shift 2 ;;
    --expect-crates) EXPECT_CRATES="${2:-}"; shift 2 ;;
    --clone-dir) CLONE_DIR="${2:-}"; shift 2 ;;
    --cargo-home) CARGO_HOME_DIR="${2:-}"; shift 2 ;;
    --rustup-home) RUSTUP_HOME_DIR="${2:-}"; shift 2 ;;
    --out-dir) OUT_DIR="${2:-}"; shift 2 ;;
    --script-dir) SCRIPT_DIR="${2:-}"; shift 2 ;;
    --expect-sha256) SCRIPT_PAIRS[${#SCRIPT_PAIRS[@]}]="${2:-}"; shift 2 ;;
    --replaces) REPLACES="${2:-}"; shift 2 ;;
    --mode) MODE="${2:-}"; shift 2 ;;
    --target) TARGET="${2:-}"; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    *) usage >&2; echo "unknown argument: $1" >&2; exit 2 ;;
  esac
done

fail_args() {
  echo "build-release.sh: $*" >&2
  exit 2
}

[ -n "$BUNDLE" ] && [ -f "$BUNDLE" ] || fail_args "--bundle file not found"
[ -n "$EXPECT_BUNDLE" ] && [ -n "$EXPECT_COMMIT" ] && [ -n "$EXPECT_TREE" ] || fail_args "expected commit, tree and bundle digests are required"
[ -n "$EXPECT_LOCK" ] && [ -n "$EXPECT_LSTREE" ] && [ -n "$EXPECT_CRATES" ] || fail_args "expected lock, ls-tree and crate count are required"
[ -n "$REPLACES" ] || fail_args "--replaces is required"
case "$MODE" in VALIDATION-ONLY|FORMAL) ;; *) fail_args "--mode must be VALIDATION-ONLY or FORMAL" ;; esac
[ -d "$SCRIPT_DIR" ] || fail_args "--script-dir not found"
[ "${#SCRIPT_PAIRS[@]}" -ge 1 ] || fail_args "at least one --expect-sha256 NAME=H is required"
for p in "$CLONE_DIR" "$CARGO_HOME_DIR" "$RUSTUP_HOME_DIR" "$OUT_DIR"; do
  case "$p" in /*) ;; *) fail_args "paths must be absolute: $p" ;; esac
  case "$p" in *[!A-Za-z0-9._/+-]*) fail_args "path has characters outside the allowed set: $p" ;; esac
done
[ ! -e "$CLONE_DIR" ] || fail_args "--clone-dir must not exist; a build always starts from a fresh clone"

mkdir -p "$OUT_DIR"
LOG_FILE="$OUT_DIR/build-release.log"
: > "$LOG_FILE"

step() {
  printf '%s %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$*" | tee -a "$LOG_FILE"
}

die() {
  step "FAIL $*"
  exit 1
}

sha256_of() {
  sha256sum "$1" | cut -d' ' -f1
}

# Clean environment for every build step. Only these names reach the build.
BUILD_PATH="$CARGO_HOME_DIR/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
TARGET_ENV=$(printf '%s' "$TARGET" | tr '-' '_')
ENV_NAMES="PATH,HOME,LANG,LC_ALL,CARGO_HOME,RUSTUP_HOME,CC_${TARGET_ENV},CXX_${TARGET_ENV},AR_${TARGET_ENV}"
clean_env() {
  env -i \
    PATH="$BUILD_PATH" HOME="$HOME" LANG=C.UTF-8 LC_ALL=C.UTF-8 \
    CARGO_HOME="$CARGO_HOME_DIR" RUSTUP_HOME="$RUSTUP_HOME_DIR" \
    "CC_${TARGET_ENV}=$CROSS_CC" "CXX_${TARGET_ENV}=$CROSS_CXX" "AR_${TARGET_ENV}=$CROSS_AR" \
    "$@"
}

step "start mode=$MODE target=$TARGET"

# ---- 1. inputs and guest scripts --------------------------------------------------
for pair in "${SCRIPT_PAIRS[@]}"; do
  name=${pair%%=*}
  want=${pair#*=}
  [ -f "$SCRIPT_DIR/$name" ] || die "guest script missing: $name"
  got=$(sha256_of "$SCRIPT_DIR/$name")
  [ "$got" = "$want" ] || die "script $name sha256 $got, expected $want"
  step "script_sha256_ok=$name"
done

got=$(sha256_of "$BUNDLE")
[ "$got" = "$EXPECT_BUNDLE" ] || die "bundle sha256 $got, expected $EXPECT_BUNDLE"
step "bundle_sha256_ok=1"

HEADS=$(git bundle list-heads "$BUNDLE")
grep -q "^${EXPECT_COMMIT} HEAD\$" <<< "$HEADS" || die "bundle HEAD is not $EXPECT_COMMIT"
step "bundle_head_ok=1"

# ---- 2. fresh clone and identity checks ----------------------------------------------
git clone --quiet "$BUNDLE" "$CLONE_DIR" || die "git clone of the bundle failed"
HEAD_NOW=$(git -C "$CLONE_DIR" rev-parse HEAD)
[ "$HEAD_NOW" = "$EXPECT_COMMIT" ] || die "clone HEAD $HEAD_NOW, expected $EXPECT_COMMIT"
step "head_ok=$HEAD_NOW"

TREE_NOW=$(git -C "$CLONE_DIR" rev-parse 'HEAD^{tree}')
[ "$TREE_NOW" = "$EXPECT_TREE" ] || die "tree $TREE_NOW, expected $EXPECT_TREE"
step "tree_ok=$TREE_NOW"

LOCK_NOW=$(sha256_of "$CLONE_DIR/Cargo.lock")
[ "$LOCK_NOW" = "$EXPECT_LOCK" ] || die "Cargo.lock sha256 $LOCK_NOW, expected $EXPECT_LOCK"
step "cargo_lock_sha256_ok=$LOCK_NOW"

LSTREE_NOW=$(git -C "$CLONE_DIR" ls-tree -r HEAD | sha256sum | cut -d' ' -f1)
[ "$LSTREE_NOW" = "$EXPECT_LSTREE" ] || die "ls-tree sha256 $LSTREE_NOW, expected $EXPECT_LSTREE"
step "ls_tree_sha256_ok=$LSTREE_NOW"

[ -z "$(git -C "$CLONE_DIR" status --porcelain)" ] || die "fresh clone is not clean"
[ ! -e "$CLONE_DIR/target" ] || die "target directory exists before build"
step "clone_clean_empty_target=1"

# ---- 3. toolchain identity -------------------------------------------------------------
export CARGO_HOME="$CARGO_HOME_DIR"
export RUSTUP_HOME="$RUSTUP_HOME_DIR"
RUSTC_VV=$(clean_env rustc -vV) || die "rustc -vV failed"
grep -q "commit-hash: ${EXPECT_RUSTC_COMMIT}" <<< "$RUSTC_VV" || die "rustc commit is not $EXPECT_RUSTC_COMMIT"
CARGO_V=$(clean_env cargo -V) || die "cargo -V failed"
printf '%s' "$CARGO_V" | grep -q "$EXPECT_CARGO_COMMIT" || die "cargo commit is not $EXPECT_CARGO_COMMIT"
step "toolchain_ok rustc=$(printf '%s' "$RUSTC_VV" | head -n 1) cargo=$CARGO_V"

# ---- 4. locked crates from the local cache ----------------------------------------------
if ! python3 -I - "$CLONE_DIR/Cargo.lock" "$CARGO_HOME_DIR/registry/cache" "$EXPECT_CRATES" >> "$LOG_FILE" 2>&1 <<'PY'
import glob
import hashlib
import os
import sys
import tomllib

lock_path, cache_root, expect_text = sys.argv[1], sys.argv[2], sys.argv[3]
expect = int(expect_text)
with open(lock_path, "rb") as fh:
    lock = tomllib.load(fh)
packages = lock.get("package", [])
registry = [p for p in packages if str(p.get("source", "")).startswith("registry+")]
foreign = [p for p in packages if "source" in p and not str(p.get("source", "")).startswith("registry+")]
problems = []
if foreign:
    problems.append(f"lock has {len(foreign)} non-registry sources")
if len(registry) != expect:
    problems.append(f"registry packages {len(registry)} != expected {expect}")
checked = 0
for p in registry:
    name, version, checksum = p["name"], p["version"], p.get("checksum", "")
    found = glob.glob(os.path.join(cache_root, "*", f"{name}-{version}.crate"))
    if len(found) != 1:
        problems.append(f"{name}-{version}.crate found {len(found)} times")
        continue
    with open(found[0], "rb") as fh:
        digest = hashlib.sha256(fh.read()).hexdigest()
    if not checksum or digest != checksum:
        problems.append(f"checksum mismatch for {name}-{version}")
    else:
        checked += 1
cache_files = glob.glob(os.path.join(cache_root, "*", "*.crate"))
if len(cache_files) != expect:
    problems.append(f"cache holds {len(cache_files)} .crate files, expected {expect}")
print(f"crates_locked_registry={len(registry)} crates_checksum_match={checked} crates_cache_files={len(cache_files)}")
for item in problems:
    print("crate_problem=" + item)
sys.exit(1 if problems else 0)
PY
then
  die "crate verification failed"
fi

# ---- 5. build -----------------------------------------------------------------------------
step "cargo build --release --locked --offline -v (cleared env, no feature flags)"
(
  cd "$CLONE_DIR"
  clean_env cargo build --release --locked --offline -v -p conet-node -p si-signer --target "$TARGET"
) > "$OUT_DIR/cargo-build-v.log" 2>&1 || die "cargo build failed; see cargo-build-v.log"
step "default_release_build_rc=0"

TEST_FAULT_IN_LOG=$(grep -c -F 'feature="test-fault"' "$OUT_DIR/cargo-build-v.log" || true)
[ "$TEST_FAULT_IN_LOG" -eq 0 ] || die "build log names feature test-fault $TEST_FAULT_IN_LOG times"
step "test_fault_in_build_log=0"

(
  cd "$CLONE_DIR"
  clean_env cargo tree -e features,no-dev --locked --offline -p conet-node -p si-signer --target "$TARGET"
) > "$OUT_DIR/cargo-tree-features.txt" 2>&1 || die "cargo tree failed"
TEST_FAULT_IN_TREE=$(grep -c 'test-fault' "$OUT_DIR/cargo-tree-features.txt" || true)
[ "$TEST_FAULT_IN_TREE" -eq 0 ] || die "feature tree names test-fault $TEST_FAULT_IN_TREE times"
step "test_fault_in_feature_tree=0"

[ -z "$(git -C "$CLONE_DIR" status --porcelain)" ] || die "checkout is not clean after the build"
step "post_build_checkout_clean=1"

BIN_DIR="$CLONE_DIR/target/$TARGET/release"
[ -f "$BIN_DIR/conet-node" ] && [ -f "$BIN_DIR/conet-signer" ] || die "release binaries missing"

# ---- 6. scan both ELF files (machine, glibc ceiling, test-input markers, symbols) ---------
if ! python3 -I - "$CLONE_DIR/scripts/build_deb.py" "$OUT_DIR/elf-scan.json" "$BIN_DIR/conet-node" "$BIN_DIR/conet-signer" >> "$LOG_FILE" 2>&1 <<'PY'
import ast
import hashlib
import json
import re
import subprocess
import sys
from pathlib import Path

build_deb, out_json = sys.argv[1], sys.argv[2]
binaries = sys.argv[3:]
GLIBC_CEILING = (2, 43)

# The marker list is read from the project's own build script, not copied here.
tree = ast.parse(Path(build_deb).read_text(encoding="utf-8"))
markers = []
for node in tree.body:
    if isinstance(node, ast.Assign) and any(getattr(t, "id", None) == "TEST_INPUT_MARKERS" for t in node.targets):
        markers = [ast.literal_eval(e) for e in node.value.elts]
if not markers or not all(isinstance(m, bytes) for m in markers):
    sys.exit("TEST_INPUT_MARKERS not readable from build_deb.py")

result = {"marker_list_count": len(markers), "binaries": {}}
problems = []
for path in binaries:
    data = Path(path).read_bytes()
    name = Path(path).name
    elf64_x86_64 = data[:4] == b"\x7fELF" and data[4] == 2 and data[18:20] == b"\x3e\x00"
    versions = [(int(a), int(b)) for a, b in re.findall(rb"GLIBC_(\d+)\.(\d+)", data)]
    glibc_max = max(versions) if versions else (0, 0)
    marker_hits = sum(data.count(m) for m in markers)
    try:
        nm_out = subprocess.run(["nm", path], capture_output=True, text=True).stdout
        evidence_symbols = sum(1 for line in nm_out.splitlines() if "evidence" in line.lower())
    except OSError:
        evidence_symbols = None
        problems.append(f"{name}: nm is not available, symbol check cannot run")
    result["binaries"][name] = {
        "sha256": hashlib.sha256(data).hexdigest(),
        "bytes": len(data),
        "elf64_x86_64": elf64_x86_64,
        "glibc_max": f"{glibc_max[0]}.{glibc_max[1]}",
        "marker_hits": marker_hits,
        "evidence_symbols": evidence_symbols,
    }
    if not elf64_x86_64:
        problems.append(f"{name}: not an ELF64 x86-64 file")
    if glibc_max > GLIBC_CEILING:
        problems.append(f"{name}: needs glibc {glibc_max[0]}.{glibc_max[1]} above the ceiling")
    if marker_hits:
        problems.append(f"{name}: test-input markers present ({marker_hits})")
    if evidence_symbols:
        problems.append(f"{name}: evidence symbols present ({evidence_symbols})")
    print(f"elf {name} x86_64={int(elf64_x86_64)} glibc_max={glibc_max[0]}.{glibc_max[1]} marker_hits={marker_hits} evidence_symbols={evidence_symbols}")

Path(out_json).write_text(json.dumps(result, indent=2, sort_keys=True) + "\n", encoding="utf-8")
for item in problems:
    print("elf_problem=" + item)
sys.exit(1 if problems else 0)
PY
then
  die "ELF scan failed; see build-release.log"
fi
step "elf_scan=PASS (details in elf-scan.json)"

# ---- 7. package with the project's build script ---------------------------------------------
(
  cd "$CLONE_DIR"
  clean_env python3 -I scripts/build_deb.py --out "$OUT_DIR" --bin-dir "$BIN_DIR" --timestamp-version --replaces "$REPLACES"
) > "$OUT_DIR/build-deb.log" 2>&1 || die "build_deb.py failed; see build-deb.log"
REC="$OUT_DIR/BUILD-RECORD.txt"
[ -f "$REC" ] || die "BUILD-RECORD.txt not written"
step "build_deb=PASS"

VERSION=$(grep '^version ' "$REC" | cut -d' ' -f2)
REC_COMMIT=$(grep '^commit ' "$REC" | cut -d' ' -f2)
SDE=$(grep '^source_date_epoch ' "$REC" | cut -d' ' -f2)
DEB_LINE=$(grep '^deb ' "$REC" || true)
[ -n "$DEB_LINE" ] || die "BUILD-RECORD.txt has no deb line"
DEB_NAME=$(printf '%s\n' "$DEB_LINE" | cut -d' ' -f2)
DEB_SHA=$(printf '%s\n' "$DEB_LINE" | cut -d' ' -f4)
DEB_BYTES=$(printf '%s\n' "$DEB_LINE" | cut -d' ' -f6)
[ "$REC_COMMIT" = "$EXPECT_COMMIT" ] || die "BUILD-RECORD commit $REC_COMMIT differs from the release commit"
[ -f "$OUT_DIR/$DEB_NAME" ] || die "deb file missing: $DEB_NAME"
[ "$(sha256_of "$OUT_DIR/$DEB_NAME")" = "$DEB_SHA" ] || die "deb sha256 differs from BUILD-RECORD"
step "record_commit_ok=1 deb=$DEB_NAME"

# ---- 8. version order: positive control and date-form negative control -----------------
dpkg --compare-versions "$VERSION" gt "$REPLACES" || die "$VERSION does not sort above $REPLACES"
step "version_gt_replaces=1"
UPSTREAM=${VERSION%%+git*}
DATE_DAY=$(date -u -d "@$SDE" +%Y%m%d)
DATE_FORM="${UPSTREAM}+git${DATE_DAY}.${REC_COMMIT:0:8}-1"
dpkg --compare-versions "$DATE_FORM" lt "$VERSION" || die "negative control failed: date-only form does not sort below the timestamp form"
step "version_date_form_lt_timestamp_form=1 date_form=$DATE_FORM"

# ---- 9. unpack the package and compare its ELF files with the record -------------------------
EXTRACT=$(mktemp -d)
trap 'rm -rf "$EXTRACT"' EXIT
dpkg-deb -x "$OUT_DIR/$DEB_NAME" "$EXTRACT/unpacked" || die "dpkg-deb -x failed"
MATCHES=0
for bin in conet-node conet-signer; do
  want=$(grep "^elf $bin sha256 " "$REC" | cut -d' ' -f4)
  got=$(sha256_of "$EXTRACT/unpacked/usr/lib/conet-node/$bin")
  [ "$got" = "$want" ] || die "$bin in the package ($got) differs from BUILD-RECORD ($want)"
  MATCHES=$((MATCHES + 1))
done
step "package_extracted_elf_matches=$MATCHES/2"

# ---- 10. BUILD-RECORD-EXT.json -----------------------------------------------------------------
python3 -I - "$OUT_DIR/BUILD-RECORD-EXT.json" \
  "mode=$MODE" \
  "commit=$EXPECT_COMMIT" \
  "tree=$EXPECT_TREE" \
  "cargo_lock_sha256=$EXPECT_LOCK" \
  "ls_tree_sha256=$EXPECT_LSTREE" \
  "bundle_sha256=$EXPECT_BUNDLE" \
  "version=$VERSION" \
  "replaces=$REPLACES" \
  "source_date_epoch=$SDE" \
  "target=$TARGET" \
  "cross_cc=$CROSS_CC" \
  "cross_cxx=$CROSS_CXX" \
  "cross_ar=$CROSS_AR" \
  "env_var_names=$ENV_NAMES" \
  "rustc_vV_first_line=$(printf '%s' "$RUSTC_VV" | head -n 1)" \
  "cargo_V=$CARGO_V" \
  "cargo_build_log_sha256=$(sha256_of "$OUT_DIR/cargo-build-v.log")" \
  "cargo_tree_sha256=$(sha256_of "$OUT_DIR/cargo-tree-features.txt")" \
  "deb_name=$DEB_NAME" \
  "deb_sha256=$DEB_SHA" \
  "deb_bytes=$DEB_BYTES" \
  "package_extracted_elf_matches=$MATCHES/2" \
  "utc=$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
  "elf_scan_file_sha256=$(sha256_of "$OUT_DIR/elf-scan.json")" \
  "elf_scan_file=$OUT_DIR/elf-scan.json" \
  "build_record_file=$REC" \
  "script=$(for pair in "${SCRIPT_PAIRS[@]}"; do printf '%s ' "$pair"; done)" <<'PY'
import hashlib
import json
import sys
from pathlib import Path

out_path = Path(sys.argv[1])
flat, scripts, elfs = {}, {}, {}
for arg in sys.argv[2:]:
    key, _, value = arg.partition("=")
    if key == "elf_scan_file":
        elfs = json.loads(Path(value).read_text(encoding="utf-8"))
    elif key == "build_record_file":
        flat["build_record_sha256"] = hashlib.sha256(Path(value).read_bytes()).hexdigest()
    elif key == "script":
        for item in value.split():
            name, _, digest = item.partition("=")
            scripts[name] = digest
    else:
        flat[key] = value
flat.pop("elf_scan_file", None)
flat.pop("build_record_file", None)
flat["scripts_sha256"] = scripts
flat["elf"] = elfs
out_path.write_text(json.dumps(flat, indent=2, sort_keys=True) + "\n", encoding="utf-8")
print("BUILD-RECORD-EXT.json written")
PY
step "build_record_ext=written mode=$MODE"
step "RESULT PASS mode=$MODE version=$VERSION deb=$DEB_NAME"
