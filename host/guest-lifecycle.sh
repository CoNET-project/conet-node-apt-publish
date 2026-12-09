#!/usr/bin/env bash
# Host side (macOS). Creates, starts, stops and deletes ONE task-scoped Lima guest, records free
# space before and after each step, and reports residual host listeners for that guest.
#
# The base instance is only read (its status is checked); it is never started, stopped or deleted
# by this script. Only instances whose name matches the task pattern can be stopped or deleted.
#
# Bash 3.2 compatible (the default bash on macOS).
#
# Usage:
#   guest-lifecycle.sh create    --base NAME --task NAME --method clone|cp-c --log FILE
#   guest-lifecycle.sh start     --task NAME --log FILE
#   guest-lifecycle.sh stop      --task NAME --log FILE
#   guest-lifecycle.sh delete    --task NAME --log FILE
#   guest-lifecycle.sh listeners --task NAME [--log FILE]
#
# Options: --limactl PATH (default $LIMACTL or limactl on PATH)
#          --lima-home DIR (default $LIMA_HOME or $HOME/.lima)
set -euo pipefail

PROG=$(basename "$0")

usage() {
  sed -n '2,16p' "$0" | sed 's/^#//'
}

die() {
  echo "$PROG: $*" >&2
  exit 1
}

CMD="${1:-}"
[ -n "$CMD" ] || { usage >&2; exit 2; }
shift
case "$CMD" in -h|--help) usage; exit 0 ;; esac

BASE=""
TASK=""
METHOD=""
LOG=""
LIMACTL="${LIMACTL:-limactl}"
LIMA_HOME_DIR="${LIMA_HOME:-$HOME/.lima}"

while [ $# -gt 0 ]; do
  case "$1" in
    --base) BASE="${2:-}"; shift 2 ;;
    --task) TASK="${2:-}"; shift 2 ;;
    --method) METHOD="${2:-}"; shift 2 ;;
    --log) LOG="${2:-}"; shift 2 ;;
    --limactl) LIMACTL="${2:-}"; shift 2 ;;
    --lima-home) LIMA_HOME_DIR="${2:-}"; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    *) usage >&2; die "unknown argument: $1" ;;
  esac
done

[ -n "$TASK" ] || die "--task is required"
case "$TASK" in
  [a-z0-9]*) ;;
  *) die "task name must start with a lowercase letter or digit" ;;
esac
case "$TASK" in
  *[!a-z0-9-]*) die "task name may only contain a-z, 0-9 and hyphen" ;;
esac
[ "${#TASK}" -ge 3 ] && [ "${#TASK}" -le 40 ] || die "task name must be 3 to 40 characters"
if [ -n "$BASE" ] && [ "$BASE" = "$TASK" ]; then
  die "the task instance must not be the base instance"
fi

log_line() {
  local line
  line="$(date -u +%Y-%m-%dT%H:%M:%SZ) $*"
  echo "$line"
  if [ -n "$LOG" ]; then
    printf '%s\n' "$line" >> "$LOG"
  fi
}

df_line() {
  local label="$1"
  local out
  out=$(/bin/df -h "$LIMA_HOME_DIR" | tail -n 1)
  log_line "df_${label}: $out"
}

# Prints the Lima status of one instance, or "absent".
instance_status() {
  local name="$1"
  "$LIMACTL" list --json 2>/dev/null | python3 -I -c '
import json, sys
want = sys.argv[1]
status = "absent"
for raw in sys.stdin:
    raw = raw.strip()
    if not raw:
        continue
    try:
        item = json.loads(raw)
    except ValueError:
        continue
    if item.get("name") == want:
        status = item.get("status", "unknown")
print(status)
' "$name"
}

case "$CMD" in
  create)
    [ -n "$BASE" ] || die "--base is required for create"
    case "$METHOD" in clone|cp-c) ;; *) die "--method must be clone or cp-c" ;; esac
    [ "$(instance_status "$BASE")" = "Stopped" ] || die "base instance must exist and be Stopped"
    [ "$(instance_status "$TASK")" = "absent" ] || die "task instance already exists"
    df_line before_create
    if [ "$METHOD" = "clone" ]; then
      "$LIMACTL" clone "$BASE" "$TASK"
    else
      [ ! -e "$LIMA_HOME_DIR/$TASK" ] || die "task directory already exists"
      /bin/cp -c -R "$LIMA_HOME_DIR/$BASE" "$LIMA_HOME_DIR/$TASK"
      # Runtime leftovers from the base must not be carried into the copy.
      /usr/bin/find "$LIMA_HOME_DIR/$TASK" -maxdepth 1 \( -name '*.pid' -o -name '*.sock' -o -name '*.tmp' \) -exec /bin/rm -f {} +
    fi
    df_line after_create
    log_line "created task=$TASK base=$BASE method=$METHOD status=$(instance_status "$TASK")"
    ;;

  start)
    [ "$(instance_status "$TASK")" = "Stopped" ] || die "task instance must be Stopped before start"
    df_line before_start
    "$LIMACTL" start --tty=false "$TASK"
    df_line after_start
    log_line "started task=$TASK status=$(instance_status "$TASK")"
    ;;

  stop)
    [ "$(instance_status "$TASK")" = "Running" ] || die "task instance is not Running"
    df_line before_stop
    "$LIMACTL" stop "$TASK"
    STATUS=$(instance_status "$TASK")
    [ "$STATUS" = "Stopped" ] || die "task instance did not stop normally (status=$STATUS)"
    df_line after_stop
    log_line "stopped task=$TASK normal_stop=1"
    ;;

  delete)
    [ "$(instance_status "$TASK")" = "Stopped" ] || die "task instance must be Stopped before delete"
    df_line before_delete
    "$LIMACTL" delete "$TASK"
    [ "$(instance_status "$TASK")" = "absent" ] || die "task instance still listed after delete"
    df_line after_delete
    log_line "deleted task=$TASK"
    ;;

  listeners)
    # Host processes that listen on TCP and whose command line refers to this task's directory.
    found=0
    PIDS=$(/usr/sbin/lsof -nP -iTCP -sTCP:LISTEN -t 2>/dev/null | sort -u || true)
    for pid in $PIDS; do
      cmd=$(ps -o command= -p "$pid" 2>/dev/null || true)
      case "$cmd" in
        *"$LIMA_HOME_DIR/$TASK"*|*"$TASK"*) found=$((found + 1)) ;;
      esac
    done
    log_line "listeners_residual_task=$TASK count=$found"
    [ "$found" -eq 0 ] || exit 1
    ;;

  *)
    usage >&2
    die "unknown command: $CMD"
    ;;
esac
