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

// ---- Apple ID, the developer portal and signing ----
//
// The same vendored isideload the shell sideloader signs in with: GrandSlam and its second factor through an
// Anisette server, the team's App IDs, its certificates and profiles, and the signature that carries them. The
// sign-in is kept in `storage` (the app's own folder), so later calls reuse Apple's developer token instead of
// signing in — and asking for a code — again.
//
// A call that needs the person in front of the app publishes what it is waiting for as JSON and blocks until
// `sidebot_apple_answer` hands it over:
//   {"need":"2fa"|"choice"|"need_revoke"|"","text":"…","options":[{"value":"…","label":"…"}]}
// `value` is `code:<6 digits>`, `sms:<id>`, `voice:<id>`, `devices`, `resend`, `abort`, or `revoke:<serial>`.

/// The question a running call is waiting on. Always writes the JSON; 0 when something is pending, 1 when
/// `need` is empty.
int sidebot_apple_pending(char *out, int out_len);

/// Hands the app's answer to the call that is waiting for it.
int sidebot_apple_answer(const char *value, char *out, int out_len);

/// Signs in through `anisette_url` (empty = the built-in list). Writes
/// `{"ok":true,"apple_id":…,"team":…,"team_id":…,"expires":…}` and, when Apple already holds a certificate
/// for this account's key, `"p12"` (base64) and `"p12_password"` for the app's own signer.
int sidebot_apple_sign_in(const char *apple_id, const char *password, const char *anisette_url,
                          const char *storage, char *out, int out_len);

/// The saved sign-in, from disk only: `{"ok":true,"signed_in":…,"expired":…,"apple_id":…,"team":…,…}`.
int sidebot_apple_state(const char *apple_id, const char *storage, char *out, int out_len);

/// Forgets the account's token and signing key. Writes a one-line result.
int sidebot_apple_sign_out(const char *apple_id, const char *storage, char *out, int out_len);

/// The team's App IDs: `{"ok":true,"team":…,"items":[{"id":…,"bundle":…,"name":…,"expires":…,"mem":…}]}`.
int sidebot_apple_app_ids(const char *apple_id, const char *storage, char *out, int out_len);

/// The team's iOS certificates: `{"ok":true,"items":[{"serial":…,"name":…,"machine":…,"expires":…}]}`.
int sidebot_apple_certificates(const char *apple_id, const char *storage, char *out, int out_len);

/// Signs an `.ipa` or an unpacked `.app` for `udid` (empty = no device registration) with the account's own
/// certificate, App ID and provisioning profile. Writes the signed bundle's folder and identity, plus the
/// certificate as a `.p12` for ZSign.
int sidebot_apple_sign(const char *apple_id, const char *storage, const char *app_path, const char *udid,
                       const char *device_name, int memory, char *out, int out_len);

/// Revokes a development certificate by serial.
int sidebot_apple_revoke(const char *apple_id, const char *storage, const char *serial, char *out, int out_len);

// ---- Pairing this iPhone with itself (the pairable host) ----
//
// iOS lists a host in Settings › Privacy & Security › Developer Mode › "Pair with …" when an
// `_remotepairing-pairable-host._tcp` service advertises it. An app cannot send that multicast itself, so the
// advertisement is Swift's `NetService`; the listener and the SRP pair-setup are here, in the same `PairableHost`
// the shell sideloader's `pair` command uses.

/// Binds a listener for Settings on every interface (0.0.0.0, a free port) and starts the pair-setup in the
/// background. Writes JSON — `{"ok":true,"state":"listening","port":N,"identifier":"…","txt":{…}}` — so Swift
/// can publish the advertisement that carries the port and the TXT records, and follow the run with
/// `sideloader_pair_status`. The finished record is written to `directory` as
/// `ALTPairingFile.mobiledevicepairing`.
int sideloader_pair_host(const char *name, const char *model, const char *directory,
                         char *out, int out_len);

/// The run's state: `{"state":"listening|connected|code|paired|failed|stopped","pin":"123 456","error":"…",\n/// "file":"…","peer":{"name":…,"model":…},"running":true}`. The six digits are the code Settings asks for.
int sideloader_pair_status(char *out, int out_len);

/// Stops the listener and the run behind it.
int sideloader_pair_stop(char *out, int out_len);

#ifdef __cplusplus
}
#endif

#endif
