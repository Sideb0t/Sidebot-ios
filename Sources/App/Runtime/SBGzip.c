#include "SBGzip.h"

#include <stdlib.h>
#include <string.h>
#include <zlib.h>

int sb_gunzip(const void *src, size_t src_len, void **out, size_t *out_len) {
    if (!src || src_len == 0 || !out || !out_len) { return -1; }
    *out = NULL;
    *out_len = 0;

    z_stream stream;
    memset(&stream, 0, sizeof(stream));
    // 15 + 32: accept both gzip and zlib headers.
    if (inflateInit2(&stream, 15 + 32) != Z_OK) { return -2; }

    stream.next_in = (Bytef *)src;
    stream.avail_in = (uInt)src_len;

    size_t capacity = src_len * 4 + 4096;
    if (capacity < 65536) { capacity = 65536; }
    Bytef *buffer = (Bytef *)malloc(capacity);
    if (!buffer) { inflateEnd(&stream); return -3; }

    int status = Z_OK;
    for (;;) {
        if (stream.total_out >= capacity) {
            size_t grown = capacity * 2;
            Bytef *bigger = (Bytef *)realloc(buffer, grown);
            if (!bigger) { free(buffer); inflateEnd(&stream); return -4; }
            buffer = bigger;
            capacity = grown;
        }
        stream.next_out = buffer + stream.total_out;
        stream.avail_out = (uInt)(capacity - stream.total_out);

        status = inflate(&stream, Z_NO_FLUSH);
        if (status == Z_STREAM_END) { break; }
        if (status != Z_OK) {
            free(buffer);
            inflateEnd(&stream);
            return -5;
        }
        if (stream.avail_in == 0 && stream.avail_out > 0) {
            // No progress and no input: the stream is truncated.
            free(buffer);
            inflateEnd(&stream);
            return -6;
        }
    }

    size_t produced = stream.total_out;
    inflateEnd(&stream);

    Bytef *trimmed = (Bytef *)realloc(buffer, produced ? produced : 1);
    *out = trimmed ? (void *)trimmed : (void *)buffer;
    *out_len = produced;
    return 0;
}

int sb_gzip(const void *src, size_t src_len, void **out, size_t *out_len) {
    if (!src || !out || !out_len) { return -1; }
    *out = NULL;
    *out_len = 0;

    z_stream stream;
    memset(&stream, 0, sizeof(stream));
    if (deflateInit2(&stream, Z_DEFAULT_COMPRESSION, Z_DEFLATED, 15 + 16, 8, Z_DEFAULT_STRATEGY) != Z_OK) {
        return -2;
    }

    uLong bound = deflateBound(&stream, (uLong)src_len);
    Bytef *buffer = (Bytef *)malloc(bound);
    if (!buffer) { deflateEnd(&stream); return -3; }

    stream.next_in = (Bytef *)src;
    stream.avail_in = (uInt)src_len;
    stream.next_out = buffer;
    stream.avail_out = (uInt)bound;

    int status = deflate(&stream, Z_FINISH);
    size_t produced = stream.total_out;
    deflateEnd(&stream);
    if (status != Z_STREAM_END) {
        free(buffer);
        return -4;
    }
    *out = buffer;
    *out_len = produced;
    return 0;
}
