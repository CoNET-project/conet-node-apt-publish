#!/bin/sh
# Thin wrapper around tools/gen-sha256sums.py (Python 3 stdlib, -I).
# See that file for coverage rules. Prefer:
#   python3 -I tools/gen-sha256sums.py --repo <repo> …
#   bash tools/gen-sha256sums.sh …
# Do not rely on the executable bit.
set -eu
HERE=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
REPO=${REPO:-$(CDPATH= cd -- "$HERE/.." && pwd)}
exec python3 -I "$HERE/gen-sha256sums.py" --repo "$REPO" "$@"
