// SideBot's own sideloader, in-process: the C surface of libsideloader_ios.a.
//
// It exists so SideBot.ipa can reach lockdownd → RemotePairing → RSD → InstallationProxy on its own iPhone from
// inside the app, instead of needing LocalDevVPN to send 10.7.0.1 back to the phone. The implementation is the
// vendored `idevice` crate (Rust, MIT) that the sideloader in /workspace/builds/minis-sideloader already uses;
// scripts/fetch-sideloader.sh builds it for aarch64-apple-ios and links it into the app.
//
// Every function is C so the library can be produced and replaced without touching Swift. A return value of 0 is
// success, a negative value is a failure whose text has been written into the caller's buffer.
#ifndef SIDEBOT_SIDELOADER_IOS_H
#define SIDEBOT_SIDELOADER_IOS_H

#include <stdbool.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/// Which build of the library this is: 0 = the real Rust/idevice build, 1 = the C stub (the app then says the
/// pairing client is not in this build), 2 = not linked at all.
int sideloader_backend(void);

/// Probes the device: pair-verify with `pairing_file`, open the RemotePairing tunnel, read the RSD handshake and
/// ask lockdownd for the device identity. Writes JSON
/// `{"udid":"…","name":"…","ios":"…","model":"…"}` into `out` on success.
///
/// `endpoint` is `host:port` — the RPPairing listener (port 49152) on the phone's Wi-Fi address (`en0`), on
/// `[::ffff:127.0.0.1]`, or wherever `LocalNetworkDiscovery` saw `_remotepairing._tcp`.
int sideloader_check_connection(const char *endpoint, const char *pairing_file, char *out, int out_len);

/// The apps installed on the device, as the JSON array `DeviceApp` decodes:
/// `[{"bundleID":"…","name":"…","version":"…","build":"…","source":"InstallationProxy"}]`.
int sideloader_list_apps(const char *endpoint, const char *pairing_file, char *out, int out_len);

/// Uploads an already-unpacked and signed `.app` directory to /PublicStaging over AFC and installs it with
/// installation_proxy (unpacking the .ipa and signing it is Swift's job: ZIPFoundation and ZSign are already in
/// the app). Writes a one-line human result ("installed com.example.app") into `out`.
int sideloader_install_app(const char *endpoint, const char *pairing_file, const char *app_dir,
                           char *out, int out_len);

#ifdef __cplusplus
}
#endif

#endif
