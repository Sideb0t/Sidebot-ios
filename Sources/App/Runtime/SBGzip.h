// gzip/zlib helpers for the .deb and .zip readers. zlib ships with iOS; this C shim keeps the Swift side free of
// a module map and of hand-rolled inflate state.
#ifndef SIDEBOT_GZIP_H
#define SIDEBOT_GZIP_H

#include <stddef.h>
#include <stdint.h>

/// Inflates a gzip or zlib stream into a newly allocated buffer. Returns 0 on success and fills `out`/`out_len`;
/// the caller frees `*out` with `free()`. Returns a negative zlib code on failure and leaves `*out` NULL.
int sb_gunzip(const void *src, size_t src_len, void **out, size_t *out_len);

/// Deflates a buffer as a gzip stream. Same ownership rules as `sb_gunzip`.
int sb_gzip(const void *src, size_t src_len, void **out, size_t *out_len);

#endif /* SIDEBOT_GZIP_H */
