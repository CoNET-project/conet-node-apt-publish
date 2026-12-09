#!/usr/bin/env bash
# Host side (macOS). Copies the sealed bundle and the guest scripts into one isolated Lima guest,
# runs guest-preflight.sh and build-release.sh there, and copies the logs back to the host.
#
# Every value comes from arguments. Expected digests are passed in from the release record, not
# read from files inside the bundle, and the guest checks them again before it builds.
# This script does not create, start or delete guests (see guest-lifecycle.sh).
#
# Bash 3.2 compatible (the default bash on macOS).
set -euo pipefail

PROG=$(basename "$0")

usage() {
  cat <<'USAGE'
Usage: stage-and-build.sh [options]

  --instance NAME               running, isolated Lima guest (required)
  --bundle FILE                 frozen-source.bundle written by seal-source.py (required)
  --manifest FILE               SOURCE-TRANSFER-MANIFEST.json written by seal-source.py (required)
  --scripts-dir DIR             host directory with guest-preflight.sh and build-release.sh (required)
  --guest-root DIR              absolute guest directory for this run (required)
  --clone-dir DIR               absolute guest path for the fresh clone, must not exist yet (required)
  --cargo-home DIR              absolute guest CARGO_HOME prepared by provision-guest.sh (required)
  --rustup-home DIR             absolute guest RUSTUP_HOME prepared by provision-guest.sh (required)
  --env-manifest FILE           absolute guest path of ENV-MANIFEST.txt from provision-guest.sh (required)
  --host-log-dir DIR            host directory that receives the guest logs (required)
  --expect-commit SHA           release commit, from the release record (required)
  --expect-tree SHA             tree id, from the release record (required)
  --expect-cargo-lock-sha256 H  Cargo.lock digest, from the release record (required)
  --expect-ls-tree-sha256 H     git ls-tree digest, from the release record (required)
  --expect-bundle-sha256 H      bundle digest, from the release record (required)
  --expect-script NAME=H        expected digest of a guest script; repeat for each script (required)
  --expect-crates N             number of locked registry crates (required)
  --replaces VERSION            version that the new package must sort above (required)
  --mode MODE                   VALIDATION-ONLY or FORMAL (required)
  --probe-url URL               https URL the guest must NOT reach; repeat for each URL (required in FORMAL mode)
                                passed to guest-preflight.sh; examples: https://crates.io/ and https://security.ubuntu.com/ubuntu/
                                (allowed characters: A-Za-z0-9._~:/%+=-; VALIDATION-ONLY may omit it, which skips the egress probe)
  --limactl PATH               limactl binary (default: $LIMACTL, else limactl on PATH)
USAGE
}

die() {
  echo "$PROG: $*" >&2
  exit 1
}

sha256_of() {
  local digest _rest
  read -r digest _rest < <(/usr/bin/shasum -a 256 "$1")
  printf '%s' "$digest"
}

INSTANCE=""
BUNDLE=""
MANIFEST=""
SCRIPTS_DIR=""
GUEST_ROOT=""
CLONE_DIR=""
CARGO_HOME_G=""
RUSTUP_HOME_G=""
ENV_MANIFEST_G=""
HOST_LOG_DIR=""
EXPECT_COMMIT=""
EXPECT_TREE=""
EXPECT_LOCK=""
EXPECT_LSTREE=""
EXPECT_BUNDLE=""
EXPECT_CRATES=""
REPLACES=""
MODE=""
PROBE_URLS=()
LIMACTL="${LIMACTL:-limactl}"
SCRIPT_PAIRS=()

while [ $# -gt 0 ]; do
  case "$1" in
    --instance) INSTANCE="${2:-}"; shift 2 ;;
    --bundle) BUNDLE="${2:-}"; shift 2 ;;
    --manifest) MANIFEST="${2:-}"; shift 2 ;;
    --scripts-dir) SCRIPTS_DIR="${2:-}"; shift 2 ;;
    --guest-root) GUEST_ROOT="${2:-}"; shift 2 ;;
    --clone-dir) CLONE_DIR="${2:-}"; shift 2 ;;
    --cargo-home) CARGO_HOME_G="${2:-}"; shift 2 ;;
    --rustup-home) RUSTUP_HOME_G="${2:-}"; shift 2 ;;
    --env-manifest) ENV_MANIFEST_G="${2:-}"; shift 2 ;;
    --host-log-dir) HOST_LOG_DIR="${2:-}"; shift 2 ;;
    --expect-commit) EXPECT_COMMIT="${2:-}"; shift 2 ;;
    --expect-tree) EXPECT_TREE="${2:-}"; shift 2 ;;
    --expect-cargo-lock-sha256) EXPECT_LOCK="${2:-}"; shift 2 ;;
    --expect-ls-tree-sha256) EXPECT_LSTREE="${2:-}"; shift 2 ;;
    --expect-bundle-sha256) EXPECT_BUNDLE="${2:-}"; shift 2 ;;
    --expect-script) SCRIPT_PAIRS[${#SCRIPT_PAIRS[@]}]="${2:-}"; shift 2 ;;
    --expect-crates) EXPECT_CRATES="${2:-}"; shift 2 ;;
    --replaces) REPLACES="${2:-}"; shift 2 ;;
    --mode) MODE="${2:-}"; shift 2 ;;
    --probe-url) PROBE_URLS[${#PROBE_URLS[@]}]="${2:-}"; shift 2 ;;
    --limactl) LIMACTL="${2:-}"; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    *) usage >&2; die "unknown argument: $1" ;;
  esac
done

# ---- argument checks -------------------------------------------------------
[ -n "$INSTANCE" ] || die "--instance is required"
[ -f "$BUNDLE" ] || die "--bundle file not found"
[ -f "$MANIFEST" ] || die "--manifest file not found"
[ -d "$SCRIPTS_DIR" ] || die "--scripts-dir not found"
[ -n "$HOST_LOG_DIR" ] || die "--host-log-dir is required"
[ -n "$EXPECT_COMMIT" ] && [ -n "$EXPECT_TREE" ] && [ -n "$EXPECT_LOCK" ] && [ -n "$EXPECT_LSTREE" ] && [ -n "$EXPECT_BUNDLE" ] || die "expected digests are required"
[ -n "$EXPECT_CRATES" ] && [ -n "$REPLACES" ] || die "--expect-crates and --replaces are required"
[ "${#SCRIPT_PAIRS[@]}" -ge 1 ] || die "at least one --expect-script NAME=H is required"
case "$MODE" in VALIDATION-ONLY|FORMAL) ;; *) die "--mode must be VALIDATION-ONLY or FORMAL" ;; esac
if [ "${#PROBE_URLS[@]}" -gt 0 ]; then
  for url in "${PROBE_URLS[@]}"; do
    case "$url" in https://*) ;; *) die "--probe-url must be an https URL" ;; esac
    case "$url" in *[!A-Za-z0-9._~:/%+=-]*) die "--probe-url contains characters outside A-Za-z0-9._~:/%+=-" ;; esac
  done
fi
if [ "$MODE" = "FORMAL" ] && [ "${#PROBE_URLS[@]}" -eq 0 ]; then die "--probe-url is required in FORMAL mode"; fi
for p in "$GUEST_ROOT" "$CLONE_DIR" "$CARGO_HOME_G" "$RUSTUP_HOME_G" "$ENV_MANIFEST_G"; do
  case "$p" in
    /*) ;;
    *) die "guest paths must be absolute: $p" ;;
  esac
  case "$p" in
    *[!A-Za-z0-9._/+-]*) die "guest path has characters outside the allowed set: $p" ;;
  esac
done
for pair in "${SCRIPT_PAIRS[@]}"; do
  case "$pair" in
    *=*) ;;
    *) die "--expect-script must be NAME=HEX: $pair" ;;
  esac
done

# ---- host-side verification -------------------------------------------------
echo "[host] verify bundle digest against the release record"
actual_bundle=$(sha256_of "$BUNDLE")
[ "$actual_bundle" = "$EXPECT_BUNDLE" ] || die "bundle sha256 mismatch: $actual_bundle"

echo "[host] verify manifest fields against the release record"
python3 -I - "$MANIFEST" "$BUNDLE" "$EXPECT_COMMIT" "$EXPECT_TREE" "$EXPECT_LOCK" "$EXPECT_LSTREE" "$EXPECT_BUNDLE" <<'PY'
import hashlib
import json
import sys
from pathlib import Path

manifest_path, bundle_path = sys.argv[1], sys.argv[2]
expect_commit, expect_tree, expect_lock, expect_lstree, expect_bundle = sys.argv[3:8]
manifest = json.loads(Path(manifest_path).read_text(encoding="utf-8"))
bundle_sha = hashlib.sha256(Path(bundle_path).read_bytes()).hexdigest()
checks = {
    "commit": (manifest.get("commit"), expect_commit),
    "tree": (manifest.get("tree"), expect_tree),
    "cargo_lock_sha256": (manifest.get("cargo_lock_sha256"), expect_lock),
    "ls_tree_sha256": (manifest.get("ls_tree_sha256"), expect_lstree),
    "bundle_sha256": (manifest.get("bundle_sha256", bundle_sha), expect_bundle),
}
bad = [name for name, (got, want) in checks.items() if got != want]
if bad or bundle_sha != expect_bundle:
    print("manifest mismatch: " + ", ".join(bad or ["bundle_sha256"]), file=sys.stderr)
    sys.exit(1)
print("manifest fields match the release record")
PY

for pair in "${SCRIPT_PAIRS[@]}"; do
  name=${pair%%=*}
  want=${pair#*=}
  [ -f "$SCRIPTS_DIR/$name" ] || die "guest script missing on host: $name"
  got=$(sha256_of "$SCRIPTS_DIR/$name")
  [ "$got" = "$want" ] || die "host copy of $name has sha256 $got, expected $want"
done
echo "[host] guest scripts match the expected digests"

mkdir -p "$HOST_LOG_DIR"

# ---- guest helpers -----------------------------------------------------------
guest_exec() {
  local quoted
  quoted=$(printf '%q ' "$@")
  "$LIMACTL" shell "$INSTANCE" -- bash -c "$quoted"
}

guest_copy_to() {
  "$LIMACTL" copy "$1" "$INSTANCE:$2"
}

guest_copy_from() {
  "$LIMACTL" copy "$INSTANCE:$1" "$2"
}

RUN_RECORD="$HOST_LOG_DIR/HOST-RUN-RECORD.txt"
record() {
  printf '%s %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$*" >> "$RUN_RECORD"
}

: > "$RUN_RECORD"
record "instance=$INSTANCE expect_commit=$EXPECT_COMMIT mode=$MODE"
for pair in "${SCRIPT_PAIRS[@]}"; do
  record "expect_script=$pair"
done
PROBE_ARGS=()
if [ "${#PROBE_URLS[@]}" -gt 0 ]; then
  for url in "${PROBE_URLS[@]}"; do
    PROBE_ARGS[${#PROBE_ARGS[@]}]="--probe-url"
    PROBE_ARGS[${#PROBE_ARGS[@]}]="$url"
    record "probe_url=given url=$url (guest egress probe enabled)"
  done
else
  echo "[host] warning: no --probe-url; the guest egress probe is skipped (default-route check still applies)" >&2
  record "probe_url=absent (guest egress probe skipped)"
fi

# ---- transfer ------------------------------------------------------------------
BUNDLE_NAME=$(basename "$BUNDLE")
GUEST_BUNDLE="$GUEST_ROOT/incoming/$BUNDLE_NAME"
GUEST_MANIFEST="$GUEST_ROOT/incoming/$(basename "$MANIFEST")"
GUEST_SCRIPTS="$GUEST_ROOT/scripts"
GUEST_OUT="$GUEST_ROOT/out"

echo "[host] prepare guest directories"
guest_exec mkdir -p "$GUEST_ROOT/incoming" "$GUEST_SCRIPTS" "$GUEST_OUT"
echo "[host] copy bundle and manifest"
guest_copy_to "$BUNDLE" "$GUEST_BUNDLE"
guest_copy_to "$MANIFEST" "$GUEST_MANIFEST"
record "copied bundle to guest"

SCRIPT_ARGS=()
for pair in "${SCRIPT_PAIRS[@]}"; do
  name=${pair%%=*}
  guest_copy_to "$SCRIPTS_DIR/$name" "$GUEST_SCRIPTS/$name"
  SCRIPT_ARGS[${#SCRIPT_ARGS[@]}]="--expect-sha256"
  SCRIPT_ARGS[${#SCRIPT_ARGS[@]}]="$pair"
done
record "copied guest scripts"

# ---- guest preflight -------------------------------------------------------------
echo "[guest] preflight"
PREFLIGHT_RC=0
guest_exec bash "$GUEST_SCRIPTS/guest-preflight.sh" \
  --script-dir "$GUEST_SCRIPTS" \
  --out-dir "$GUEST_OUT" \
  --env-manifest "$ENV_MANIFEST_G" \
  --cargo-home "$CARGO_HOME_G" \
  --rustup-home "$RUSTUP_HOME_G" \
  --source-commit "$EXPECT_COMMIT" \
  ${PROBE_ARGS[@]+"${PROBE_ARGS[@]}"} \
  "${SCRIPT_ARGS[@]}" || PREFLIGHT_RC=$?
record "preflight_rc=$PREFLIGHT_RC"
guest_copy_from "$GUEST_OUT/BUILD-GUEST-PREFLIGHT.txt" "$HOST_LOG_DIR/" || true
if [ "$PREFLIGHT_RC" -ne 0 ]; then
  die "guest preflight failed (rc=$PREFLIGHT_RC); see $HOST_LOG_DIR/BUILD-GUEST-PREFLIGHT.txt"
fi

# ---- guest build -------------------------------------------------------------------
echo "[guest] build-release"
BUILD_RC=0
guest_exec bash "$GUEST_SCRIPTS/build-release.sh" \
  --bundle "$GUEST_BUNDLE" \
  --expect-bundle-sha256 "$EXPECT_BUNDLE" \
  --expect-commit "$EXPECT_COMMIT" \
  --expect-tree "$EXPECT_TREE" \
  --expect-cargo-lock-sha256 "$EXPECT_LOCK" \
  --expect-ls-tree-sha256 "$EXPECT_LSTREE" \
  --expect-crates "$EXPECT_CRATES" \
  --clone-dir "$CLONE_DIR" \
  --cargo-home "$CARGO_HOME_G" \
  --rustup-home "$RUSTUP_HOME_G" \
  --script-dir "$GUEST_SCRIPTS" \
  --out-dir "$GUEST_OUT" \
  --replaces "$REPLACES" \
  --mode "$MODE" \
  "${SCRIPT_ARGS[@]}" || BUILD_RC=$?
record "build_release_rc=$BUILD_RC"

# ---- copy logs back (artifacts are exported separately by export-artifacts.sh) ----
for f in build-release.log cargo-build-v.log cargo-tree-features.txt build-deb.log; do
  guest_copy_from "$GUEST_OUT/$f" "$HOST_LOG_DIR/" || record "log_missing=$f"
done
record "logs copied"

if [ "$BUILD_RC" -ne 0 ]; then
  die "guest build-release failed (rc=$BUILD_RC); logs are in $HOST_LOG_DIR"
fi
echo "[host] build finished; logs in $HOST_LOG_DIR"
record "done"
