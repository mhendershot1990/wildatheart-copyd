#!/usr/bin/env bash
# Builds the LGPL-only, universal (arm64 + x86_64) static `ffprobe` that
# wah-copyd uses to read clip metadata. Reproducible from FFmpeg's official,
# GPG-signed release tarball; nothing third-party is downloaded.
#
#   scripts/ffprobe/build-ffprobe.sh [OUT_DIR]      (default: .build/ffprobe)
#
# Output: OUT_DIR/ffprobe plus LICENSE/NOTICE files describing the exact
# source and configuration (what LGPL 2.1 §6 asks distributors to provide).
#
# Licence: FFmpeg's default configuration is LGPL 2.1+. We never pass
# --enable-gpl, --enable-version3 or --enable-nonfree, and disable
# auto-detection so no external (possibly GPL) library is linked by
# accident; only macOS's own zlib is enabled explicitly.
set -euo pipefail

FFMPEG_VERSION="9.0.3"
FFMPEG_SHA256="ca9648b3add91f598ae8fecdddc18d8e58adc210efff22fd14a3ed39664aa7da"
# FFmpeg release signing key <ffmpeg-devel@ffmpeg.org>
FFMPEG_KEY_FPR="FCF986EA15E6E293A5644F10B4322F04D67658D8"
MACOS_MIN="12.0"

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
OUT_DIR="${1:-$ROOT/.build/ffprobe}"
WORK="${WORK_DIR:-$ROOT/.build/ffprobe-work}"
TARBALL="ffmpeg-$FFMPEG_VERSION.tar.xz"
URL="https://ffmpeg.org/releases/$TARBALL"

# Hermetic build: ignore compiler/linker flags from the caller's shell (e.g.
# Homebrew's -I/usr/local/opt/... exports would link x86 libraries into the
# arm64 slice) and compile against the macOS SDK only.
unset CFLAGS CPPFLAGS CXXFLAGS LDFLAGS LIBRARY_PATH CPATH C_INCLUDE_PATH PKG_CONFIG_PATH
SDK="$(xcrun --sdk macosx --show-sdk-path)"

mkdir -p "$WORK" "$OUT_DIR"
cd "$WORK"

# 1. Source: download once, then always verify hash and signature.
[[ -f "$TARBALL" ]] || curl -sSfLO "$URL"
[[ -f "$TARBALL.asc" ]] || curl -sSfLO "$URL.asc"
echo "$FFMPEG_SHA256  $TARBALL" | shasum -a 256 -c -
if command -v gpg >/dev/null; then
  # Throwaway keyring with a short path (gpg-agent's socket path is limited
  # to ~100 characters); never touches the user's own keyring.
  GNUPGHOME="$(mktemp -d /tmp/wahgpg.XXXXXX)"
  export GNUPGHOME
  trap 'gpgconf --kill gpg-agent 2>/dev/null; rm -rf "$GNUPGHOME"' EXIT
  curl -sSfL https://ffmpeg.org/ffmpeg-devel.asc | gpg --quiet --import
  gpg --status-fd 1 --verify "$TARBALL.asc" "$TARBALL" 2>/dev/null | grep -q "VALIDSIG $FFMPEG_KEY_FPR" \
    || { echo "signature check failed" >&2; exit 1; }
  echo "signature OK ($FFMPEG_KEY_FPR)"
else
  echo "gpg not found: relying on the pinned sha256 only" >&2
fi

# 2. One static build per architecture.
CONFIGURE_FLAGS=(
  --disable-autodetect --enable-zlib
  --disable-programs --enable-ffprobe
  --disable-doc --disable-network --disable-debug
  --disable-avdevice --disable-swscale
  --disable-encoders --disable-muxers --disable-filters --disable-outdevs --disable-indevs
  --enable-static --disable-shared
  --target-os=darwin
)

build_arch() {
  local arch="$1" dir="$WORK/build-$1"
  rm -rf "$dir" && mkdir -p "$dir"
  tar -xJf "$WORK/$TARBALL" -C "$dir" --strip-components 1
  (
    cd "$dir"
    local extra=()
    # x86 SIMD needs nasm; metadata probing doesn't need it, so skip it and
    # keep the build dependency-free.
    [[ "$arch" == "x86_64" ]] && extra+=(--disable-x86asm)
    ./configure "${CONFIGURE_FLAGS[@]}" ${extra[@]+"${extra[@]}"} \
      --arch="$arch" --enable-cross-compile \
      --cc="clang -arch $arch" \
      --sysroot="$SDK" \
      --extra-cflags="-mmacosx-version-min=$MACOS_MIN" \
      --extra-ldflags="-mmacosx-version-min=$MACOS_MIN" >"$WORK/configure-$arch.log"
    # Refuse anything but an LGPL configuration.
    grep -q '^License: LGPL version 2.1 or later' "$WORK/configure-$arch.log" \
      || grep -q 'License: LGPL version 2.1 or later' "$dir/ffbuild/config.log" \
      || { echo "configure did not produce an LGPL 2.1+ build for $arch" >&2; exit 1; }
    make -j"$(sysctl -n hw.ncpu)" ffprobe >"$WORK/make-$arch.log"
  )
}

build_arch arm64
build_arch x86_64

# 3. Universal binary + compliance notes.
lipo -create -output "$OUT_DIR/ffprobe" "$WORK/build-arm64/ffprobe" "$WORK/build-x86_64/ffprobe"
strip -x "$OUT_DIR/ffprobe"
cp "$WORK/build-arm64/COPYING.LGPLv2.1" "$OUT_DIR/LICENSE.LGPLv2.1"
cat >"$OUT_DIR/NOTICE.ffprobe.txt" <<EOF
ffprobe ${FFMPEG_VERSION} (FFmpeg) — licensed under the GNU LGPL version 2.1 or later.

Built from the unmodified official release ${URL}
  sha256 ${FFMPEG_SHA256}
  signed by FFmpeg release signing key ${FFMPEG_KEY_FPR}

Configuration (both architectures, macOS >= ${MACOS_MIN}):
  ${CONFIGURE_FLAGS[*]}
  (x86_64 additionally: --disable-x86asm)

No GPL, version3 or nonfree components are enabled. To rebuild or relink
with a modified FFmpeg, run scripts/ffprobe/build-ffprobe.sh from the
wah-copy repository with a different source tarball.
EOF

"$OUT_DIR/ffprobe" -hide_banner -version | head -1
lipo -info "$OUT_DIR/ffprobe"
echo "→ $OUT_DIR"
