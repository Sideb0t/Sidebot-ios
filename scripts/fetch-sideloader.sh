#!/usr/bin/env bash
# Builds libsideloader_ios.a — the C surface in vendor/sideloader/include/sideloader_ios.h — for iOS arm64.
#
# The implementation is the vendored `idevice` crate that the Rust sideloader in
# /workspace/builds/minis-sideloader already drives (MIT): pair-verify with the pairing file, the RemotePairing
# tunnel, RSD, lockdownd, AFC and installation_proxy. With it inside the app, SideBot.ipa reaches its own iPhone
# without LocalDevVPN sending 10.7.0.1 back to the loopback address.
#
# The link must never depend on the Rust build succeeding, so the script always leaves an archive at
# vendor/sideloader/libs/libsideloader_ios.a: the real one when asked for and buildable, otherwise the C stub in
# vendor/sideloader/stub. sideloader_backend() reports which, and the app says "the pairing client is not part of
# this build" instead of failing at the wrong moment.
#
# usage: scripts/fetch-sideloader.sh
#   SIDELOADER_RUST=1   try the real build (needs cargo + `rustup target add aarch64-apple-ios`); default is the stub
#   SIDELOADER_SRC=…    the crate with vendor/idevice (default /workspace/builds/minis-sideloader)
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd)
OUT="$ROOT/vendor/sideloader"
LIBS="$OUT/libs"
SRC="${SIDELOADER_SRC:-/workspace/builds/minis-sideloader}"
WORK="$ROOT/build/sideloader-ios"

mkdir -p "$LIBS" "$OUT/include" "$OUT/stub" "$WORK"
[ -f "$OUT/include/sideloader_ios.h" ] || { echo "vendor/sideloader/include/sideloader_ios.h is missing" >&2; exit 1; }

build_stub() {
  echo "== sideloader: C stub =="
  local sdk
  sdk=$(xcrun --sdk iphoneos --show-sdk-path)
  if ! xcrun --sdk iphoneos clang -arch arm64 -miphoneos-version-min=17.0 -isysroot "$sdk" \
        -I"$OUT/include" -O2 -c "$OUT/stub/sideloader_ios_stub.c" -o "$WORK/stub.o" 2>"$WORK/stub-build.log"; then
    echo "the stub did not compile; see $WORK/stub-build.log" >&2
    cat "$WORK/stub-build.log" >&2 || true
    return 1
  fi
  rm -f "$LIBS/libsideloader_ios.a"
  ar rcs "$LIBS/libsideloader_ios.a" "$WORK/stub.o"
  printf 'sideloader: stub (%s)\n' "$(date -u +%FT%TZ)" > "$OUT/STATUS"
  return 0
}

# The Rust build. The tunnel and install steps are reused verbatim from the sideloader crate: `#[path]` pulls the
# modules in, so there is one implementation of pair-verify → tunnel → RSD → AFC → install, not two that drift apart.
build_real() {
  echo "== sideloader: Rust + vendored idevice for aarch64-apple-ios =="
  command -v cargo >/dev/null 2>&1 || { echo "cargo is not installed"; return 1; }
  rustup target list --installed 2>/dev/null | grep -qx aarch64-apple-ios ||
    rustup target add aarch64-apple-ios >/dev/null 2>&1 || { echo "no aarch64-apple-ios target"; return 1; }
  [ -d "$SRC/vendor/idevice" ] || { echo "no vendored idevice at $SRC/vendor/idevice"; return 1; }

  rm -rf "$WORK/crate"
  mkdir -p "$WORK/crate/src"

  cat > "$WORK/crate/Cargo.toml" <<TOML
[package]
name = "sideloader_ios"
version = "0.1.0"
edition = "2021"
publish = false

[lib]
name = "sideloader_ios"
crate-type = ["staticlib"]
path = "src/lib.rs"

[workspace]

[dependencies]
idevice = { path = "$SRC/vendor/idevice", default-features = false, features = [
  "aws-lc", "remote_pairing", "tunnel_tcp_stack", "rsd", "xpc", "tcp", "afc", "installation_proxy",
] }
tokio = { version = "1", features = ["rt-multi-thread", "macros", "time", "net"] }
TOML

  cat > "$WORK/crate/src/lib.rs" <<'RUST'
//! The C surface of the sideloader: what vendor/sideloader/include/sideloader_ios.h declares.
//!
//! The protocol lives in the sideloader crate's own modules (`tunnel`, `install`); this file only parses the
//! arguments, runs the async code on a runtime and copies the answer into the caller's buffer.

use std::ffi::CStr;
use std::net::SocketAddr;
use std::os::raw::{c_char, c_int};
use std::path::{Path, PathBuf};
use std::sync::OnceLock;

#[path = "__SRC__/src/fail.rs"]
mod fail;
#[path = "__SRC__/src/tunnel.rs"]
mod tunnel;
#[path = "__SRC__/src/install.rs"]
mod install;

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
    RT.get_or_init(|| tokio::runtime::Builder::new_multi_thread().enable_all().build().expect("runtime"))
}

unsafe fn text<'a>(pointer: *const c_char) -> Option<&'a str> {
    if pointer.is_null() { return None; }
    CStr::from_ptr(pointer).to_str().ok()
}

fn write_out(out: *mut c_char, out_len: c_int, text: &str) {
    if out.is_null() || out_len <= 0 { return; }
    let bytes = text.as_bytes();
    let limit = (out_len as usize).saturating_sub(1).min(bytes.len());
    unsafe {
        std::ptr::copy_nonoverlapping(bytes.as_ptr(), out as *mut u8, limit);
        *out.add(limit) = 0;
    }
}

fn parse(endpoint: &str, pairing: &str) -> Result<(SocketAddr, PathBuf), String> {
    let address: SocketAddr = endpoint.parse().map_err(|_| format!("'{endpoint}' is not host:port"))?;
    let path = PathBuf::from(pairing);
    if !path.exists() { return Err(format!("no pairing file at {pairing}")); }
    Ok((address, path))
}

fn run(out: *mut c_char, out_len: c_int, body: impl FnOnce() -> Result<String, String>) -> c_int {
    match body() {
        Ok(text) => { write_out(out, out_len, &text); 0 }
        Err(message) => { write_out(out, out_len, &message); -1 }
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

#[no_mangle]
pub extern "C" fn sideloader_backend() -> c_int { 0 }

#[no_mangle]
pub extern "C" fn sideloader_check_connection(endpoint: *const c_char, pairing_file: *const c_char,
                                              out: *mut c_char, out_len: c_int) -> c_int {
    run(out, out_len, || {
        let endpoint = unsafe { text(endpoint) }.unwrap_or("");
        let pairing = unsafe { text(pairing_file) }.unwrap_or("");
        runtime().block_on(async {
            let (addr, path) = parse(endpoint, pairing)?;
            let mut connection = tunnel::open(addr, &path).await.map_err(|e| e.advice)?;
            let info = connection.describe().await.map_err(|e| e.advice)?;
            Ok(format!("{{\"udid\":{},\"name\":{},\"ios\":{},\"model\":{}}}",
                       quote(&info.udid), quote(&info.name), quote(&info.ios_version), quote(&info.product_type)))
        })
    })
}

#[no_mangle]
pub extern "C" fn sideloader_list_apps(endpoint: *const c_char, pairing_file: *const c_char,
                                       out: *mut c_char, out_len: c_int) -> c_int {
    run(out, out_len, || {
        let endpoint = unsafe { text(endpoint) }.unwrap_or("");
        let pairing = unsafe { text(pairing_file) }.unwrap_or("");
        runtime().block_on(async {
            let (addr, path) = parse(endpoint, pairing)?;
            let mut connection = tunnel::open(addr, &path).await.map_err(|e| e.advice)?;
            let apps = install::list_all_apps(&mut connection).await.map_err(|e| e.advice)?;
            let rows: Vec<String> = apps.iter().map(|(bundle, name, system, version)| {
                format!("{{\"bundleID\":{},\"name\":{},\"version\":{},\"source\":\"InstallationProxy\",\"system\":{}}}",
                        quote(bundle), quote(name), quote(version), system)
            }).collect();
            Ok(format!("[{}]", rows.join(",")))
        })
    })
}

#[no_mangle]
pub extern "C" fn sideloader_install_app(endpoint: *const c_char, pairing_file: *const c_char,
                                         app_dir: *const c_char, out: *mut c_char, out_len: c_int) -> c_int {
    run(out, out_len, || {
        let endpoint = unsafe { text(endpoint) }.unwrap_or("");
        let pairing = unsafe { text(pairing_file) }.unwrap_or("");
        let dir = unsafe { text(app_dir) }.unwrap_or("");
        runtime().block_on(async {
            let (addr, path) = parse(endpoint, pairing)?;
            let app = Path::new(dir);
            if !app.join("Info.plist").exists() { return Err(format!("{dir} is not an .app bundle")); }
            let mut connection = tunnel::open(addr, &path).await.map_err(|e| e.advice)?;
            install::install(&mut connection, app).await.map_err(|e| e.advice)
        })
    })
}
RUST

  sed -i '' "s|__SRC__|$SRC|g" "$WORK/crate/src/lib.rs"

  ( cd "$WORK/crate" && cargo build --release --target aarch64-apple-ios 2>&1 | tail -30 )
  local built="$WORK/crate/target/aarch64-apple-ios/release/libsideloader_ios.a"
  [ -f "$built" ] || { echo "cargo did not produce $built"; return 1; }
  cp "$built" "$LIBS/libsideloader_ios.a"
  printf 'sideloader: rust (%s)\n' "$(date -u +%FT%TZ)" > "$OUT/STATUS"
  return 0
}

if [ "${SIDELOADER_RUST:-0}" != "1" ]; then
  build_stub
elif ! build_real; then
  echo "!! the Rust build is unavailable; the stub keeps the app linkable and Settings says so" >&2
  build_stub
fi

ls -l "$LIBS/libsideloader_ios.a"
cat "$OUT/STATUS"
