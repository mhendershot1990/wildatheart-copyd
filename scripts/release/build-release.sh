#!/usr/bin/env bash
# Builds a wah-copyd release: universal wah-copyd + the bundled LGPL ffprobe,
# packaged the way the wildatheart launcher and `wah-server software sync`
# expect (a .zip, its .zip.sha256 and release.json).
#
#   scripts/release/build-release.sh [VERSION]
#
# VERSION (e.g. 0.2.0 or v0.2.0) defaults to the `v*` tag on HEAD. It must
# match CopydVersion.current, the version the binary reports.
#
# Output (OUT_DIR, default .build/dist):
#   wah-copyd-<version>.zip          bin/wah-copyd, bin/ffprobe, licences, release.json
#   wah-copyd-<version>.zip.sha256   "<hex>  <name>"
#   release.json                     {"min_server_api", "version", "protocol", ...}
#   ffmpeg-<x.y.z>.tar.xz            the exact FFmpeg source ffprobe was built from (LGPL)
#
# Environment (all optional):
#   CODESIGN_IDENTITY    sign both binaries (hardened runtime); unsigned if unset
#   APPLE_ID, APPLE_APP_SPECIFIC_PASSWORD, APPLE_TEAM_ID
#                        notarize the signed zip (needs CODESIGN_IDENTITY)
#   MIN_SERVER_API       release.json min_server_api (default 1.0)
#   OUT_DIR              output folder (default .build/dist)
#   FORCE_FFPROBE_BUILD=1  rebuild ffprobe even if .build/ffprobe is current
#   ALLOW_VERSION_MISMATCH=1  local testing only: skip the version check
#
# Runs with macOS's /bin/bash 3.2: no associative arrays, mapfile or ${x,,}.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
OUT_DIR="${OUT_DIR:-$ROOT/.build/dist}"
FFPROBE_SCRIPT="$ROOT/scripts/ffprobe/build-ffprobe.sh"
FFPROBE_DIR="$ROOT/.build/ffprobe"
FFPROBE_WORK="$ROOT/.build/ffprobe-work"
MIN_SERVER_API="${MIN_SERVER_API:-1.0}"
SIGN_PREFIX="film.wildatheart"

# Same hermetic rule as build-ffprobe.sh: Homebrew-style exports must not leak
# x86 or third-party headers/libraries into the build.
unset CFLAGS CPPFLAGS CXXFLAGS LDFLAGS LIBRARY_PATH CPATH C_INCLUDE_PATH PKG_CONFIG_PATH

die() { echo "error: $*" >&2; exit 1; }
warn() {
  if [ -n "${GITHUB_ACTIONS:-}" ]; then echo "::warning::$*"; else echo "warning: $*" >&2; fi
}
step() { echo; echo "==> $*"; }

# ---------------------------------------------------------------- version
VERSION="${1:-}"
if [ -z "$VERSION" ]; then
  VERSION="$(git -C "$ROOT" describe --tags --exact-match --match 'v*' HEAD 2>/dev/null)" \
    || die "no version given and HEAD has no v* tag (usage: $0 [VERSION])"
fi
VERSION="${VERSION#v}"
SEMVER='^[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.-]+)?$'
[[ "$VERSION" =~ $SEMVER ]] || die "version '$VERSION' is not X.Y.Z[-pre]"
NAME="wah-copyd-$VERSION"

# FFmpeg pin, read from the ffprobe script so it stays the single source.
script_var() { sed -n "s/^$1=\"\(.*\)\"$/\1/p" "$FFPROBE_SCRIPT"; }
FFMPEG_VERSION="$(script_var FFMPEG_VERSION)"
FFMPEG_SHA256="$(script_var FFMPEG_SHA256)"
[ -n "$FFMPEG_VERSION" ] && [ -n "$FFMPEG_SHA256" ] || die "can't read the FFmpeg pin from $FFPROBE_SCRIPT"
TARBALL="ffmpeg-$FFMPEG_VERSION.tar.xz"

echo "wah-copyd $VERSION (FFmpeg $FFMPEG_VERSION) → $OUT_DIR"

# ------------------------------------------------------- universal wah-copyd
step "Building wah-copyd (arm64 + x86_64, release)"
cd "$ROOT"
SLICES=""
for arch in arm64 x86_64; do
  swift build -c release --product wah-copyd --arch "$arch"
  bin="$(swift build -c release --product wah-copyd --arch "$arch" --show-bin-path)/wah-copyd"
  [ -x "$bin" ] || die "missing $bin"
  SLICES="$SLICES $bin"
done
UNIVERSAL="$ROOT/.build/wah-copyd-universal"
# shellcheck disable=SC2086 # SLICES is a space-separated list of paths without spaces
lipo -create -output "$UNIVERSAL" $SLICES

REPORTED="$("$UNIVERSAL" --version)"            # "wah-copyd 0.1.0 (wah-copyd/1)"
BIN_VERSION="$(echo "$REPORTED" | awk '{print $2}')"
PROTOCOL="$(echo "$REPORTED" | sed -n 's/.*(\(.*\)).*/\1/p')"
[ -n "$PROTOCOL" ] || die "can't read the protocol from '$REPORTED'"
if [ "$BIN_VERSION" != "$VERSION" ]; then
  if [ "${ALLOW_VERSION_MISMATCH:-}" = "1" ]; then
    warn "binary reports $BIN_VERSION, packaging as $VERSION (ALLOW_VERSION_MISMATCH=1)"
  else
    die "binary reports $BIN_VERSION but the release is $VERSION: bump CopydVersion.current in Sources/CopydCore/EventSpool.swift"
  fi
fi

# ------------------------------------------------------------------ ffprobe
step "ffprobe $FFMPEG_VERSION"
ffprobe_current() {
  [ -x "$FFPROBE_DIR/ffprobe" ] && [ -f "$FFPROBE_DIR/LICENSE.LGPLv2.1" ] \
    && head -1 "$FFPROBE_DIR/NOTICE.ffprobe.txt" 2>/dev/null | grep -q "^ffprobe $FFMPEG_VERSION " \
    && lipo "$FFPROBE_DIR/ffprobe" -verify_arch arm64 x86_64
}
if [ "${FORCE_FFPROBE_BUILD:-}" != "1" ] && ffprobe_current; then
  echo "reusing $FFPROBE_DIR (built for $FFMPEG_VERSION)"
else
  bash "$FFPROBE_SCRIPT" "$FFPROBE_DIR"
  ffprobe_current || die "ffprobe build did not produce a universal $FFMPEG_VERSION binary"
fi

# The LGPL source must ship alongside the binary. The tarball is normally left
# behind by the ffprobe build; on a cached build, fetch it again and verify.
mkdir -p "$FFPROBE_WORK"
[ -f "$FFPROBE_WORK/$TARBALL" ] || curl -sSfL -o "$FFPROBE_WORK/$TARBALL" "https://ffmpeg.org/releases/$TARBALL"
(cd "$FFPROBE_WORK" && echo "$FFMPEG_SHA256  $TARBALL" | shasum -a 256 -c -)

# ------------------------------------------------------------------ staging
step "Staging"
STAGE="$ROOT/.build/release-stage/$NAME"
rm -rf "$STAGE" && mkdir -p "$STAGE/bin" "$STAGE/licenses/ffprobe" "$STAGE/licenses/third-party"
cp "$UNIVERSAL" "$STAGE/bin/wah-copyd"
cp "$FFPROBE_DIR/ffprobe" "$STAGE/bin/ffprobe"
chmod 755 "$STAGE/bin/wah-copyd" "$STAGE/bin/ffprobe"
cp "$FFPROBE_DIR/LICENSE.LGPLv2.1" "$FFPROBE_DIR/NOTICE.ffprobe.txt" "$STAGE/licenses/ffprobe/"
cp "$FFPROBE_SCRIPT" "$STAGE/licenses/ffprobe/build-ffprobe.sh"
cat >"$STAGE/licenses/ffprobe/SOURCE-OFFER.txt" <<EOF
bin/ffprobe is FFmpeg $FFMPEG_VERSION, licensed under the GNU Lesser General
Public License version 2.1 or later (LICENSE.LGPLv2.1). It is a separate
program: wah-copyd runs it as a subprocess and does not link to it, so you may
replace bin/ffprobe with your own build.

Complete corresponding source: the unmodified official FFmpeg release
  $TARBALL
  sha256 $FFMPEG_SHA256
is published as an asset of the same GitHub release as this archive
(wah-copyd v$VERSION), and is also available from
  https://ffmpeg.org/releases/$TARBALL

build-ffprobe.sh in this folder is the exact script and configuration used to
build bin/ffprobe from that source (see NOTICE.ffprobe.txt). For three years
from the release date, the Wild at Heart maintainers will also provide that
source on request, for no more than the cost of copying it.
EOF
cp "$ROOT/Sources/Cxxhash/LICENSE" "$STAGE/licenses/third-party/xxHash.LICENSE"
GRDB_LICENSE="$ROOT/.build/checkouts/GRDB.swift/LICENSE"
[ -f "$GRDB_LICENSE" ] || die "missing $GRDB_LICENSE (swift build should have fetched it)"
cp "$GRDB_LICENSE" "$STAGE/licenses/third-party/GRDB.swift.LICENSE"

# Both binaries may only depend on macOS itself.
for bin in "$STAGE/bin/wah-copyd" "$STAGE/bin/ffprobe"; do
  # Dependency lines are tab-indented; the unindented lines are per-arch headers.
  bad="$(otool -L "$bin" | grep -E '^[[:space:]]' | awk '{print $1}' | grep -vE '^(/usr/lib/|/System/Library/)' || true)"
  [ -z "$bad" ] || die "$(basename "$bin") links non-system libraries: $bad"
  lipo "$bin" -verify_arch arm64 x86_64 || die "$(basename "$bin") is not universal"
done

# ------------------------------------------------------------------ signing
SIGNED=false
if [ -n "${CODESIGN_IDENTITY:-}" ]; then
  step "Signing with '$CODESIGN_IDENTITY' (hardened runtime)"
  for tool in wah-copyd ffprobe; do
    codesign --force --timestamp --options runtime \
      --identifier "$SIGN_PREFIX.$tool" --sign "$CODESIGN_IDENTITY" "$STAGE/bin/$tool"
    codesign --verify --strict --verbose=2 "$STAGE/bin/$tool"
  done
  SIGNED=true
else
  warn "CODESIGN_IDENTITY not set: binaries are unsigned (fine for testing, not for release)"
fi

# release.json goes into the zip (so it travels with the binaries) and next to it.
cat >"$STAGE/release.json" <<EOF
{
  "min_server_api": "$MIN_SERVER_API",
  "version": "$VERSION",
  "protocol": "$PROTOCOL",
  "ffmpeg": "$FFMPEG_VERSION",
  "commit": "$(git -C "$ROOT" rev-parse HEAD)",
  "signed": $SIGNED
}
EOF

# ------------------------------------------------------------------ package
step "Packaging"
mkdir -p "$OUT_DIR"
ZIP="$OUT_DIR/$NAME.zip"
rm -f "$ZIP" "$ZIP.sha256"
# -X: no extended attributes or uid/gid; -y: keep symlinks as links (none expected).
(cd "$STAGE" && zip -X -y -r -q "$ZIP" bin licenses release.json)
cp "$STAGE/release.json" "$OUT_DIR/release.json"
cp "$FFPROBE_WORK/$TARBALL" "$OUT_DIR/$TARBALL"

if $SIGNED && [ -n "${APPLE_ID:-}" ] && [ -n "${APPLE_APP_SPECIFIC_PASSWORD:-}" ] && [ -n "${APPLE_TEAM_ID:-}" ]; then
  step "Notarizing (bare binaries can't be stapled; Gatekeeper checks online)"
  xcrun notarytool submit "$ZIP" --apple-id "$APPLE_ID" \
    --password "$APPLE_APP_SPECIFIC_PASSWORD" --team-id "$APPLE_TEAM_ID" --wait
elif $SIGNED; then
  warn "notarization skipped (needs APPLE_ID, APPLE_APP_SPECIFIC_PASSWORD and APPLE_TEAM_ID)"
fi

# Checksum last: the zip must not change after this.
(cd "$OUT_DIR" && shasum -a 256 "$NAME.zip" >"$NAME.zip.sha256" && shasum -a 256 -c "$NAME.zip.sha256")

step "Done"
ls -l "$OUT_DIR"
unzip -l "$ZIP"
cat "$OUT_DIR/release.json"
