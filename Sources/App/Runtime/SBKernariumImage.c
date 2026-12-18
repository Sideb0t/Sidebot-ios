#include "SBKernariumImage.h"

#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <unistd.h>
#include <zlib.h>

#define SB_BLOCK 512
#define SB_CHUNK (1024 * 1024)
/* Every entry name and every long name the archive may carry: generous, and refuses a runaway header. */
#define SB_NAME_MAX 4096
#define SB_LONGNAME_MAX 8192

typedef struct {
    gzFile gz;
    uint64_t total;      /* uncompressed size from the gzip trailer, 0 when unknown */
    uint64_t done;       /* uncompressed bytes consumed so far */
    uint64_t lastDone;   /* where the last report of an unknown size was made */
    double reported;     /* last fraction handed to the caller */
    sb_image_progress progress;
    void *context;
} sb_reader;

static void sb_report(sb_reader *reader)
{
    if (!reader->progress) { return; }
    double fraction = -1.0;
    if (reader->total > 0) {
        fraction = (double)reader->done / (double)reader->total;
        if (fraction > 1.0) { fraction = 1.0; }
        /* One callback per percent, so a 1.1 GB expansion does not cross into the caller a million times. */
        if (fraction - reader->reported < 0.01) { return; }
    } else {
        /* The size is not known: say so, every 8 MiB of output. */
        if (reader->done - reader->lastDone < (8u * SB_CHUNK)) { return; }
        reader->lastDone = reader->done;
    }
    reader->reported = fraction;
    reader->progress(fraction, reader->context);
}

/* Reads exactly `length` bytes; returns 0 at a clean end of stream, 1 with the bytes, -2 when the stream is short. */
static int sb_read_exact(sb_reader *reader, void *buffer, size_t length)
{
    unsigned char *out = (unsigned char *)buffer;
    size_t got = 0;
    while (got < length) {
        int want = (int)((length - got) > (size_t)0x40000000 ? 0x40000000 : (length - got));
        int n = gzread(reader->gz, out + got, (unsigned int)want);
        if (n == 0) {
            if (got == 0) { return 0; }
            return -2;
        }
        if (n < 0) { return -2; }
        got += (size_t)n;
        reader->done += (uint64_t)n;
    }
    sb_report(reader);
    return 1;
}

/* Consumes `length` bytes of the stream through `scratch` (the caller's heap buffer). The buffer must never be
 * a local array: sb_untar_gz runs on a GCD worker thread, whose stack is 512 KiB, and a 1 MiB local buffer there
 * crashes the app on the first skipped entry. */
static int sb_skip(sb_reader *reader, void *scratch, size_t capacity, uint64_t length)
{
    unsigned char *buffer = (unsigned char *)scratch;
    if (length == 0) { return 0; }
    if (!buffer || capacity == 0) { return -3; }
    while (length > 0) {
        size_t step = length > (uint64_t)capacity ? capacity : (size_t)length;
        int status = sb_read_exact(reader, buffer, step);
        if (status <= 0) { return status == 0 ? -5 : status; }
        length -= step;
    }
    return 0;
}

static void sb_error(char *error, size_t length, const char *text)
{
    if (!error || length == 0) { return; }
    snprintf(error, length, "%s", text);
}

/* mkdir -p for the directory part of `path`, which is under `destination`. */
static int sb_make_parents(const char *path)
{
    size_t length = strlen(path);
    if (length >= (size_t)SB_NAME_MAX * 2) { return -4; }
    char *buffer = malloc(length + 1);
    if (!buffer) { return -3; }
    memcpy(buffer, path, length + 1);
    int result = 0;
    for (size_t index = 1; index < length; index++) {
        if (buffer[index] != '/') { continue; }
        buffer[index] = '\0';
        if (mkdir(buffer, 0755) != 0 && errno != EEXIST) { result = errno == ENOSPC ? -6 : -3; break; }
        buffer[index] = '/';
    }
    free(buffer);
    return result;
}

static int sb_octal(const unsigned char *field, size_t length, uint64_t *value)
{
    uint64_t result = 0;
    size_t index = 0;
    /* GNU base-256 for sizes above the octal range: the high bit of the first byte is set. */
    if (length > 0 && (field[0] & 0x80) != 0) {
        for (index = 1; index < length; index++) {
            result = (result << 8) | (uint64_t)field[index];
        }
        *value = result;
        return 0;
    }
    for (index = 0; index < length; index++) {
        unsigned char c = field[index];
        if (c == 0 || c == ' ') { break; }
        if (c < '0' || c > '7') { break; }
        result = (result << 3) | (uint64_t)(c - '0');
    }
    *value = result;
    return 0;
}

static int sb_has_escape(const char *name)
{
    if (name[0] == '/') { return 1; }
    const char *cursor = name;
    while (*cursor) {
        const char *slash = strchr(cursor, '/');
        size_t length = slash ? (size_t)(slash - cursor) : strlen(cursor);
        if (length == 2 && cursor[0] == '.' && cursor[1] == '.') { return 1; }
        if (!slash) { break; }
        cursor = slash + 1;
    }
    return 0;
}

/* Copies `length` bytes of a tar string field, which may be NUL terminated early. */
static void sb_field(char *out, size_t capacity, const unsigned char *field, size_t length)
{
    size_t index = 0;
    while (index < length && index + 1 < capacity && field[index] != '\0') {
        out[index] = (char)field[index];
        index++;
    }
    out[index] = '\0';
}

/* The path from a PAX extended header body ("<len> key=value\n..."), or "" when there is none. */
static void sb_pax_path(char *out, size_t capacity, const char *body, size_t length)
{
    out[0] = '\0';
    size_t index = 0;
    while (index < length) {
        /* Each record is "<decimal length> <key>=<value>\n"; the length counts the whole record. */
        size_t start = index;
        size_t recordLength = 0;
        while (index < length && body[index] >= '0' && body[index] <= '9') {
            recordLength = recordLength * 10 + (size_t)(body[index] - '0');
            index++;
        }
        if (index >= length || body[index] != ' ' || recordLength == 0) { return; }
        if (start + recordLength > length) { return; }
        const char *record = body + index + 1;
        size_t recordBody = recordLength - (index + 1 - start) - 1; /* without the trailing newline */
        if (recordBody >= 5 && strncmp(record, "path=", 5) == 0) {
            size_t copy = recordBody - 5;
            if (copy >= capacity) { copy = capacity - 1; }
            memcpy(out, record + 5, copy);
            out[copy] = '\0';
        }
        index = start + recordLength;
    }
}

static uint64_t sb_gzip_size(const char *source)
{
    FILE *file = fopen(source, "rb");
    if (!file) { return 0; }
    uint64_t size = 0;
    if (fseek(file, -4, SEEK_END) == 0) {
        unsigned char tail[4];
        if (fread(tail, 1, 4, file) == 4) {
            size = (uint64_t)tail[0] | ((uint64_t)tail[1] << 8) | ((uint64_t)tail[2] << 16) |
                   ((uint64_t)tail[3] << 24);
        }
    }
    fclose(file);
    return size;
}

int sb_untar_gz(const char *source,
                const char *destination,
                sb_image_progress progress,
                void *context,
                char *error,
                size_t error_len)
{
    if (!source || !destination) {
        sb_error(error, error_len, "no source or destination");
        return -1;
    }
    sb_reader reader;
    memset(&reader, 0, sizeof(reader));
    reader.total = sb_gzip_size(source);
    reader.reported = -1.0;
    reader.progress = progress;
    reader.context = context;
    reader.gz = gzopen(source, "rb");
    if (!reader.gz) {
        sb_error(error, error_len, "the archive could not be opened");
        return -1;
    }
    /* A larger window costs nothing here and saves inflate calls on a 1 GB member. */
    gzbuffer(reader.gz, 1 << 20);

    int result = 0;
    /* Every per-entry buffer lives on the heap: sb_untar_gz runs on a GCD worker thread, whose stack is 512 KiB,
     * and a release image carries thousands of entries with names up to a few kilobytes each. */
    char *destinationPath = calloc(SB_NAME_MAX * 2, 1);
    char *longName = calloc(SB_LONGNAME_MAX, 1);
    char *paxName = calloc(SB_LONGNAME_MAX, 1);
    char *name = calloc(SB_NAME_MAX, 1);
    char *path = calloc(SB_NAME_MAX, 1);
    char *target = calloc(SB_NAME_MAX * 2, 1);
    char *body = malloc(SB_CHUNK);
    if (!destinationPath || !longName || !paxName || !name || !path || !target || !body) {
        sb_error(error, error_len, "out of memory");
        result = -3;
        goto cleanup;
    }

    size_t destinationLength = strlen(destination);
    if (destinationLength == 0 || destinationLength + 2 >= (size_t)SB_NAME_MAX * 2) {
        sb_error(error, error_len, "the destination path is unusable");
        result = -4;
        goto cleanup;
    }
    memcpy(destinationPath, destination, destinationLength);
    while (destinationLength > 1 && destinationPath[destinationLength - 1] == '/') { destinationLength--; }
    destinationPath[destinationLength] = '\0';
    longName[0] = '\0';
    paxName[0] = '\0';

    unsigned char header[SB_BLOCK];

    for (;;) {
        int status = sb_read_exact(&reader, header, SB_BLOCK);
        if (status == 0) { break; }  /* the end of the archive */
        if (status < 0) {
            sb_error(error, error_len, "the archive ends inside a tar header");
            result = -5;
            break;
        }
        /* An empty block is the end of the archive; tar pads to two of them and then to a record. */
        int blank = 1;
        for (int index = 0; index < SB_BLOCK; index++) {
            if (header[index] != 0) { blank = 0; break; }
        }
        if (blank) { break; }

        char prefix[256];
        sb_field(name, SB_NAME_MAX, header, 100);
        sb_field(prefix, sizeof(prefix), header + 345, 155);
        unsigned char type = header[156];
        uint64_t size = 0;
        sb_octal(header + 124, 12, &size);

        path[0] = '\0';
        /* GNU long name, then a PAX record: both apply to the entry that follows. */
        if (type == 'L' || type == 'K' || type == 'x' || type == 'g') {
            if (size < (uint64_t)SB_LONGNAME_MAX) {
                size_t want = (size_t)size;
                int status = sb_read_exact(&reader, body, want);
                if (status <= 0) {
                    sb_error(error, error_len, "the archive ends inside an extended header");
                    result = -5;
                    break;
                }
                body[want] = '\0';
                if (type == 'L') {
                    memcpy(longName, body, want + 1);
                } else if (type == 'x') {
                    sb_pax_path(paxName, SB_LONGNAME_MAX, body, want);
                }
                /* Padding to the next block. */
                size_t padding = (SB_BLOCK - (want % SB_BLOCK)) % SB_BLOCK;
                if (padding > 0) { sb_skip(&reader, body, SB_CHUNK, padding); }
            } else {
                sb_error(error, error_len, "an extended header is too large");
                result = -5;
                break;
            }
            continue;
        }

        if (paxName[0] != '\0') {
            snprintf(path, SB_NAME_MAX, "%s", paxName);
        } else if (longName[0] != '\0') {
            snprintf(path, SB_NAME_MAX, "%s", longName);
        } else if (prefix[0] != '\0') {
            snprintf(path, SB_NAME_MAX, "%s/%s", prefix, name);
        } else {
            snprintf(path, SB_NAME_MAX, "%s", name);
        }
        longName[0] = '\0';
        paxName[0] = '\0';

        if (sb_has_escape(path)) {
            sb_error(error, error_len, "the archive holds a path that escapes the destination");
            result = -4;
            break;
        }

        int written = snprintf(target, (size_t)SB_NAME_MAX * 2, "%s/%s", destinationPath, path);
        if (written <= 0 || (size_t)written >= (size_t)SB_NAME_MAX * 2) {
            sb_error(error, error_len, "a path in the archive is too long");
            result = -4;
            break;
        }
        size_t targetLength = strlen(target);
        while (targetLength > 1 && target[targetLength - 1] == '/') { target[--targetLength] = '\0'; }

        int wanted = type == '5' || (type == '0' || type == 0) ? 1 : 0;
        if (!wanted) {
            /* Links, devices, FIFOs: the release carries none, and the stream still has to be consumed. */
            if (size > 0) {
                int status = sb_skip(&reader, body, SB_CHUNK, size);
                if (status != 0) {
                    sb_error(error, error_len, "the archive ends inside an entry");
                    result = -5;
                    break;
                }
                size_t padding = (SB_BLOCK - (size % SB_BLOCK)) % SB_BLOCK;
                if (padding > 0) { sb_skip(&reader, body, SB_CHUNK, padding); }
            }
            continue;
        }

        if (type == '5') {
            int made = sb_make_parents(target);
            if (made == 0 && mkdir(target, 0755) != 0 && errno != EEXIST) {
                sb_error(error, error_len, errno == ENOSPC ? "no space left on the device"
                                                           : "a directory could not be created");
                result = errno == ENOSPC ? -6 : -3;
                break;
            }
            if (made != 0) {
                sb_error(error, error_len, made == -4 ? "a path in the archive is too long"
                                                      : "a directory could not be created");
                result = made;
                break;
            }
            if (size > 0) { sb_skip(&reader, body, SB_CHUNK, size); }
            size_t padding = (SB_BLOCK - (size % SB_BLOCK)) % SB_BLOCK;
            if (padding > 0) { sb_skip(&reader, body, SB_CHUNK, padding); }
            continue;
        }

        int made = sb_make_parents(target);
        if (made != 0) {
            sb_error(error, error_len, made == -4 ? "a path in the archive is too long"
                                                  : "a directory could not be created");
            result = made;
            break;
        }
        int handle = open(target, O_WRONLY | O_CREAT | O_TRUNC, 0644);
        if (handle < 0) {
            sb_error(error, error_len, errno == ENOSPC ? "no space left on the device"
                                                       : "a file could not be created");
            result = errno == ENOSPC ? -6 : -3;
            break;
        }
        uint64_t remaining = size;
        int failed = 0;
        while (remaining > 0) {
            size_t step = remaining > (uint64_t)SB_CHUNK ? (size_t)SB_CHUNK : (size_t)remaining;
            int status = sb_read_exact(&reader, body, step);
            if (status <= 0) {
                sb_error(error, error_len, "the archive ends inside a file");
                result = -5;
                failed = 1;
                break;
            }
            size_t offset = 0;
            while (offset < step) {
                ssize_t put = write(handle, body + offset, step - offset);
                if (put <= 0) {
                    if (errno == EINTR) { continue; }
                    sb_error(error, error_len, errno == ENOSPC ? "no space left on the device"
                                                               : "a file could not be written");
                    result = errno == ENOSPC ? -6 : -3;
                    failed = 1;
                    break;
                }
                offset += (size_t)put;
            }
            if (failed) { break; }
            remaining -= step;
        }
        close(handle);
        if (failed) { break; }
        size_t padding = (SB_BLOCK - (size % SB_BLOCK)) % SB_BLOCK;
        if (padding > 0) {
            int status = sb_skip(&reader, body, SB_CHUNK, padding);
            if (status != 0 && result == 0) {
                sb_error(error, error_len, "the archive ends inside an entry");
                result = -5;
                break;
            }
        }
    }

cleanup:
    free(destinationPath);
    free(longName);
    free(paxName);
    free(name);
    free(path);
    free(target);
    free(body);
    gzclose(reader.gz);
    if (result == 0 && reader.progress) { reader.progress(1.0, reader.context); }
    return result;
}
