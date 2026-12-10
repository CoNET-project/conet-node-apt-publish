#!/bin/sh
# Thin wrapper around tools/gen-sha256sums.py (Python 3 stdlib, -I).
# See that file for coverage rules. APT-CHK1: dry-run / --check only; do not
# --write the in-repo SHA256SUMS from this seat.
set -eu
HERE=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
REPO=${REPO:-$(CDPATH= cd -- "$HERE/.." && pwd)}
exec /usr/bin/python3 -I "$HERE/gen-sha256sums.py" --repo "$REPO" "$@"
