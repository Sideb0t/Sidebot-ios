//! The C surface of SideBot's sideloader: what `vendor/sideloader/include/sideloader_ios.h` declares.
//!
//! The protocol is not reimplemented here. `#[path]` pulls the vendored
//! `vendor/minis-sideloader/src/{tunnel,install,fail}.rs` — the same modules the Rust sideloader runs from Open
//! Minis's shell — into this crate, so there is one pair-verify → tunnel → RSD → AFC → installation_proxy
//! implementation, not two that drift apart. This file only parses the arguments, runs the async code on a
//! runtime and copies the answer into the caller's buffer.
//!
//! The buffer contract is the C one: 0 means success and the text in `out` is the answer, any negative value means
//! failure and the text is what to show the user.

use std::ffi::CStr;
use std::net::SocketAddr;
use std::os::raw::{c_char, c_int};
use std::panic::{catch_unwind, AssertUnwindSafe};
use std::path::{Path, PathBuf};
use std::sync::OnceLock;

#[path = "../../../minis-sideloader/src/fail.rs"]
mod fail;
#[path = "../../../minis-sideloader/src/tunnel.rs"]
mod tunnel;
#[path = "../../../minis-sideloader/src/install.rs"]
mod install;
#[path = "../../../minis-sideloader/src/error_text.rs"]
mod error_text;
// Apple ID sign-in, App IDs, certificates, profiles and signing: the vendored isideload crate over the same
// account the shell tool signs in with.
mod apple;
// Pairing this iPhone with itself: the pairable host Settings connects to, kept in the app's own process.
mod pair_host;

/// The console of the shell tool, replaced by stderr: inside an app there is no terminal to draw on, and the C
/// functions are called from Swift where stdout goes nowhere. The lines land in the device log.
mod ui {
    pub fn ok(text: &str) { log("ok", text) }
    pub fn detail(text: &str) { log("detail", text) }
    pub fn status(text: &str) { log("status", text) }
    pub fn activity(text: &str) { log("activity", text) }
    pub fn progress(label: &str, done: u64, total: u64) { log(label, &format!("{done}/{total}")) }
    pub fn percent(label: &str, pct: u64) { log(label, &format!("{pct}%")) }
    pub fn progress_end() {}
    fn log(tag: &str, text: &str) { eprintln!("[sideloader] {tag}: {text}") }
}

/// The Apple calls' runtime, for the live smoke test in `apple.rs`.
pub(crate) fn apple_runtime() -> &'static tokio::runtime::Runtime {
    runtime()
}

fn runtime() -> &'static tokio::runtime::Runtime {
    static RT: OnceLock<tokio::runtime::Runtime> = OnceLock::new();
    RT.get_or_init(|| {
        tokio::runtime::Builder::new_multi_thread()
            .worker_threads(2)
            .enable_all()
            .build()
            .expect("tokio runtime")
    })
}

/// A C string from Swift, as `&str`. Null or non-UTF-8 becomes `None`, never a panic.
unsafe fn text(pointer: *const c_char) -> Option<&'static str> {
    if pointer.is_null() {
        return None;
    }
    CStr::from_ptr(pointer).to_str().ok()
}

fn write_out(out: *mut c_char, out_len: c_int, text: &str) {
    if out.is_null() || out_len <= 0 {
        return;
    }
    let bytes = text.as_bytes();
    let limit = (out_len as usize).saturating_sub(1).min(bytes.len());
    unsafe {
        std::ptr::copy_nonoverlapping(bytes.as_ptr(), out as *mut u8, limit);
        *out.add(limit) = 0;
    }
}

/// `host:port` — an IP literal (what the local-network discovery hands over) or a name to resolve.
async fn parse(endpoint: &str, pairing: &str) -> Result<(SocketAddr, PathBuf), String> {
    let address = match endpoint.parse::<SocketAddr>() {
        Ok(address) => address,
        Err(_) => tokio::net::lookup_host(endpoint)
            .await
            .map_err(|e| format!("'{endpoint}' is not host:port: {e}"))?
            .next()
            .ok_or_else(|| format!("'{endpoint}' did not resolve to an address"))?,
    };
    let path = PathBuf::from(pairing);
    if !path.exists() {
        return Err(format!("no pairing file at {pairing}"));
    }
    Ok((address, path))
}

fn run(out: *mut c_char, out_len: c_int, body: impl FnOnce() -> Result<String, String>) -> c_int {
    match catch_unwind(AssertUnwindSafe(body)) {
        Ok(Ok(text)) => {
            write_out(out, out_len, &text);
            0
        }
        Ok(Err(message)) => {
            write_out(out, out_len, &message);
            -1
        }
        Err(_) => {
            write_out(out, out_len, "the sideloader panicked; see the device log");
            -1
        }
    }
}

fn quote(value: &str) -> String {
    let mut out = String::with_capacity(value.len() + 2);
    out.push('"');
    for ch in value.chars() {
        match ch {
            '"' => out.push_str("\\\""),
            '\\' => out.push_str("\\\\"),
            '\n' => out.push_str("\\n"),
            c if (c as u32) < 0x20 => out.push(' '),
            c => out.push(c),
        }
    }
    out.push('"');
    out
}

/// 0 = this is the real Rust/idevice build (the stub answers 1).
#[no_mangle]
pub extern "C" fn sideloader_backend() -> c_int {
    0
}

/// Probes the device: pair-verify, tunnel, RSD, lockdownd. Writes
/// `{"udid":"…","name":"…","ios":"…","model":"…"}`.
#[no_mangle]
pub extern "C" fn sideloader_check_connection(
    endpoint: *const c_char,
    pairing_file: *const c_char,
    out: *mut c_char,
    out_len: c_int,
) -> c_int {
    run(out, out_len, || {
        let endpoint = unsafe { text(endpoint) }.unwrap_or("");
        let pairing = unsafe { text(pairing_file) }.unwrap_or("");
        runtime().block_on(async {
            let (addr, path) = parse(endpoint, pairing).await?;
            let mut connection = tunnel::open(addr, &path).await.map_err(|e| e.advice)?;
            let info = connection.describe().await.map_err(|e| e.advice)?;
            Ok(format!(
                "{{\"udid\":{},\"name\":{},\"ios\":{},\"model\":{}}}",
                quote(&info.udid),
                quote(&info.name),
                quote(&info.ios_version),
                quote(&info.product_type)
            ))
        })
    })
}

/// Every app on the device, as the JSON array `DeviceApp` decodes.
#[no_mangle]
pub extern "C" fn sideloader_list_apps(
    endpoint: *const c_char,
    pairing_file: *const c_char,
    out: *mut c_char,
    out_len: c_int,
) -> c_int {
    run(out, out_len, || {
        let endpoint = unsafe { text(endpoint) }.unwrap_or("");
        let pairing = unsafe { text(pairing_file) }.unwrap_or("");
        runtime().block_on(async {
            let (addr, path) = parse(endpoint, pairing).await?;
            let mut connection = tunnel::open(addr, &path).await.map_err(|e| e.advice)?;
            let apps = install::list_all_apps(&mut connection).await.map_err(|e| e.advice)?;
            let rows: Vec<String> = apps
                .iter()
                .map(|(bundle, name, system, version)| {
                    format!(
                        "{{\"bundleID\":{},\"name\":{},\"version\":{},\"source\":\"InstallationProxy\",\"system\":{}}}",
                        quote(bundle),
                        quote(name),
                        quote(version),
                        system
                    )
                })
                .collect();
            Ok(format!("[{}]", rows.join(",")))
        })
    })
}

/// Uploads an already signed `.app` directory to /PublicStaging and installs it. Writes `installed <bundle>`.
#[no_mangle]
pub extern "C" fn sideloader_install_app(
    endpoint: *const c_char,
    pairing_file: *const c_char,
    app_dir: *const c_char,
    out: *mut c_char,
    out_len: c_int,
) -> c_int {
    run(out, out_len, || {
        let endpoint = unsafe { text(endpoint) }.unwrap_or("");
        let pairing = unsafe { text(pairing_file) }.unwrap_or("");
        let dir = unsafe { text(app_dir) }.unwrap_or("");
        runtime().block_on(async {
            let (addr, path) = parse(endpoint, pairing).await?;
            let app = Path::new(dir);
            if !app.join("Info.plist").exists() {
                return Err(format!("{dir} is not an .app bundle"));
            }
            let mut connection = tunnel::open(addr, &path).await.map_err(|e| e.advice)?;
            install::install(&mut connection, app).await.map_err(|e| e.advice)
        })
    })
}

// MARK: - Apple ID, App IDs, certificates and signing

/// `{"need":"2fa"|"choice"|"need_revoke"|"","text":…,"options":[…]}` — what
/// Apple is waiting for while a call runs. Always answers, even with nothing
/// pending.
#[no_mangle]
pub extern "C" fn sidebot_apple_pending(out: *mut c_char, out_len: c_int) -> c_int {
    let json = apple::pending_json();
    write_out(out, out_len, &json);
    if json.contains("\"need\":\"\"") {
        1
    } else {
        0
    }
}

/// The app's answer to the pending question: `code:123456`, `sms:<id>`,
/// `voice:<id>`, `devices`, `resend`, `abort`, `revoke:<serial>`.
#[no_mangle]
pub extern "C" fn sidebot_apple_answer(value: *const c_char, out: *mut c_char, out_len: c_int) -> c_int {
    let value = unsafe { text(value) }.unwrap_or("");
    run(out, out_len, || {
        if apple::answer(value) {
            Ok("{\"ok\":true}".to_string())
        } else {
            Err("nothing is waiting for an answer".to_string())
        }
    })
}

/// Signs in to the Apple ID through an Anisette server, asking for the second
/// factor through `sidebot_apple_pending`. Writes the team and, when Apple
/// already holds a certificate for this account's key, that certificate as a
/// `.p12` (base64) with its password.
#[no_mangle]
pub extern "C" fn sidebot_apple_sign_in(
    apple_id: *const c_char,
    password: *const c_char,
    anisette_url: *const c_char,
    storage: *const c_char,
    out: *mut c_char,
    out_len: c_int,
) -> c_int {
    run(out, out_len, || {
        let apple_id = unsafe { text(apple_id) }.unwrap_or("");
        let password = unsafe { text(password) }.unwrap_or("");
        let anisette_url = unsafe { text(anisette_url) }.unwrap_or("");
        let storage = unsafe { text(storage) }.unwrap_or("");
        if storage.is_empty() {
            return Err("no folder for the Apple ID was given".to_string());
        }
        runtime().block_on(apple::sign_in(apple_id, password, anisette_url, Path::new(storage)))
    })
}

/// The saved sign-in for this account: `{"ok":true,"signed_in":…,…}`. No network.
#[no_mangle]
pub extern "C" fn sidebot_apple_state(
    apple_id: *const c_char,
    storage: *const c_char,
    out: *mut c_char,
    out_len: c_int,
) -> c_int {
    let apple_id = unsafe { text(apple_id) }.unwrap_or("");
    let storage = unsafe { text(storage) }.unwrap_or("");
    let json = apple::state(apple_id, Path::new(storage));
    write_out(out, out_len, &json);
    0
}

/// Forgets the saved token and the account's signing key.
#[no_mangle]
pub extern "C" fn sidebot_apple_sign_out(
    apple_id: *const c_char,
    storage: *const c_char,
    out: *mut c_char,
    out_len: c_int,
) -> c_int {
    let apple_id = unsafe { text(apple_id) }.unwrap_or("");
    let storage = unsafe { text(storage) }.unwrap_or("");
    let text = apple::sign_out(Path::new(storage), apple_id);
    write_out(out, out_len, &text);
    0
}

/// The team's App IDs on Apple's developer portal.
#[no_mangle]
pub extern "C" fn sidebot_apple_app_ids(
    apple_id: *const c_char,
    storage: *const c_char,
    out: *mut c_char,
    out_len: c_int,
) -> c_int {
    run(out, out_len, || {
        let apple_id = unsafe { text(apple_id) }.unwrap_or("");
        let storage = unsafe { text(storage) }.unwrap_or("");
        runtime().block_on(apple::app_ids(apple_id, Path::new(storage)))
    })
}

/// The team's iOS development certificates.
#[no_mangle]
pub extern "C" fn sidebot_apple_certificates(
    apple_id: *const c_char,
    storage: *const c_char,
    out: *mut c_char,
    out_len: c_int,
) -> c_int {
    run(out, out_len, || {
        let apple_id = unsafe { text(apple_id) }.unwrap_or("");
        let storage = unsafe { text(storage) }.unwrap_or("");
        runtime().block_on(apple::certificates(apple_id, Path::new(storage)))
    })
}

/// Signs an `.ipa` or an unpacked `.app` for `udid` with the account's own
/// certificate, App ID and profile. Writes the signed bundle's id, name and
/// folder, and the certificate as a `.p12` for the app's own signer.
#[no_mangle]
pub extern "C" fn sidebot_apple_sign(
    apple_id: *const c_char,
    storage: *const c_char,
    app_path: *const c_char,
    udid: *const c_char,
    device_name: *const c_char,
    memory: c_int,
    out: *mut c_char,
    out_len: c_int,
) -> c_int {
    run(out, out_len, || {
        let apple_id = unsafe { text(apple_id) }.unwrap_or("");
        let storage = unsafe { text(storage) }.unwrap_or("");
        let app_path = unsafe { text(app_path) }.unwrap_or("");
        let udid = unsafe { text(udid) }.unwrap_or("");
        let device_name = unsafe { text(device_name) }.unwrap_or("");
        if app_path.is_empty() {
            return Err("no app was given to sign".to_string());
        }
        runtime().block_on(apple::sign(apple_id, Path::new(storage), app_path, udid, device_name, memory != 0))
    })
}

// MARK: - Pairing this iPhone with itself

/// Opens the `_remotepairing-pairable-host._tcp` listener Settings connects to: binds a free port on every
/// interface, and answers with `{"state":"listening","port":N,"identifier":"…","txt":{…}}` so Swift can publish
/// the advertisement that carries it. The pair-setup then runs in the background; `sideloader_pair_status` follows
/// it, and the finished record is written to `directory`.
#[no_mangle]
pub extern "C" fn sideloader_pair_host(
    name: *const c_char,
    model: *const c_char,
    directory: *const c_char,
    out: *mut c_char,
    out_len: c_int,
) -> c_int {
    run(out, out_len, || {
        let name = unsafe { text(name) }.unwrap_or("");
        let model = unsafe { text(model) }.unwrap_or("");
        let directory = unsafe { text(directory) }.unwrap_or("");
        pair_host::start(name, model, directory)
    })
}

/// The run's state: `{"state":"listening|connected|code|paired|failed|stopped","pin":"123 456",
/// "error":"…","file":"…","peer":{"name":…,"model":…},"running":true}`.
#[no_mangle]
pub extern "C" fn sideloader_pair_status(out: *mut c_char, out_len: c_int) -> c_int {
    run(out, out_len, || Ok(pair_host::poll()))
}

/// Stops the listener and the run behind it.
#[no_mangle]
pub extern "C" fn sideloader_pair_stop(out: *mut c_char, out_len: c_int) -> c_int {
    run(out, out_len, || Ok(pair_host::stop()))
}

/// Revokes a development certificate by serial, on the app's explicit answer.
#[no_mangle]
pub extern "C" fn sidebot_apple_revoke(
    apple_id: *const c_char,
    storage: *const c_char,
    serial: *const c_char,
    out: *mut c_char,
    out_len: c_int,
) -> c_int {
    run(out, out_len, || {
        let apple_id = unsafe { text(apple_id) }.unwrap_or("");
        let storage = unsafe { text(storage) }.unwrap_or("");
        let serial = unsafe { text(serial) }.unwrap_or("");
        runtime().block_on(apple::revoke(apple_id, Path::new(storage), serial))
    })
}
