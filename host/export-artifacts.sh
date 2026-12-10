#!/usr/bin/env bash
# Host side (macOS). Exports the package and its build records from the isolated guest, recomputes
# every digest on the host, unpacks the .deb into a scratch directory and compares both ELF files
# with the guest's record, and checks that the release branch head on the public remote has not
# moved since the build. Any mismatch stops the run and nothing is marked as verified.
#
# Bash 3.2 compatible (the default bash on macOS).
set -euo pipefail

PROG=$(basename "$0")

usage() {
  cat <<'USAGE'
Usage: export-artifacts.sh [options]

  --instance NAME               Lima guest that holds the build output (required)
  --guest-out DIR               absolute guest directory written by build-release.sh (required)
  --host-out DIR                host directory for the exported files (required)
  --remote-url URL              public repository URL of the release source (required)
  --remote-ref REF              release branch ref, e.g. refs/heads/release/apt-<sha8> (required)
  --expect-remote-sha SHA       commit the remote ref must still point to (required)
  --dpkg-deb PATH               dpkg-deb binary on the host (default: dpkg-deb on PATH)
  --limactl PATH                limactl binary (default: $LIMACTL, else limactl on PATH)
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
GUEST_OUT=""
HOST_OUT=""
REMOTE_URL=""
REMOTE_REF=""
EXPECT_REMOTE=""
DPKG_DEB="${DPKG_DEB:-dpkg-deb}"
LIMACTL="${LIMACTL:-limactl}"

while [ $# -gt 0 ]; do
  case "$1" in
    --instance) INSTANCE="${2:-}"; shift 2 ;;
    --guest-out) GUEST_OUT="${2:-}"; shift 2 ;;
    --host-out) HOST_OUT="${2:-}"; shift 2 ;;
    --remote-url) REMOTE_URL="${2:-}"; shift 2 ;;
    --remote-ref) REMOTE_REF="${2:-}"; shift 2 ;;
    --expect-remote-sha) EXPECT_REMOTE="${2:-}"; shift 2 ;;
    --dpkg-deb) DPKG_DEB="${2:-}"; shift 2 ;;
    --limactl) LIMACTL="${2:-}"; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    *) usage >&2; die "unknown argument: $1" ;;
  esac
done

[ -n "$INSTANCE" ] || die "--instance is required"
case "$GUEST_OUT" in /*) ;; *) die "--guest-out must be an absolute guest path" ;; esac
case "$GUEST_OUT" in *[!A-Za-z0-9._/+-]*) die "--guest-out has characters outside the allowed set" ;; esac
[ -n "$HOST_OUT" ] || die "--host-out is required"
[ -n "$REMOTE_URL" ] && [ -n "$REMOTE_REF" ] && [ -n "$EXPECT_REMOTE" ] || die "remote arguments are required"

mkdir -p "$HOST_OUT"
RECORD="$HOST_OUT/EXPORT-RECORD.txt"
: > "$RECORD"
note() {
  printf '%s\n' "$*" | tee -a "$RECORD"
}

SCRATCH=$(mktemp -d)
trap 'rm -rf "$SCRATCH"' EXIT

# ---- export from the guest ------------------------------------------------------
for f in BUILD-RECORD.txt BUILD-RECORD-EXT.json build-release.log cargo-build-v.log cargo-tree-features.txt build-deb.log; do
  "$LIMACTL" copy "$INSTANCE:$GUEST_OUT/$f" "$HOST_OUT/$f" || die "cannot export $f from the guest"
done

RECORD_TXT="$HOST_OUT/BUILD-RECORD.txt"
VERSION=$(grep '^version ' "$RECORD_TXT" | cut -d' ' -f2)
[ -n "$VERSION" ] || die "BUILD-RECORD.txt has no version line"
DEB_NAME="conet-node_${VERSION}_amd64.deb"
"$LIMACTL" copy "$INSTANCE:$GUEST_OUT/$DEB_NAME" "$HOST_OUT/$DEB_NAME" || die "cannot export the .deb"
note "exported version=$VERSION deb=$DEB_NAME"

# ---- host recomputes digests -----------------------------------------------------
DEB_PATH="$HOST_OUT/$DEB_NAME"
DEB_SHA=$(sha256_of "$DEB_PATH")
DEB_BYTES=$(wc -c < "$DEB_PATH" | tr -d ' ')
REC_DEB_LINE=$(grep "^deb $DEB_NAME sha256 " "$RECORD_TXT" || true)
[ -n "$REC_DEB_LINE" ] || die "BUILD-RECORD.txt has no deb line for $DEB_NAME"
REC_DEB_SHA=$(printf '%s\n' "$REC_DEB_LINE" | cut -d' ' -f4)
REC_DEB_BYTES=$(printf '%s\n' "$REC_DEB_LINE" | cut -d' ' -f6)
[ "$DEB_SHA" = "$REC_DEB_SHA" ] || die "deb sha256 $DEB_SHA differs from the guest record $REC_DEB_SHA"
[ "$DEB_BYTES" = "$REC_DEB_BYTES" ] || die "deb size $DEB_BYTES differs from the guest record $REC_DEB_BYTES"
note "deb_sha256_host=$DEB_SHA matches_guest_record=1 bytes=$DEB_BYTES"

# ---- unpack and compare the two ELF files --------------------------------------------
"$DPKG_DEB" -x "$DEB_PATH" "$SCRATCH/unpacked" || die "dpkg-deb -x failed"
matches=0
for bin in conet-node conet-signer; do
  extracted="$SCRATCH/unpacked/usr/lib/conet-node/$bin"
  [ -f "$extracted" ] || die "$bin missing from the package"
  got=$(sha256_of "$extracted")
  rec_line=$(grep "^elf $bin sha256 " "$RECORD_TXT" || true)
  [ -n "$rec_line" ] || die "BUILD-RECORD.txt has no elf line for $bin"
  want=$(printf '%s\n' "$rec_line" | cut -d' ' -f4)
  [ "$got" = "$want" ] || die "$bin extracted sha256 $got differs from the guest record $want"
  matches=$((matches + 1))
  note "elf_${bin}_sha256=$got matches_guest_record=1"
done
note "package_extracted_elf_matches=$matches/2"
[ "$matches" -eq 2 ] || die "not all ELF files matched"

# ---- remote branch head must not have moved -------------------------------------------
REMOTE_LINES=$(git ls-remote "$REMOTE_URL" "$REMOTE_REF") || die "git ls-remote failed"
REMOTE_COUNT=$(printf '%s\n' "$REMOTE_LINES" | grep -c . || true)
[ "$REMOTE_COUNT" -eq 1 ] || die "remote ref $REMOTE_REF returned $REMOTE_COUNT lines; expected 1"
REMOTE_NOW=$(printf '%s\n' "$REMOTE_LINES" | cut -f1)
[ "$REMOTE_NOW" = "$EXPECT_REMOTE" ] || die "remote head $REMOTE_NOW differs from the expected $EXPECT_REMOTE"
note "remote_ref=$REMOTE_REF head=$REMOTE_NOW unchanged=1"

# ---- guest record cross-check --------------------------------------------------------
EXT_MODE=$(grep -o '"mode": *"[^"]*"' "$HOST_OUT/BUILD-RECORD-EXT.json" | head -n 1 | sed 's/.*"\([^"]*\)"$/\1/')
[ "$EXT_MODE" = "FORMAL" ] || die "BUILD-RECORD-EXT.json mode is '$EXT_MODE'; only FORMAL is allowed"
note "build_mode=$EXT_MODE"
note "export_result=PASS"
echo "exported to $HOST_OUT"
