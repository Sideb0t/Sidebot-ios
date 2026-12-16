// Streaming .tar.gz expander for the Android release image.
//
// The LineageOS release is one 1.1 GB .tar.gz and its `guest/system.img` alone is 1.1 GB, so neither the archive
// nor the expanded data may be held in memory: this walks the gzip stream, parses tar headers as they come and
// writes each entry straight to disk. zlib ships with iOS; the tar side is here so the Swift code stays small.
#ifndef SIDEBOT_KERNARIUM_IMAGE_H
#define SIDEBOT_KERNARIUM_IMAGE_H

#include <stddef.h>
#include <stdint.h>

/// Progress: `fraction` is 0…1 of the uncompressed bytes (negative when the size is not known), `context` is the
/// caller's pointer. Called from the thread that runs `sb_untar_gz`.
typedef void (*sb_image_progress)(double fraction, void *context);

/// Expands `source` (a .tar.gz) into `destination`, creating directories and writing regular files.
///
/// Only regular files and directories are written; links, devices and anything else the release does not need are
/// skipped, and their data is consumed so the stream stays aligned. A name that is absolute or walks out of
/// `destination` with `..` is refused.
///
/// Returns 0 on success. On failure returns a negative code and, when `error` is not NULL, a message in it:
///   -1 the archive could not be opened, -2 the gzip stream is broken, -3 a file could not be written,
///   -4 the archive holds a path that escapes `destination`, -5 the tar stream is malformed,
///   -6 no space left on the device.
int sb_untar_gz(const char *source,
                const char *destination,
                sb_image_progress progress,
                void *context,
                char *error,
                size_t error_len);

#endif /* SIDEBOT_KERNARIUM_IMAGE_H */
