// SideBot stubs (not upstream). The vendored LCBootstrap.m carries appwright's crash-capture, screenshot,
// diagnostics, agent-driving and guest-notification hooks; this host does not use those features, so every
// entry point is an inert no-op that keeps the vendored file unchanged and the framework linkable.
#include "GuestCapture.h"
#include "GuestDiag.h"
#include "GuestAct.h"
#include "GuestNotify.h"
#include "GuestShot.h"

int osw_capture_install(const char *dir) {
    (void)dir;
    return 0;
}

void osw_capture_record_exception(const char *name, const char *reason, const char *const *frames, int frame_count) {
    (void)name;
    (void)reason;
    (void)frames;
    (void)frame_count;
}

void osw_shot_schedule(const char *dir, double delaySeconds) {
    (void)dir;
    (void)delaySeconds;
}

void osw_shot_listen(const char *dir, const char *runId) {
    (void)dir;
    (void)runId;
}

void osw_shot_now(const char *token) {
    (void)token;
}

void osw_diag_start(const char *dir) {
    (void)dir;
}

void osw_diag_stop(void) {}

void osw_act_enable_accessibility(void) {}

void osw_notify_install(const char *dir, const char *runId) {
    (void)dir;
    (void)runId;
}
