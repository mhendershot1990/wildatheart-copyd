# ffprobe for wah-copyd

wah-copyd reads clip metadata (codec, resolution, frame rate, duration,
timecode, audio channels) with `ffprobe`. We **build it ourselves** from
FFmpeg's official, GPG-signed release source, with an LGPL-only
configuration. Nothing third-party is downloaded, and anyone can repeat the
build.

```sh
scripts/ffprobe/build-ffprobe.sh            # → .build/ffprobe/{ffprobe, LICENSE.LGPLv2.1, NOTICE.ffprobe.txt}
```

| | |
|---|---|
| Version | FFmpeg **9.0.3** (latest fix release on the 9.0 branch), sha256 pinned in the script |
| Signature | verified against the FFmpeg release key `FCF9 86EA 15E6 E293 A564 4F10 B432 2F04 D676 58D8` |
| Licence | LGPL 2.1+. The script fails unless `configure` reports it. No `--enable-gpl`, `--enable-version3` or `--enable-nonfree`; auto-detection is off. |
| Contents | ffprobe only: all demuxers, parsers and decoders; no encoders, muxers, filters, devices, network or swscale |
| Binary | static, universal (arm64 + x86_64), macOS 12+, about 28 MB. Links only macOS system libraries (libSystem, libz, CoreFoundation/CoreVideo/CoreMedia). |
| Build time | about 2 minutes on Apple silicon. Needs Xcode command-line tools; `gpg` is optional (without it only the sha256 is checked). |

The build ignores `CFLAGS`/`LDFLAGS` from your shell, such as Homebrew
exports, and compiles against the macOS SDK only.

**Shipping it:** the launcher packages `.build/ffprobe/ffprobe` together with
`LICENSE.LGPLv2.1` and `NOTICE.ffprobe.txt`. Those two files are what LGPL
2.1 expects alongside the binary: the licence text, the exact source and the
configuration. Users must be able to replace the binary, so it stays a
separate file inside the app bundle and is not linked into wah-copyd.

**Updating FFmpeg:** change `FFMPEG_VERSION` and `FFMPEG_SHA256` (from the
signed tarball on ffmpeg.org/releases), run the script, and commit.
