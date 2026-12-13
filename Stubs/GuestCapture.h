// SideBot stub for the appwright-only hook set baked into the vendored LiveContainer (see
// vendor/LiveContainer/PATCHES.md, P-09). This build does not capture guest crashes, so the hook is inert.
#ifndef SIDEBOT_GUEST_CAPTURE_H
#define SIDEBOT_GUEST_CAPTURE_H

#define OSW_CAPTURE_MAX_FRAMES 64

int osw_capture_install(const char *dir);
void osw_capture_record_exception(const char *name, const char *reason, const char *const *frames, int frame_count);

#endif
