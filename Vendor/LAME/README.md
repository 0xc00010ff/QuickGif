# LAME (vendored)

QuickGif encodes MP3 with libmp3lame from LAME 4.0. It is built as its own
dynamic library (`LAME.framework` in `QuickGif.app/Contents/Frameworks`, linked
via `@rpath`) so it stays a separate, replaceable LGPL component; the rest of
QuickGif is MIT.

- **Version**: LAME 4.0
- **Origin**: https://downloads.sourceforge.net/project/lame/lame/4.0/lame-4.0.tar.gz
  (fetched with `brew fetch --build-from-source lame`)
- **SHA-256**: `3df5124d5ad3a98312ffd7ba6a9b36230e4f8a3e66d3ce0f425e336c32d216eb`
- **Licence**: GNU LGPL 2 or later: `COPYING` (full text) and `LICENSE` (LAME's
  note on using the library), both copied unchanged from the tarball.
- **Project**: https://lame.sourceforge.io

## What is here

| Path | From the tarball |
|---|---|
| `Sources/LAME/libmp3lame/*.c, *.h` | `libmp3lame/`, unchanged |
| `Sources/LAME/libmp3lame/vector/` | `libmp3lame/vector/xmm_quantize_sub.c`, `lame_intrin.h`, unchanged |
| `Sources/LAME/include/lame.h` | `include/lame.h`, unchanged |
| `Sources/LAME/config.h` | **new**: hand-written instead of running `configure` |
| `Sources/LAME/include/module.modulemap` | **new**: exposes `lame.h` to Swift as `import LAME` |
| `Package.swift` | **new**: builds the library as a dynamic SwiftPM product |

No LAME source file was modified.

## Left out

- `libmp3lame/mpglib_interface.c`: the optional decoder glue. In 4.0 it needs
  the external libmpg123; without it `DECODE_ON_THE_FLY` stays off and the
  `hip_*` / `lame_decode*` functions declared in `lame.h` are not built.
- `libmp3lame/i386/` (NASM assembly), `mpglib/`, `frontend/` (the `lame`
  command), and the docs, build scripts, Windows/DirectShow/ACM wrappers, test
  files and Debian packaging.

## config.h

Mirrors what `configure --disable-decoder --disable-frontend` sets with clang on
macOS. Per architecture:

- **arm64**: plain C paths.
- **x86_64**: `HAVE_XMMINTRIN_H`, `MIN_ARCH_SSE` and `USE_FAST_LOG`, so the
  SSE2 FFT and quantizer in `vector/xmm_quantize_sub.c` are always used (every
  x86_64 Mac has SSE2). On arm64 that file compiles to nothing.

It also silences compiler warnings for the vendored C, so they don't clutter
the app's build log.

## Replacing or updating

Swap in another libmp3lame release by copying the same files over and
rebuilding (`swift build` here, or the app in Xcode). To swap the library in a
built app, replace `Contents/Frameworks/LAME.framework` with one exporting the
same `lame_*` symbols and re-sign the app.
