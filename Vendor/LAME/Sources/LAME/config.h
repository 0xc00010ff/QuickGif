/*
 * Hand-written replacement for LAME's autoconf config.h, for macOS on
 * arm64 and x86_64 (clang). It mirrors what LAME 4.0's configure produces
 * there with --disable-decoder --disable-frontend, plus SSE on x86_64.
 * Every macro the encoder library reads is listed; the rest of
 * config.h.in only concerns the frontend or other platforms.
 */
#ifndef LAME_CONFIG_H
#define LAME_CONFIG_H

/* Vendored C: keep its warnings out of the app's build log. */
#pragma clang diagnostic ignored "-Weverything"

#define STDC_HEADERS 1
#define HAVE_ERRNO_H 1
#define HAVE_FCNTL_H 1
#define HAVE_INTTYPES_H 1
#define HAVE_STDINT_H 1
#define HAVE_LIMITS_H 1
#define HAVE_STRING_H 1
#define HAVE_UNISTD_H 1

#define LAME_LIBRARY_BUILD 1

/* configure always defines this (as 0 unless --enable-ieeehack); the
   sources only test #ifdef, so the bit-twiddling paths are on either way.
   Both architectures are little-endian IEEE 754. */
#define TAKEHIRO_IEEE754_HACK 0

/* No decoder: HAVE_MPG123 and DECODE_ON_THE_FLY stay undefined. */

#if defined(__x86_64__)
/* Every x86_64 CPU has SSE2: use the intrinsics paths for the FFT and
   quantizer unconditionally (no NASM, no runtime CPU detection). */
# define HAVE_XMMINTRIN_H 1
# define MIN_ARCH_SSE 1
# define USE_FAST_LOG 1
#elif defined(__arm64__) || defined(__aarch64__)
/* Plain C paths, as configure chooses for arm64. */
#else
# error "LAME config.h: unsupported architecture"
#endif

#ifndef HAVE_IEEE754_FLOAT64_T
typedef double ieee754_float64_t;
#endif
#ifndef HAVE_IEEE754_FLOAT32_T
typedef float ieee754_float32_t;
#endif

#endif /* LAME_CONFIG_H */
