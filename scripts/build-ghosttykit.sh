#!/bin/sh
# Builds GhosttyKit.xcframework (the app's libghostty) and GhosttyVt.xcframework (libghostty-vt,
# for dealer-daemon, #112) from one patched Ghostty tree, and copies both into vendor/.
#
# Usage: scripts/build-ghosttykit.sh [options] [path/to/ghostty]
#   --ghostty PATH   Ghostty checkout (same as the positional argument or $GHOSTTY_SRC)
#   --out DIR        where to put both xcframeworks and ghostty-resources (default: <repo>/vendor)
#   --any-version    build even if the checkout isn't at the commit in scripts/ghostty.version
#   --dry-run        resolve everything and print what would run; don't build or copy
#   --no-patch       skip the #42 build patch (Ghostty's stock build), which needs full Xcode + its
#                    Metal Toolchain. The runtime patch (#89) is applied either way.
#   --compile-metallib  regenerate scripts/ghostty-build/<pin>.metallib first (needs Xcode's metal)
#
# By default this needs only zig and the Command Line Tools: Ghostty is built from a temporary
# clone with Dealer's patch and a precompiled shader library (scripts/ghostty-build/README.md).
# Dealer's runtime patch (OSC 7501 program status, #89) is always applied in that clone, never in
# your checkout, and both libraries are stamped `X.Y.Z-<marker>+<hash12>` (marker in
# scripts/ghostty-build/runtime.version), which check-ghostty.sh, the self-test and the app require.
#
# The checkout is found in this order: --ghostty / positional / $GHOSTTY_SRC, then a `ghostty`
# directory next to this repo (next to the main checkout too, when run from a git worktree),
# then an interactive prompt if stdin is a terminal.
#
# Environment: GHOSTTY_SRC (checkout), ZIG (zig binary to use), DEVELOPER_DIR (for the vt build;
# default: the Command Line Tools when they're installed).
set -eu

REPO=$(cd "$(dirname "$0")/.." && pwd)
PIN=$(grep -v '^#' "$REPO/scripts/ghostty.version" | tr -d '[:space:]')
CLONE="git clone https://github.com/ghostty-org/ghostty.git \"$(dirname "$REPO")/ghostty\""

GHOSTTY=${GHOSTTY_SRC:-}
OUT="$REPO/vendor"
ANY=0
DRY=0
NOPATCH=0
COMPILE_METALLIB=0
while [ $# -gt 0 ]; do
  case $1 in
    --ghostty) GHOSTTY=$2; shift 2 ;;
    --out) OUT=$2; shift 2 ;;
    --any-version) ANY=1; shift ;;
    --dry-run|-n) DRY=1; shift ;;
    --no-patch) NOPATCH=1; shift ;;
    --compile-metallib) COMPILE_METALLIB=1; shift ;;
    -h|--help) sed -n '2,25p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    -*) echo "unknown option: $1" >&2; exit 2 ;;
    *) GHOSTTY=$1; shift ;;
  esac
done

die() { echo "error: $*" >&2; exit 1; }

# Program status (OSC 7501, #89): Dealer shows the build's phase on the pane's tab, and marks it
# done or failed at the end. A no-op outside a terminal; DEALER_PROGRAM_STATUS=0 turns it off.
. "$REPO/scripts/lib/program-status.sh"
program_status_init dealer-build ghosttykit
TREE=
STAGE=
VT_STAGE=
cleanup() {
  st=$?
  rm -rf ${STAGE:+"$STAGE"} ${VT_STAGE:+"$VT_STAGE"} ${TREE:+"$TREE"}
  program_status_exit $st
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
program_status working "GhosttyKit: checking the checkout"
is_ghostty() { [ -f "$1/build.zig" ] && [ -f "$1/include/ghostty.h" ]; }

# 1. Explicit path, 2. sibling of this repo (and of the main checkout, for worktrees), 3. prompt.
if [ -z "$GHOSTTY" ]; then
  MAIN=$(cd "$(git -C "$REPO" rev-parse --path-format=absolute --git-common-dir 2>/dev/null)/.." 2>/dev/null && pwd || echo "$REPO")
  for c in "$(dirname "$REPO")/ghostty" "$(dirname "$MAIN")/ghostty"; do
    if is_ghostty "$c"; then GHOSTTY=$c; break; fi
  done
fi
if [ -z "$GHOSTTY" ] && [ -t 0 ]; then
  printf 'Path to your Ghostty checkout (blank to abort): '
  read -r GHOSTTY
  case $GHOSTTY in "~"/*) GHOSTTY="$HOME/${GHOSTTY#\~/}" ;; esac
fi
[ -n "$GHOSTTY" ] || die "no Ghostty checkout found. Clone one next to this repo:
  $CLONE
or pass its path: scripts/build-ghosttykit.sh --ghostty PATH (or set GHOSTTY_SRC)."
GHOSTTY=$(cd "$GHOSTTY" 2>/dev/null && pwd) || die "not a directory: $GHOSTTY"
is_ghostty "$GHOSTTY" || die "$GHOSTTY doesn't look like a Ghostty checkout (no build.zig / include/ghostty.h)"

# Version pin. ghostty.h is an unstable internal API; other commits usually don't compile with
# our Swift code, and newer ones need a newer zig.
HEAD=$(git -C "$GHOSTTY" rev-parse HEAD 2>/dev/null || echo unknown)
if [ "$HEAD" != "$PIN" ]; then
  MSG="$GHOSTTY is at $HEAD, but scripts/ghostty.version pins $PIN."
  if git -C "$GHOSTTY" cat-file -e "$PIN^{commit}" 2>/dev/null; then
    FIX="git -C \"$GHOSTTY\" checkout --detach $PIN"
  else
    FIX="git -C \"$GHOSTTY\" fetch origin && git -C \"$GHOSTTY\" checkout --detach $PIN"
  fi
  if [ $ANY = 1 ]; then
    echo "warning: $MSG Building anyway (--any-version); expect C API drift in the Swift code." >&2
  else
    die "$MSG
Check out the pinned commit (and switch back afterwards if you like):
  $FIX
or rerun with --any-version to build this commit anyway."
  fi
fi

# zig: Ghostty's build.zig.zon says which version it needs (0.17.x for the pinned commit).
NEED=$(sed -n 's/.*minimum_zig_version *= *"\([0-9]*\.[0-9]*\).*/\1/p' "$GHOSTTY/build.zig.zon")
if [ -z "${ZIG:-}" ]; then
  for z in "/opt/homebrew/opt/zig@$NEED/bin/zig" "/usr/local/opt/zig@$NEED/bin/zig" "$(command -v zig || true)"; do
    if [ -x "$z" ]; then ZIG=$z; break; fi
  done
fi
[ -n "${ZIG:-}" ] || die "zig $NEED not found. Install it with: brew install zig@$NEED (or set ZIG)"
HAVE=$("$ZIG" version)
case $HAVE in
  "$NEED".*) ;;
  *) die "$ZIG is zig $HAVE, but this Ghostty commit needs zig $NEED.x. Install it with: brew install zig@$NEED (or set ZIG)" ;;
esac

# Fail early, before a slow build, when a tool this build needs is missing.
need_xcode_tool() {
  xcrun -sdk macosx -f "$1" >/dev/null 2>&1 || die "\`$1\` not found: $2 needs full Xcode with its Metal Toolchain
(xcodebuild -downloadComponent MetalToolchain). Without Xcode, use the default build (no $2)."
}
if [ $NOPATCH = 1 ]; then
  need_xcode_tool metal --no-patch
  xcodebuild -version >/dev/null 2>&1 || die "xcodebuild not found: --no-patch needs full Xcode, not just the Command Line Tools."
fi
if [ $COMPILE_METALLIB = 1 ]; then need_xcode_tool metal --compile-metallib; fi
command -v lipo >/dev/null 2>&1 || die "lipo not found: install the Command Line Tools (xcode-select --install)."

# Every build happens in a temporary `git clone --shared` of the checkout at $HEAD, patched there:
# your checkout is never modified or moved.
GB="$REPO/scripts/ghostty-build"
SHORT=$(printf %.12s "$HEAD")
SRC=$GHOSTTY
clone_tree() {
  [ -n "$TREE" ] && return
  program_status working "GhosttyKit: cloning Ghostty" "a temporary clone at $SHORT"
  TREE=$(mktemp -d "${TMPDIR:-/tmp}/ghostty-patched.XXXXXX")
  git clone -q --shared "$GHOSTTY" "$TREE"
  git -C "$TREE" -c advice.detachedHead=false checkout -q --detach "$HEAD"
  SRC=$TREE
}

# =================================================================================================
# Building without Xcode (#42). Everything for this lives in scripts/ghostty-build/; its README.md
# explains each file and how to remove the mechanism (this block and the two options above).
# Sets SRC, the tree to build in (a patched temporary clone), and EXTRA, extra zig build flags.
# =================================================================================================
EXTRA=
shaders_sha256() { git -C "$GHOSTTY" show "$HEAD:src/renderer/shaders/shaders.metal" | shasum -a 256 | cut -d' ' -f1; }
compile_metallib() {  # regenerate $GB/$SHORT.metallib and its provenance from the checkout
  program_status working "GhosttyKit: compiling the shaders"
  IR=$(mktemp "${TMPDIR:-/tmp}/ghostty-ir.XXXXXX")
  git -C "$GHOSTTY" show "$HEAD:src/renderer/shaders/shaders.metal" > "$IR.metal"
  xcrun -sdk macosx metal -o "$IR" -c "$IR.metal" -mmacos-version-min=13.0.0
  xcrun -sdk macosx metallib -o "$GB/$SHORT.metallib" "$IR"
  rm -f "$IR" "$IR.metal"
  cat > "$GB/$SHORT.metallib.txt" <<PROVENANCE
# Provenance of $SHORT.metallib, Ghostty's compiled Metal shaders (opaque; see README.md).
pin=$HEAD
# sha256 of src/renderer/shaders/shaders.metal at the pin (the only Metal source); checked before use.
shaders_sha256=$(shaders_sha256)
metallib_sha256=$(shasum -a 256 "$GB/$SHORT.metallib" | cut -d' ' -f1)
compiled_with=$(xcodebuild -version | tr '\n' ' ')/ $(xcrun -sdk macosx metal --version | head -1)
# Regenerate with: scripts/build-ghosttykit.sh --compile-metallib, which runs the same commands as
# Ghostty's own MetallibStep.zig (its output is byte-identical to the stock build's):
#   xcrun -sdk macosx metal -o Ghostty.ir -c src/renderer/shaders/shaders.metal -mmacos-version-min=13.0.0
#   xcrun -sdk macosx metallib -o $SHORT.metallib Ghostty.ir
PROVENANCE
  echo "regenerated $GB/$SHORT.metallib"
}
prepare_patched_tree() {
  for f in patch metallib metallib.txt; do
    [ -f "$GB/$SHORT.$f" ] || die "no $GB/$SHORT.$f for Ghostty $HEAD. After a pin bump, follow
\"Pin bumps\" in scripts/ghostty-build/README.md, or build the stock way with --no-patch (needs Xcode)."
  done
  WANT=$(sed -n 's/^shaders_sha256=//p' "$GB/$SHORT.metallib.txt")
  GOT=$(shaders_sha256)
  [ "$GOT" = "$WANT" ] || die "Ghostty's shaders.metal at $HEAD (sha256 $GOT) isn't the one
$SHORT.metallib was compiled from ($WANT). Regenerate it on a Mac with Xcode: --compile-metallib."
  [ "$(shasum -a 256 "$GB/$SHORT.metallib" | cut -d' ' -f1)" = "$(sed -n 's/^metallib_sha256=//p' "$GB/$SHORT.metallib.txt")" ] \
    || die "$GB/$SHORT.metallib doesn't match the metallib_sha256 in $SHORT.metallib.txt"
  EXTRA="-Dmetallib=\"$GB/$SHORT.metallib\""
  if [ $DRY = 1 ]; then SRC="<temporary clone of $GHOSTTY with $SHORT.patch>"; return; fi
  clone_tree
  program_status working "GhosttyKit: patching Ghostty" "$SHORT.patch"
  git -C "$TREE" apply "$GB/$SHORT.patch" || die "$GB/$SHORT.patch doesn't apply to Ghostty $HEAD"
}
if [ $COMPILE_METALLIB = 1 ] && [ $DRY = 0 ]; then compile_metallib; fi
if [ $NOPATCH = 0 ]; then prepare_patched_tree; fi
# ===================================== end of the #42 block ======================================

# Dealer's runtime patch (#89): changes what libghostty does (OSC 7501 reaches ghostty.h as
# GHOSTTY_ACTION_PROGRAM_STATUS), unlike the #42 build patch, so it's applied with --no-patch too.
# The marker names the patch level; bump it in runtime.version whenever the patch changes.
MARKER=$(grep -v '^#' "$GB/runtime.version" | tr -d '[:space:]')
[ -n "$MARKER" ] || die "no marker in $GB/runtime.version"
[ -f "$GB/$SHORT.runtime.patch" ] || die "no $GB/$SHORT.runtime.patch for Ghostty $HEAD. After a pin bump,
rebase it (\"Runtime patch\" in scripts/ghostty-build/README.md)."
if [ $DRY = 1 ]; then
  if [ $NOPATCH = 0 ]; then SRC="<temporary clone of $GHOSTTY with $SHORT.patch and $SHORT.runtime.patch>"
  else SRC="<temporary clone of $GHOSTTY with $SHORT.runtime.patch>"; fi
else
  clone_tree
  program_status working "GhosttyKit: patching Ghostty" "$SHORT.runtime.patch"
  git -C "$TREE" apply "$GB/$SHORT.runtime.patch" || die "$GB/$SHORT.runtime.patch doesn't apply to Ghostty $HEAD"
fi

echo "ghostty: $GHOSTTY @ $HEAD"
if [ $NOPATCH = 1 ]; then echo "build:   $SRC, stock build steps (needs Xcode)"
else echo "build:   $SRC + -Dmetallib (no Xcode needed)"; fi
echo "zig:     $ZIG ($HAVE)"
echo "output:  $OUT/GhosttyKit.xcframework, $OUT/GhosttyVt.xcframework"
# The xcframework build also installs Ghostty's resources (shell integration, themes, terminfo)
# under the install prefix. A fresh prefix keeps stale files from older builds out of them and
# leaves the checkout's own zig-out alone; the framework itself always goes to macos/.
STAGE=$(mktemp -d "${TMPDIR:-/tmp}/ghosttykit-prefix.XXXXXX")  # removed by cleanup, with TREE
# The pin check (#35) reads the commit from the version string Ghostty embeds, and requires the
# runtime patch's marker (#89): always `X.Y.Z-<marker>+<hash12>` (e.g. `1.4.0-dealer.1+83fb95624b04`).
# Ghostty's own string would be `X.Y.Z-<branch>+<hash>` off a tag and a bare `X.Y.Z` at a release
# tag (#85). The pre-release part only makes Ghostty's release_channel `tip`, which seeds nothing
# but `auto-update-channel` (Sparkle, unused by Dealer). Never put the marker after the hash:
# GhosttyVersion.commit(of:) would then find no commit and the banner would stay silent.
ZON_VERSION=$(git -C "$GHOSTTY" show "$HEAD:build.zig.zon" | sed -n 's/^ *\.version *= *"\([0-9][0-9.]*\)".*/\1/p' | head -1)
[ -n "$ZON_VERSION" ] || die "can't read .version from build.zig.zon at $HEAD"
VERSION_STRING="$ZON_VERSION-$MARKER+$SHORT"
VERSION_FLAG="-Dversion-string=$VERSION_STRING"
echo "version: $VERSION_STRING"
BUILD="\"$ZIG\" build -p \"$STAGE\" -Demit-xcframework=true -Dxcframework-target=native -Demit-macos-app=false -Doptimize=ReleaseFast $VERSION_FLAG $EXTRA"

# libghostty-vt (#110, #112), for dealer-daemon: a second zig build in the same patched tree, so
# the daemon's headless terminal and the app's surfaces come from identical sources (they must
# agree on the snapshot format). It has its own version, `lib_version` in build.zig (0.1.0), and
# gets the same `-<marker>+<hash12>` stamp through -Dlib-version-string; without it the library
# says only `0.1.0-dev`. -Demit-xcframework=false must be explicit: in lib-vt mode it defaults
# to "xcodebuild is on PATH", which would build a universal (and iOS) xcframework through Xcode.
# DEVELOPER_DIR points it at the Command Line Tools (#110's tested setup) unless you set one.
VT_STAGE=$(mktemp -d "${TMPDIR:-/tmp}/ghostty-vt-prefix.XXXXXX")  # removed by cleanup
LIB_VERSION=$(git -C "$GHOSTTY" show "$HEAD:build.zig" | sed -n 's/^const lib_version = "\([0-9][0-9.]*\).*/\1/p' | head -1)
[ -n "$LIB_VERSION" ] || die "can't read lib_version from build.zig at $HEAD"
VT_VERSION_STRING="$LIB_VERSION-$MARKER+$SHORT"
VT_DEVELOPER_DIR=${DEVELOPER_DIR:-}
if [ -z "$VT_DEVELOPER_DIR" ] && [ -d /Library/Developer/CommandLineTools ]; then
  VT_DEVELOPER_DIR=/Library/Developer/CommandLineTools
fi
echo "vt:      $VT_VERSION_STRING${VT_DEVELOPER_DIR:+ (DEVELOPER_DIR=$VT_DEVELOPER_DIR)}"
VT_BUILD="${VT_DEVELOPER_DIR:+DEVELOPER_DIR=\"$VT_DEVELOPER_DIR\" }\"$ZIG\" build -p \"$VT_STAGE\" -Demit-lib-vt=true -Demit-xcframework=false -Doptimize=ReleaseFast -Dlib-version-string=$VT_VERSION_STRING"
if [ $DRY = 1 ]; then
  echo "dry run, would run in $SRC:"
  echo "  $BUILD"
  echo "  $VT_BUILD"
  echo "  then replace $OUT/GhosttyKit.xcframework with <that tree>/macos/GhosttyKit.xcframework"
  echo "  (module map moved to Headers/GhosttyKit/module.modulemap),"
  echo "  $OUT/GhosttyVt.xcframework with one wrapped from <vt prefix>/{lib/libghostty-vt.a,include/ghostty}"
  echo "  and $OUT/ghostty-resources/{ghostty,terminfo} with <prefix>/share/{ghostty,terminfo}"
  program_status done "GhosttyKit: dry run" "would build $VERSION_STRING and vt $VT_VERSION_STRING"
  exit 0
fi

program_status working "GhosttyKit: zig build" "$VERSION_STRING; this takes several minutes"
(cd "$SRC" && eval "$BUILD")
program_status working "libghostty-vt: zig build" "$VT_VERSION_STRING; this takes a few minutes"
(cd "$SRC" && eval "$VT_BUILD")
[ -f "$VT_STAGE/lib/libghostty-vt.a" ] && [ -f "$VT_STAGE/include/ghostty/vt.h" ] \
  || die "the vt build installed no lib/libghostty-vt.a or include/ghostty/vt.h under $VT_STAGE"

# Both libraries are built before either is installed, so a failed build leaves vendor/ as it was.
program_status working "GhosttyKit: installing the frameworks" "$OUT"
mkdir -p "$OUT"
# In a git worktree vendor/*.xcframework are usually symlinks to another checkout's copies.
# rm on the link path (no trailing slash) removes only the link, never the framework it points to.
rm -rf "$OUT/GhosttyKit.xcframework"
cp -R "$SRC/macos/GhosttyKit.xcframework" "$OUT/"
# Module maps live in Headers/<Module>/ (#110, #112): SwiftPM's build system copies every binary
# target's Headers/ into one include/ directory, so two top-level module.modulemap files collide
# ("Multiple commands produce …/include/module.modulemap"). GhosttyKit's names its one header
# (`header`, not `umbrella header`, which would claim the whole shared include/ and warn about
# every vt header in it).
for h in "$OUT/GhosttyKit.xcframework"/*/Headers; do
  [ -f "$h/ghostty.h" ] || die "no ghostty.h in $h"
  rm -f "$h/module.modulemap"
  mkdir -p "$h/GhosttyKit"
  cat > "$h/GhosttyKit/module.modulemap" <<'MAP'
// Written by scripts/build-ghosttykit.sh (#112). In a subdirectory, with `header` rather than
// `umbrella header`, so it can share SwiftPM's include/ directory with GhosttyVt's module map.
module GhosttyKit {
    header "../ghostty.h"
    export *
}
MAP
done
echo "$OUT/GhosttyKit.xcframework updated"

# GhosttyVt.xcframework: the static library and headers, wrapped by hand like the #42 writer does
# (no xcodebuild). The slice is named after the archive's own architectures (native: arm64 here).
VT="$OUT/GhosttyVt.xcframework"
ARCHS=$(lipo -archs "$VT_STAGE/lib/libghostty-vt.a")
SLICE="macos-$(printf %s "$ARCHS" | tr ' ' _)"
rm -rf "$VT"
mkdir -p "$VT/$SLICE/Headers/GhosttyVt"
cp "$VT_STAGE/lib/libghostty-vt.a" "$VT/$SLICE/"
cp -R "$VT_STAGE/include/ghostty" "$VT/$SLICE/Headers/"
cat > "$VT/$SLICE/Headers/GhosttyVt/module.modulemap" <<'MAP'
// Written by scripts/build-ghosttykit.sh (#112). In a subdirectory so it can share SwiftPM's
// include/ directory with GhosttyKit's module map. dealer-daemon only: never link it into the app.
module GhosttyVt {
    umbrella header "../ghostty/vt.h"
    export *
}
MAP
ARCH_XML=$(for a in $ARCHS; do printf '<string>%s</string>' "$a"; done)
cat > "$VT/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict><key>AvailableLibraries</key><array><dict>
<key>BinaryPath</key><string>libghostty-vt.a</string><key>HeadersPath</key><string>Headers</string>
<key>LibraryIdentifier</key><string>$SLICE</string><key>LibraryPath</key><string>libghostty-vt.a</string>
<key>SupportedArchitectures</key><array>$ARCH_XML</array><key>SupportedPlatform</key><string>macos</string>
</dict></array><key>CFBundlePackageType</key><string>XFWK</string><key>XCFrameworkFormatVersion</key><string>1.0</string>
</dict></plist>
PLIST
echo "$VT updated ($ARCHS)"

# Ghostty's resources from the same build (#41): bundle.sh ships them in Dealer.app, and the
# self-test reads them from vendor/. ghostty-commit stamps the commit they came from (checked by
# check-ghostty.sh). Same symlink rule as above for worktrees.
RES="$OUT/ghostty-resources"
program_status working "GhosttyKit: copying Ghostty's resources" "$RES"
[ -d "$STAGE/share/ghostty/shell-integration" ] || die "the build installed no share/ghostty/shell-integration under $STAGE"
rm -rf "$RES"
mkdir -p "$RES"
cp -R "$STAGE/share/ghostty" "$RES/ghostty"
cp -R "$STAGE/share/terminfo" "$RES/terminfo"
echo "$HEAD" > "$RES/ghostty-commit"
echo "$RES updated ($(du -sh "$RES" | cut -f1))"
"$REPO/scripts/check-ghostty.sh" "$OUT/GhosttyKit.xcframework" "$VT" || true
program_status done "GhosttyKit and libghostty-vt built" "$VERSION_STRING in $OUT"
