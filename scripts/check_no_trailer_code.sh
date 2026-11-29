#!/usr/bin/env bash
# Fails if trailer mode's stand-in devices reached a built app.
#
# Trailer mode (lib/main_trailer.dart, fakes in lib/trailer/) fakes an iPhone
# and renames emulators for product videos. Users must never get it. Every
# fake logs the marker string from lib/trailer/trailer_marker.dart, so finding
# that string in a release build means a fake was compiled in.
#
# Usage: scripts/check_no_trailer_code.sh <built app or bundle directory>...
set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/.."
marker="$(sed -n "s/^const trailerMarker = '\([^']*\)';$/\1/p" lib/trailer/trailer_marker.dart)"
if [[ -z "$marker" ]]; then
  echo "error: could not read trailerMarker from lib/trailer/trailer_marker.dart" >&2
  exit 2
fi
if [[ $# -eq 0 ]]; then
  echo "usage: $0 <built app or bundle directory>..." >&2
  exit 2
fi

found=0
for target in "$@"; do
  if [[ ! -e "$target" ]]; then
    echo "error: $target does not exist" >&2
    exit 2
  fi
  # grep exits 0 on a match, 1 on none, 2 on a read error. A read error may
  # hide a match, so it fails the check rather than passing it.
  set +e
  hits="$(grep -rlaF -- "$marker" "$target")"
  status=$?
  set -e
  if [[ $status -eq 0 ]]; then
    echo "::error::Trailer-mode code found in $target:" >&2
    echo "$hits" >&2
    found=1
  elif [[ $status -ne 1 ]]; then
    echo "error: could not read all of $target (grep exit $status)" >&2
    exit 2
  fi
done

if [[ $found -ne 0 ]]; then
  echo "A file outside lib/trailer/ imports trailer code; see test/trailer_isolation_test.dart." >&2
  exit 1
fi
echo "No trailer-mode code in: $*"
