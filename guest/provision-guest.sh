#!/usr/bin/env bash
# Guest side. PROVISIONING PHASE ONLY: this is the only script that uses the network.
# It installs the cross toolchain and the pinned Rust toolchain, writes the cross-linker
# configuration, fetches the locked crates, verifies every crate checksum, and writes
# ENV-MANIFEST.txt. After this completes, the guest is taken off the network before any build.
#
# Usage:
#   provision-guest.sh --source-dir DIR --cargo-home DIR --rustup-home DIR --out-dir DIR \
#     --rustup-init-url URL --rustup-init-sha256 HEX --expect-crates N \
#     [--dist-server URL]
#
# --source-dir is a clone of the sealed source (it supplies Cargo.lock and rust-toolchain.toml).
set -euo pipefail

usage() {
  sed -n '2,13p' "$0" | sed 's/^#//'
}

SOURCE_DIR=""
CARGO_HOME_DIR=""
RUSTUP_HOME_DIR=""
OUT_DIR=""
RUSTUP_INIT_URL=""
RUSTUP_INIT_SHA=""
EXPECT_CRATES=""
DIST_SERVER=""
EXPECT_TOOLCHAIN="1.98.1"
EXPECT_RUSTC_COMMIT="48a229cea"
EXPECT_CARGO_COMMIT="797e8a9bc"
TARGET="x86_64-unknown-linux-gnu"
CROSS_CC="x86_64-linux-gnu-gcc"
CROSS_AR="x86_64-linux-gnu-ar"
APT_PACKAGES="build-essential cmake pkg-config git python3 dpkg-dev xz-utils binutils gcc-x86-64-linux-gnu g++-x86-64-linux-gnu binutils-x86-64-linux-gnu libc6-dev-amd64-cross ca-certificates curl"

while [ $# -gt 0 ]; do
  case "$1" in
    --source-dir) SOURCE_DIR="${2:-}"; shift 2 ;;
    --cargo-home) CARGO_HOME_DIR="${2:-}"; shift 2 ;;
    --rustup-home) RUSTUP_HOME_DIR="${2:-}"; shift 2 ;;
    --out-dir) OUT_DIR="${2:-}"; shift 2 ;;
    --rustup-init-url) RUSTUP_INIT_URL="${2:-}"; shift 2 ;;
    --rustup-init-sha256) RUSTUP_INIT_SHA="${2:-}"; shift 2 ;;
    --expect-crates) EXPECT_CRATES="${2:-}"; shift 2 ;;
    --dist-server) DIST_SERVER="${2:-}"; shift 2 ;;
    --expect-toolchain) EXPECT_TOOLCHAIN="${2:-}"; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    *) usage >&2; echo "unknown argument: $1" >&2; exit 2 ;;
  esac
done

fail_args() {
  echo "provision-guest.sh: $*" >&2
  exit 2
}

[ -f "$SOURCE_DIR/Cargo.lock" ] || fail_args "--source-dir must hold Cargo.lock"
[ -f "$SOURCE_DIR/rust-toolchain.toml" ] || fail_args "--source-dir must hold rust-toolchain.toml"
[ -n "$RUSTUP_INIT_URL" ] && [ -n "$RUSTUP_INIT_SHA" ] || fail_args "--rustup-init-url and --rustup-init-sha256 are required"
[ -n "$EXPECT_CRATES" ] || fail_args "--expect-crates is required"
for p in "$SOURCE_DIR" "$CARGO_HOME_DIR" "$RUSTUP_HOME_DIR" "$OUT_DIR"; do
  case "$p" in /*) ;; *) fail_args "paths must be absolute: $p" ;; esac
done
case "$RUSTUP_INIT_URL" in https://*) ;; *) fail_args "rustup-init URL must be https" ;; esac

mkdir -p "$OUT_DIR" "$CARGO_HOME_DIR" "$RUSTUP_HOME_DIR"
LOG_FILE="$OUT_DIR/provision-guest.log"
: > "$LOG_FILE"

step() {
  printf '%s %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$*" | tee -a "$LOG_FILE"
}
die() {
  step "FAIL $*"
  exit 1
}

export CARGO_HOME="$CARGO_HOME_DIR"
export RUSTUP_HOME="$RUSTUP_HOME_DIR"
export PATH="$CARGO_HOME/bin:$PATH"
if [ -n "$DIST_SERVER" ]; then
  export RUSTUP_DIST_SERVER="$DIST_SERVER"
fi

# ---- 1. pinned toolchain channel ---------------------------------------------------------
CHANNEL=$(python3 -I - "$SOURCE_DIR/rust-toolchain.toml" <<'PY'
import sys
import tomllib
with open(sys.argv[1], "rb") as fh:
    data = tomllib.load(fh)
print(data.get("toolchain", {}).get("channel", ""))
PY
) || die "cannot read rust-toolchain.toml"
[ "$CHANNEL" = "$EXPECT_TOOLCHAIN" ] || die "rust-toolchain.toml channel is $CHANNEL, expected $EXPECT_TOOLCHAIN"
step "toolchain_channel=$CHANNEL"

# ---- 2. system packages (cross toolchain) -------------------------------------------------
step "apt: installing packages"
sudo env DEBIAN_FRONTEND=noninteractive apt-get update >> "$LOG_FILE" 2>&1 || die "apt-get update failed"
# shellcheck disable=SC2086
sudo env DEBIAN_FRONTEND=noninteractive apt-get install -y $APT_PACKAGES >> "$LOG_FILE" 2>&1 || die "apt-get install failed"
dpkg-query -W -f='${Package} ${Version}\n' $APT_PACKAGES >> "$OUT_DIR/apt-package-versions.txt" 2>/dev/null || true
step "apt: done"

# ---- 2b. stop and mask time sync -----------------------------------------------------------
# chrony and systemd-timesyncd would send NTP (UDP 123) to external servers after the guest is taken
# off the network. Both are stopped, disabled and masked here; each mask is read back before continuing.
for svc in chrony systemd-timesyncd; do
  sudo systemctl disable --now "$svc" >> "$LOG_FILE" 2>&1 || step "$svc disable --now returned non-zero; mask follows"
  sudo systemctl mask "$svc" >> "$LOG_FILE" 2>&1 || die "cannot mask $svc"
  SVC_STATE=$(systemctl is-enabled "$svc" 2>/dev/null || true)
  [ "$SVC_STATE" = "masked" ] || die "$svc is not masked (state=$SVC_STATE)"
  step "$svc masked (state=$SVC_STATE)"
done

# ---- 3. rustup and the pinned toolchain ----------------------------------------------------
INIT="$OUT_DIR/rustup-init"
curl --proto '=https' --tlsv1.2 -fsSL -o "$INIT" "$RUSTUP_INIT_URL" || die "download of rustup-init failed"
INIT_GOT=$(sha256sum "$INIT" | cut -d' ' -f1)
[ "$INIT_GOT" = "$RUSTUP_INIT_SHA" ] || die "rustup-init sha256 $INIT_GOT, expected $RUSTUP_INIT_SHA"
chmod 0755 "$INIT"
step "rustup-init sha256 verified"

"$INIT" -y --profile minimal --default-toolchain "$CHANNEL" --no-modify-path >> "$LOG_FILE" 2>&1 || die "rustup-init failed"
rustup target add x86_64-unknown-linux-gnu wasm32-unknown-unknown --toolchain "$CHANNEL" >> "$LOG_FILE" 2>&1 || die "target install failed"
rustup component add rustfmt clippy --toolchain "$CHANNEL" >> "$LOG_FILE" 2>&1 || die "component install failed"

RUSTC_VV=$(rustc -vV) || die "rustc -vV failed"
grep -q "commit-hash: ${EXPECT_RUSTC_COMMIT}" <<< "$RUSTC_VV" || die "rustc commit is not $EXPECT_RUSTC_COMMIT"
CARGO_V=$(cargo -V) || die "cargo -V failed"
grep -q "${EXPECT_CARGO_COMMIT}" <<< "$CARGO_V" || die "cargo commit is not $EXPECT_CARGO_COMMIT"
step "rustc_ok=$(head -n 1 <<< "$RUSTC_VV") cargo_ok=$CARGO_V"

# ---- 4. cross linker configuration ---------------------------------------------------------
cat > "$CARGO_HOME/config.toml" <<CFG
[target.$TARGET]
linker = "$CROSS_CC"
ar = "$CROSS_AR"
CFG
step "cargo config written"

# ---- 5. fetch locked crates, then verify each checksum ---------------------------------------
(
  cd "$SOURCE_DIR"
  cargo fetch --locked --target "$TARGET"
) >> "$LOG_FILE" 2>&1 || die "cargo fetch --locked failed"
step "cargo fetch --locked: done"

if ! python3 -I - "$SOURCE_DIR/Cargo.lock" "$CARGO_HOME/registry/cache" "$EXPECT_CRATES" >> "$LOG_FILE" 2>&1 <<'PY'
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
  die "crate verification failed; see provision-guest.log"
fi
step "crate checksums verified"

# ---- 6. environment manifest (compared by guest-preflight.sh before every build) -----------
CROSS_LINE=$("$CROSS_CC" --version 2>/dev/null | head -n 1) || die "cross compiler $CROSS_CC not found"
CARGO_V_SHA=$(printf '%s\n' "$CARGO_V" | sha256sum | cut -d' ' -f1)
RUSTC_SHA=$(printf '%s\n' "$RUSTC_VV" | sha256sum | cut -d' ' -f1)
DPKG_SHA=$(dpkg-query -W -f='${Package}\t${Version}\t${Architecture}\n' | LC_ALL=C sort | sha256sum | cut -d' ' -f1)
CFG_SHA=$(sha256sum "$CARGO_HOME/config.toml" | cut -d' ' -f1)
SOURCE_HEAD=$(git -C "$SOURCE_DIR" rev-parse HEAD 2>/dev/null || echo "unknown")
{
  echo "utc=$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  echo "source_head=$SOURCE_HEAD"
  echo "toolchain_channel=$CHANNEL"
  echo "rustc_line=$(head -n 1 <<< "$RUSTC_VV")"
  echo "rustc_vV_sha256=$RUSTC_SHA"
  echo "cargo_line=$CARGO_V"
  echo "cargo_V_sha256=$CARGO_V_SHA"
  echo "cross_gcc_line=$CROSS_LINE"
  echo "dpkg_query_sha256=$DPKG_SHA"
  echo "cargo_config_sha256=$CFG_SHA"
  echo "crates_locked=$EXPECT_CRATES"
  echo "timesyncd_masked=1"
  echo "chrony_masked=1"
  echo "cross_ar=$CROSS_AR"
} > "$OUT_DIR/ENV-MANIFEST.txt"
step "environment manifest written"
step "RESULT PASS (guest must now be taken off the network before any build)"
