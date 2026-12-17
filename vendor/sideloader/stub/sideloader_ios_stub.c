// The stub of libsideloader_ios.a: same symbols as the Rust build, no protocol inside.
//
// scripts/fetch-sideloader.sh compiles this when the aarch64-apple-ios build of the vendored `idevice` crate is not
// available. The archive name never changes, so the app links either way, and `sideloader_backend()` returning 1 is
// how Settings says the pairing client is not part of this build — instead of the app pretending and failing later.
#include "sideloader_ios.h"

#include <stdio.h>
#include <string.h>

static int stub(char *out, int out_len, const char *what) {
    if (out && out_len > 0) {
        snprintf(out, (size_t) out_len, "the sideloader is not in this build (%s)", what);
    }
    return -2;
}

int sideloader_backend(void) { return 1; }

int sideloader_check_connection(const char *endpoint, const char *pairing_file, char *out, int out_len) {
    (void) endpoint; (void) pairing_file;
    return stub(out, out_len, "check_connection");
}

int sideloader_list_apps(const char *endpoint, const char *pairing_file, char *out, int out_len) {
    (void) endpoint; (void) pairing_file;
    return stub(out, out_len, "list_apps");
}

int sideloader_install_app(const char *endpoint, const char *pairing_file, const char *app_dir,
                           char *out, int out_len) {
    (void) endpoint; (void) pairing_file; (void) app_dir;
    return stub(out, out_len, "install_app");
}

// Pairing this iPhone with itself. The stub says so instead of publishing an entry nothing answers behind.
int sideloader_pair_host(const char *name, const char *model, const char *directory,
                         char *out, int out_len) {
    (void) name; (void) model; (void) directory;
    return stub(out, out_len, "pair_host");
}

int sideloader_pair_status(char *out, int out_len) {
    return stub(out, out_len, "pair_status");
}

int sideloader_pair_stop(char *out, int out_len) {
    return stub(out, out_len, "pair_stop");
}
