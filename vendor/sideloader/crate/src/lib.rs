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
