#!/usr/bin/env bash
# Guest side. Read-only environment check that runs before every build. It writes
# BUILD-GUEST-PREFLIGHT.txt and exits non-zero if any check fails. Every check runs, so the file
# lists all failures, and the last line is guest_preflight_rc=<0|1>.
#
# Fail-closed on network: the build phase must have no default route.
#
# Usage:
#   guest-preflight.sh --script-dir DIR --out-dir DIR --env-manifest FILE \
#     --cargo-home DIR --rustup-home DIR --source-commit SHA \
#     --probe-url URL [--probe-url URL]... [--expect-sha256 NAME=HEX]... [--expect-guest-arch ARCH]
# At least one --probe-url is required. The egress probe always runs.
set -uo pipefail

SCRIPT_DIR=""
OUT_DIR=""
ENV_MANIFEST=""
CARGO_HOME_DIR=""
RUSTUP_HOME_DIR=""
SOURCE_COMMIT=""
PROBE_URLS=()
EXPECT_ARCH="aarch64"
EXPECT_RUSTC_COMMIT="48a229cea"
EXPECT_CARGO_COMMIT="797e8a9bc"
CROSS_CC="x86_64-linux-gnu-gcc"
TARGET="x86_64-unknown-linux-gnu"
SCRIPT_PAIRS=()

usage() {
  sed -n '2,11p' "$0" | sed 's/^#//'
}

while [ $# -gt 0 ]; do
  case "$1" in
    --script-dir) SCRIPT_DIR="${2:-}"; shift 2 ;;
    --out-dir) OUT_DIR="${2:-}"; shift 2 ;;
    --env-manifest) ENV_MANIFEST="${2:-}"; shift 2 ;;
    --cargo-home) CARGO_HOME_DIR="${2:-}"; shift 2 ;;
    --rustup-home) RUSTUP_HOME_DIR="${2:-}"; shift 2 ;;
    --source-commit) SOURCE_COMMIT="${2:-}"; shift 2 ;;
    --expect-sha256) SCRIPT_PAIRS[${#SCRIPT_PAIRS[@]}]="${2:-}"; shift 2 ;;
    --probe-url) url="${2:-}"; case "$url" in https://*) ;; *) echo "guest-preflight.sh: invalid --probe-url" >&2; exit 2 ;; esac; case "$url" in *[!A-Za-z0-9._~:/%+=-]*) echo "guest-preflight.sh: invalid --probe-url charset" >&2; exit 2 ;; esac; PROBE_URLS[${#PROBE_URLS[@]}]="$url"; shift 2 ;;
    --expect-guest-arch) EXPECT_ARCH="${2:-}"; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    *) usage >&2; echo "unknown argument: $1" >&2; exit 2 ;;
  esac
done

[ -d "$SCRIPT_DIR" ] || { echo "--script-dir missing" >&2; exit 2; }
[ -n "$OUT_DIR" ] && mkdir -p "$OUT_DIR" || { echo "--out-dir missing" >&2; exit 2; }
[ -f "$ENV_MANIFEST" ] || { echo "--env-manifest missing" >&2; exit 2; }
[ -d "$CARGO_HOME_DIR" ] || { echo "--cargo-home missing" >&2; exit 2; }
[ -d "$RUSTUP_HOME_DIR" ] || { echo "--rustup-home missing" >&2; exit 2; }
[ "${#PROBE_URLS[@]}" -ge 1 ] || { echo "--probe-url required" >&2; exit 2; }

export CARGO_HOME="$CARGO_HOME_DIR"
export RUSTUP_HOME="$RUSTUP_HOME_DIR"
export PATH="$CARGO_HOME/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"

OUT_FILE="$OUT_DIR/BUILD-GUEST-PREFLIGHT.txt"
: > "$OUT_FILE"
FAILS=0

emit() {
  printf '%s\n' "$1" >> "$OUT_FILE"
}

fail() {
  emit "check_failed=$1"
  FAILS=$((FAILS + 1))
}

# Prints the value recorded for KEY in the environment manifest (empty if absent).
env_value() {
  local key="$1"
  grep -m 1 "^${key}=" "$ENV_MANIFEST" | cut -d= -f2- || true
}

emit "utc=$(date -u +%Y-%m-%dT%H:%M:%SZ)"
emit "source_commit=$SOURCE_COMMIT"

# ---- host isolation ---------------------------------------------------------------
ARCH=$(uname -m)
emit "architecture=$ARCH"
[ "$ARCH" = "$EXPECT_ARCH" ] || fail "architecture"

if [ -d /run/systemd/system ]; then
  emit "systemd=present"
else
  fail "systemd"
fi

if [ -z "${SSH_AUTH_SOCK:-}" ]; then
  emit "forwarded_agent=absent"
else
  fail "forwarded_agent"
fi

if grep -E ' (virtiofs|9p|fuse\.sshfs|vboxsf|hgfs|nfs|cifs|smbfs|fuse\.[a-z]+) ' /proc/mounts >/dev/null 2>&1; then
  fail "host_mounts"
else
  emit "host_mounts=absent"
fi

# Fail-closed: a missing `ip` tool or any default route is a failure.
if ! command -v ip >/dev/null 2>&1; then
  fail "ip_tool_missing"
else
  DEFAULT_ROUTES=$(ip route show default 2>/dev/null || true)
  if [ -z "$DEFAULT_ROUTES" ]; then
    emit "default_route=absent"
  else
    fail "default_route_present"
  fi
fi

command -v curl >/dev/null 2>&1 || fail "curl_missing"
for url in "${PROBE_URLS[@]}"; do
  if curl_err=$(curl --max-time 5 -sS -o /dev/null "$url" 2>&1); then
    fail "egress_probe_reached"
    emit "egress_probe_reached_url=$url"
  else
    rc=$?
    clean_err=$(printf '%s' "$curl_err" | tr '\r\n\t' '   ')
    emit "egress_probe_refused url=$url rc=$rc output=$clean_err"
  fi
done

# ---- toolchain -------------------------------------------------------------------------
RUSTC_VV=$(rustc -vV 2>&1) || RUSTC_VV=""
if [ -z "$RUSTC_VV" ]; then
  fail "rustc_missing"
else
  printf '%s\n' "$RUSTC_VV" > "$OUT_DIR/rustc-vV.txt"
  emit "rustc_line=$(printf '%s\n' "$RUSTC_VV" | head -n 1)"
  grep -q "commit-hash: ${EXPECT_RUSTC_COMMIT}" <<< "$RUSTC_VV" || fail "rustc_commit"
  emit "rustc_vV_sha256=$(printf '%s\n' "$RUSTC_VV" | sha256sum | cut -d' ' -f1)"
fi

CARGO_V=$(cargo -V 2>&1) || CARGO_V=""
if [ -z "$CARGO_V" ]; then
  fail "cargo_missing"
else
  emit "cargo_line=$CARGO_V"
  grep -q "${EXPECT_CARGO_COMMIT}" <<< "$CARGO_V" || fail "cargo_commit"
  emit "cargo_V_sha256=$(printf '%s\n' "$CARGO_V" | sha256sum | cut -d' ' -f1)"
fi

rustup show > "$OUT_DIR/rustup-show.txt" 2>&1 || fail "rustup_show"

CROSS_LINE=$("$CROSS_CC" --version 2>/dev/null | head -n 1) || CROSS_LINE=""
if [ -z "$CROSS_LINE" ]; then
  fail "cross_gcc_missing"
else
  emit "cross_gcc_line=$CROSS_LINE"
fi

DPKG_SHA=$(dpkg-query -W -f='${Package}\t${Version}\t${Architecture}\n' | LC_ALL=C sort | sha256sum | cut -d' ' -f1)
emit "dpkg_query_sha256=$DPKG_SHA"

SYSROOT=$(rustc --print sysroot 2>/dev/null || true)
if [ -n "$SYSROOT" ] && [ -d "$SYSROOT/lib/rustlib/$TARGET/lib" ]; then
  emit "target_stdlib=present"
else
  fail "target_stdlib"
fi

if [ -f "$CARGO_HOME/config.toml" ]; then
  CFG_SHA=$(sha256sum "$CARGO_HOME/config.toml" | cut -d' ' -f1)
  emit "cargo_config_sha256=$CFG_SHA"
else
  fail "cargo_config_missing"
fi

# ---- comparison with the environment manifest written at provisioning -----------------------
for key in rustc_vV_sha256 cargo_V_sha256 cross_gcc_line dpkg_query_sha256 cargo_config_sha256; do
  want=$(env_value "$key")
  got=""
  case "$key" in
    rustc_vV_sha256) got=$(grep -m 1 '^rustc_vV_sha256=' "$OUT_DIR/BUILD-GUEST-PREFLIGHT.txt" | cut -d= -f2- || true) ;;
    cargo_V_sha256) got=$(grep -m 1 '^cargo_V_sha256=' "$OUT_DIR/BUILD-GUEST-PREFLIGHT.txt" | cut -d= -f2- || true) ;;
    cross_gcc_line) got="$CROSS_LINE" ;;
    dpkg_query_sha256) got="$DPKG_SHA" ;;
    cargo_config_sha256) got="${CFG_SHA:-}" ;;
  esac
  if [ -z "$want" ]; then
    fail "env_manifest_missing_$key"
  elif [ "$got" = "$want" ]; then
    emit "env_match_$key=1"
  else
    fail "env_mismatch_$key"
  fi
done

# ---- pinned script digests ------------------------------------------------------------
if [ "${#SCRIPT_PAIRS[@]}" -gt 0 ]; then
  for pair in "${SCRIPT_PAIRS[@]}"; do
    name=${pair%%=*}
    want=${pair#*=}
    if [ ! -f "$SCRIPT_DIR/$name" ]; then
      fail "script_missing_$name"
      continue
    fi
    got=$(sha256sum "$SCRIPT_DIR/$name" | cut -d' ' -f1)
    emit "script_sha256_${name}=$got"
    [ "$got" = "$want" ] || fail "script_sha256_$name"
  done
fi

# ---- disk -----------------------------------------------------------------------------------
emit "df=$(df -h / | tail -n 1)"
emit "df_cargo_home=$(df -h "$CARGO_HOME" | tail -n 1)"

emit "check_failures=$FAILS"
RC=0
[ "$FAILS" -eq 0 ] || RC=1
emit "guest_preflight_rc=$RC"
exit "$RC"
