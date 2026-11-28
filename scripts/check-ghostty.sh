#!/bin/sh
# Checks that the vendored Ghostty libraries were built from the Ghostty commit pinned in
# scripts/ghostty.version (#35): GhosttyKit.xcframework (the app's libghostty) and
# GhosttyVt.xcframework (libghostty-vt, which dealer-daemon links, #112). Reads the version string
# Ghostty's build embeds in each library (`1.4.0-dealer.1+83fb95624b04` for GhosttyKit,
# `0.1.0-dealer.1+83fb95624b04` for vt: version, Dealer's runtime-patch marker, commit), so no
# separate stamp file can go stale. The marker (scripts/ghostty-build/runtime.version, #89) must be
# there too: a stock library at the pinned commit lacks Dealer's runtime patch. When GhosttyKit
# matches, it also checks the ghostty-resources directory next to it (#41) by its ghostty-commit
# stamp, which build-ghosttykit.sh writes in the same run.
#
# Usage: scripts/check-ghostty.sh [path/to/X.xcframework ...]
#   (default: vendor/GhosttyKit.xcframework and vendor/GhosttyVt.xcframework)
# Exit status: 0 match, 1 mismatch or missing (any framework), 2 a library records no commit
# (warning only). GHOSTTY_ANY_VERSION=1 turns a mismatch into a warning (exit 0).
set -eu
REPO=$(cd "$(dirname "$0")/.." && pwd)
PIN=$(grep -v '^#' "$REPO/scripts/ghostty.version" | tr -d '[:space:]')
MARKER=$(grep -v '^#' "$REPO/scripts/ghostty-build/runtime.version" | tr -d '[:space:]')
HOWTO="scripts/build-ghosttykit.sh (needs zig 0.17 and the Command Line Tools, not Xcode; see scripts/ghostty-build/README.md)"

# fail MSG: an error, or only a warning (status 0) under GHOSTTY_ANY_VERSION=1.
fail() {
  if [ "${GHOSTTY_ANY_VERSION:-}" = 1 ]; then echo "WARNING: $1" >&2; return 0; fi
  echo "error: $1
Set GHOSTTY_ANY_VERSION=1 to proceed anyway." >&2
  return 1
}

# check FRAMEWORK: prints the verdict for one xcframework; returns 0, 1 or 2 as above.
check() {
  FW=$1
  NAME=$(basename "$FW" .xcframework)
  LIB=$(ls "$FW"/*/libghostty*.a 2>/dev/null | head -1 || true)
  if [ -z "$LIB" ]; then
    echo "error: no $NAME library under $FW. Build it with $HOWTO." >&2
    return 1
  fi
  VERSION=$(LC_ALL=C grep -a -o -m1 -E '[0-9]+\.[0-9]+\.[0-9]+(-[A-Za-z0-9.-]*)?\+[0-9a-f]{7,40}' "$LIB" | head -1 || true)
  COMMIT=${VERSION##*+}
  if [ -z "$VERSION" ]; then
    echo "warning: $FW records no Ghostty commit (built without git or without build-ghosttykit.sh?); can't check it against the pin $PIN." >&2
    return 2
  fi
  case $PIN in
    "$COMMIT"*) ;;
    *)
      fail "$NAME at $FW was built from Ghostty $COMMIT ($VERSION), but scripts/ghostty.version pins $PIN.
Rebuild it from the pinned commit: $HOWTO.
It tells you how to check out the pin."
      return ;;
  esac
  case $VERSION in
    *-"$MARKER"+*) echo "$NAME OK: $VERSION matches the pin, with Dealer's runtime patch" ;;
    *)
      fail "$NAME at $FW is Ghostty $VERSION: the pinned commit, but not built with Dealer's runtime
patch $MARKER (#89). Rebuild it with scripts/build-ghosttykit.sh, which applies the patch and
stamps both libraries (see scripts/ghostty-build/README.md)."
      return ;;
  esac
  [ "$NAME" = GhosttyKit ] || return 0
  # Ghostty's resources next to it (#41), stamped by build-ghosttykit.sh with their commit.
  RES=$(dirname "$FW")/ghostty-resources
  if [ ! -d "$RES" ]; then
    echo "note: no $RES; bundles will borrow Ghostty's resources from an installed Ghostty.app" >&2
    return 0
  fi
  STAMP=$(cat "$RES/ghostty-commit" 2>/dev/null || true)
  [ "$STAMP" = "$PIN" ] && { echo "ghostty-resources OK: built from the pin"; return 0; }
  fail "$RES was built from Ghostty ${STAMP:-<no stamp>}, but scripts/ghostty.version pins $PIN.
Rebuild with $HOWTO."
}

[ $# -gt 0 ] || set -- "$REPO/vendor/GhosttyKit.xcframework" "$REPO/vendor/GhosttyVt.xcframework"
WORST=0
for fw in "$@"; do
  st=0
  check "$fw" || st=$?
  # 1 (mismatch) outranks 2 (no commit, a warning).
  if [ $st = 1 ] || { [ $st = 2 ] && [ $WORST = 0 ]; }; then WORST=$st; fi
done
exit $WORST
