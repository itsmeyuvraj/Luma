# Third-Party Licenses & Corresponding Source Notices

Luma binary distributions (`Luma.app`) are licensed under the **GNU General Public License v3.0 or later (`GPL-3.0-or-later`)** because the standalone application embeds GPLv3-configured FFmpeg shared libraries alongside `x264`, `x265`, and `openssl@4`. See [`LICENSE`](./LICENSE) for the full GNU General Public License v3.0 text.

## Bundled Dynamic Libraries (`Contents/Frameworks/Deps/`)

All 16 non-system dynamic libraries bundled in `dist/Luma.app/Contents/Frameworks/Deps/` are derived from unmodified Homebrew `arm64` packages:

| Upstream Package | Version | Bundled Library File(s) | License | Homepage / Upstream Source |
|---|---|---|---|---|
| **FFmpeg** (`ffmpeg`) | `9.1` | `libavcodec.63.dylib`, `libavformat.63.dylib`, `libavutil.61.dylib`, `libswresample.7.dylib`, `libswscale.10.dylib` | `GPL-3.0-or-later` | Homepage: https://ffmpeg.org/ <br>Source: https://ffmpeg.org/releases/ffmpeg-9.1.tar.xz |
| **x264** (`x264`) | `r3222` | `libx264.165.dylib` | `GPL-2.0-or-later` | Homepage: https://www.videolan.org/developers/x264.html <br>Source: https://code.videolan.org/videolan/x264.git |
| **x265** (`x265`) | `4.3` | `libx265.217.dylib` | `GPL-2.0-or-later` | Homepage: https://github.com/Multicorewareinc/x265 <br>Source: https://github.com/Multicorewareinc/x265/releases/download/4.3/x265_4.3.tar.gz |
| **OpenSSL** (`openssl@4`) | `4.1.0` | `libcrypto.4.dylib`, `libssl.4.dylib` | `Apache-2.0` | Homepage: https://openssl-library.org <br>Source: https://github.com/openssl/openssl/releases/download/openssl-4.1.0/openssl-4.1.0.tar.gz |
| **dav1d** (`dav1d`) | `1.5.5` | `libdav1d.7.dylib` | `BSD-2-Clause` | Homepage: https://code.videolan.org/videolan/dav1d <br>Source: https://code.videolan.org/videolan/dav1d/-/archive/1.5.5/dav1d-1.5.5.tar.bz2 |
| **LAME** (`lame`) | `4.0` | `libmp3lame.0.dylib` | `LGPL-2.0-or-later` | Homepage: https://lame.sourceforge.io/ <br>Source: https://downloads.sourceforge.net/project/lame/lame/4.0/lame-4.0.tar.gz |
| **libvpx** (`libvpx`) | `1.17.0` | `libvpx.12.dylib` | `BSD-3-Clause` | Homepage: https://www.webmproject.org/code/ <br>Source: https://github.com/webmproject/libvpx/archive/refs/tags/v1.17.0.tar.gz |
| **mpg123** (`mpg123`) | `1.33.7` | `libmpg123.0.dylib` | `LGPL-2.1-only` | Homepage: https://www.mpg123.de/ <br>Source: https://www.mpg123.de/download/mpg123-1.33.7.tar.bz2 |
| **Opus** (`opus`) | `1.6.1` | `libopus.0.dylib` | `BSD-3-Clause` | Homepage: https://www.opus-codec.org/ <br>Source: https://ftp.osuosl.org/pub/xiph/releases/opus/opus-1.6.1.tar.gz |
| **SVT-AV1** (`svt-av1`) | `4.3.0` | `libSvtAv1Enc.4.dylib` | `BSD-3-Clause` | Homepage: https://gitlab.com/AOMediaCodec/SVT-AV1 <br>Source: https://gitlab.com/AOMediaCodec/SVT-AV1/-/archive/v4.3.0/SVT-AV1-v4.3.0.tar.bz2 |
| **XZ Utils** (`xz`) | `5.8.4` | `liblzma.5.dylib` | `0BSD AND GPL-2.0-or-later` | Homepage: https://tukaani.org/xz/ <br>Source: https://github.com/tukaani-project/xz/releases/download/v5.8.4/xz-5.8.4.tar.gz |

## FFmpeg Build Configuration (`ffmpeg -version`)

```text
ffmpeg version 9.1 Copyright (c) 2000-2026 the FFmpeg developers
built with Apple clang version 21.0.0 (clang-2100.4.1.1)
configuration: --prefix=/opt/homebrew/Cellar/ffmpeg/9.1 --enable-shared --enable-pthreads --enable-version3 --cc=clang --host-cflags= --host-ldflags= --enable-ffplay --enable-gpl --enable-libsvtav1 --enable-libopus --enable-libx264 --enable-libmp3lame --enable-libdav1d --enable-libvmaf --enable-libvpx --enable-libx265 --enable-openssl --enable-videotoolbox --enable-audiotoolbox --disable-libxcb --disable-xlib --enable-neon
libavutil      61. 19.100 / 61. 19.100
libavcodec     63. 24.100 / 63. 24.100
libavformat    63. 16.100 / 63. 16.100
libavdevice    63.  5.100 / 63.  5.100
libavfilter    12.  8.100 / 12.  8.100
libswscale     10.  5.100 / 10.  5.100
libswresample   7.  6.100 /  7.  6.100
```

## Corresponding Source Notice (GNU GPLv3 Section 6)

Under Section 6 of the GNU General Public License v3.0, recipients of `Luma.app` binaries are entitled to receive the Corresponding Source for both Luma and the bundled GPL/LGPL libraries:

- **Luma application & `LumaCore` source code (tagged releases & build scripts):**  
  https://github.com/itsmeyuvraj/Luma  
  Reproducible standalone bundle packaging scripts are included in `Scripts/bundle_standalone.sh` and `Scripts/package_cask.sh`.
- **FFmpeg & bundled library sources:**  
  Corresponding source archives for the exact versions bundled in this release are hosted at the upstream URLs listed in the table above (and defined in the Homebrew core formulae used during packaging, e.g. `https://github.com/Homebrew/homebrew-core`).
- **Written Offer for Corresponding Source:**  
  To request a copy of the exact Corresponding Source tarball matching any distributed `Luma.app` release if an upstream URL becomes unavailable, open a request on https://github.com/itsmeyuvraj/Luma/issues specifying the Luma release version. This offer is valid for at least three years from the release date and for as long as spare parts or support are offered for that binary release.
