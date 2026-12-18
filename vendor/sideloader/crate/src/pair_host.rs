//! The host half of pairing, inside the app: this iPhone pairs with itself over its own link.
//!
//! iOS lists a host in Settings › Privacy & Security › Developer Mode › "Pair with …" when an
//! `_remotepairing-pairable-host._tcp` service advertises it. The advertisement itself is Swift's job (`NetService`,
//! because an app cannot send multicast from Rust), so this module does the other half: it listens on a free port
//! for the connection Settings makes, runs the SRP pair-setup of `idevice::remote_pairing::PairableHost` — the same
//! responder SideInstaller and the shell sideloader's `pair` command use — hands the 6-digit code out through
//! `sideloader_pair_status`, and writes the finished record to `Documents/Pairing`.
//!
//! The shape of the C surface is the listener's, not a blocking call: `sideloader_pair_host` binds and returns the
//! port at once, so Swift can publish the advertisement that carries it; the pairing itself then runs on the
//! crate's tokio runtime and Swift reads it forward through `sideloader_pair_status`. That ordering is what makes
//! the entry in Settings reachable at all — an advertisement for a port nobody listens on is worse than none.

use std::collections::BTreeMap;
use std::net::Ipv4Addr;
use std::path::PathBuf;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, Mutex, OnceLock};
use std::time::{Duration, Instant};

use idevice::remote_pairing::{
    PairableHost, PairableHostInfo, PAIRABLE_HOST_SERVICE_TYPE, RpPairingFile, RpPairingSocket,
};
use serde_json::json;
use tokio::net::TcpListener;

use crate::runtime;

/// iOS treats a pairable host as a computer; a Mac identifier is what it expects.
const HOST_MODEL: &str = "Mac17,7";
/// Settings shows this (the TXT `name`); the instance name is the identity below.
const HOST_NAME: &str = "SideBot";
/// Where the finished record lands, under the folder Swift hands over (`Documents/Pairing`).
const OUTPUT_FILE: &str = "ALTPairingFile.mobiledevicepairing";
/// Our own 16-byte mDNS identity, hex, beside the record: an iPhone that paired with this host before recognises
/// it by the `authTag` built from this and the identifier.
const ALT_IRK_FILE: &str = "pair_host_alt_irk";
/// One connection that never finishes must not hold the run for ever.
const ATTEMPT_LIMIT: Duration = Duration::from_secs(180);
/// A run gives up after this long; the person types the code within a minute or two.
const RUN_LIMIT: Duration = Duration::from_secs(900);
/// A stray connection, a mistyped code, the one that pairs.
const MAX_ATTEMPTS: u32 = 4;

/// What Swift polls. `state`: `idle`, `listening`, `connected`, `code`, `paired`, `failed`, `stopped`.
#[derive(Clone, Default)]
struct Status {
    state: String,
    pin: String,
    port: u16,
    identifier: String,
    txt: Vec<(String, String)>,
    peer_name: String,
    peer_model: String,
    file: String,
    /// The last thing that went wrong, verbatim: Swift wraps it in the interface language.
    error: String,
    /// How many times Settings has connected in this run.
    attempts: u32,
}

fn status() -> &'static Mutex<Status> {
    static STATUS: OnceLock<Mutex<Status>> = OnceLock::new();
    STATUS.get_or_init(|| Mutex::new(Status::default()))
}

/// Every run gets a number; a task of an older run stops writing as soon as a newer one starts.
fn run_counter() -> &'static AtomicU64 {
    static RUN: AtomicU64 = AtomicU64::new(1);
    &RUN
}

fn current_run() -> u64 {
    run_counter().load(Ordering::SeqCst)
}

fn next_run() -> u64 {
    run_counter().fetch_add(1, Ordering::SeqCst) + 1
}

fn snapshot() -> Status {
    status().lock().map(|s| s.clone()).unwrap_or_default()
}

fn update(run: u64, change: impl FnOnce(&mut Status)) {
    if current_run() != run {
        return;
    }
    if let Ok(mut s) = status().lock() {
        change(&mut s);
    }
}

/// `{"ok":true,"state":"listening","port":52344,"identifier":"…","txt":{…},"pin":"123 456",…}`.
fn status_json(s: &Status) -> String {
    let txt: BTreeMap<String, String> = s
        .txt
        .iter()
        .map(|(key, value)| (key.clone(), value.clone()))
        .collect();
    json!({
        "ok": true,
        "state": s.state.clone(),
        "pin": s.pin.clone(),
        "port": s.port,
        "identifier": s.identifier.clone(),
        "txt": txt,
        "peer": { "name": s.peer_name.clone(), "model": s.peer_model.clone() },
        // The type Swift has to publish, taken from the library rather than spelled twice.
        "service": PAIRABLE_HOST_SERVICE_TYPE,
        "file": s.file.clone(),
        "error": s.error.clone(),
        "attempts": s.attempts,
        "running": matches!(s.state.as_str(), "listening" | "connected" | "code"),
    })
    .to_string()
}

/// A fresh host identity for every pairing run.
///
/// iOS lists a host in Settings › Developer Mode › “Pair with …” only while it does not already have a pairing
/// with that host identifier. Reusing the record from an earlier run therefore means the entry never appears and
/// the run sits at “listening” until it times out — the same thing the rootshell build hit, where deleting
/// `host.plist` was what made the entry come back. So every run presents a new random UUID identifier and new
/// keys; the finished record replaces `OUTPUT_FILE` only when the pairing really completes.
fn fresh_identity() -> RpPairingFile {
    let mut file = RpPairingFile::generate(HOST_NAME);
    file.identifier = random_uuid();
    file.alt_irk = None;
    file
}

/// A random UUID (version 4, uppercase) from the system entropy pool, as the device expects an identifier.
fn random_uuid() -> String {
    let mut bytes = [0u8; 16];
    let filled = std::fs::File::open("/dev/urandom")
        .and_then(|mut file| {
            use std::io::Read;
            file.read_exact(&mut bytes)
        })
        .is_ok();
    if !filled {
        // Without /dev/urandom: time and process identity stirred together — still different every run.
        let nanos = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map(|d| d.as_nanos())
            .unwrap_or(0);
        let pid = std::process::id() as u128;
        let mut x = nanos ^ (pid << 64) ^ (nanos.rotate_left(47));
        for chunk in bytes.chunks_mut(8) {
            x ^= x << 13;
            x ^= x >> 7;
            x ^= x << 17;
            let value = x.to_le_bytes();
            chunk.copy_from_slice(&value[..chunk.len()]);
        }
    }
    bytes[6] = (bytes[6] & 0x0f) | 0x40;
    bytes[8] = (bytes[8] & 0x3f) | 0x80;
    format!(
        "{:02X}{:02X}{:02X}{:02X}-{:02X}{:02X}-{:02X}{:02X}-{:02X}{:02X}-{:02X}{:02X}{:02X}{:02X}{:02X}{:02X}",
        bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
        bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]
    )
}

fn hex(bytes: &[u8]) -> String {
    let mut out = String::with_capacity(bytes.len() * 2);
    for byte in bytes {
        out.push_str(&format!("{byte:02x}"));
    }
    out
}

/// Six digits, shown with a space in the middle as Settings types it.
pub fn spaced(code: &str) -> String {
    let digits: String = code.chars().filter(char::is_ascii_digit).collect();
    if digits.len() == 6 {
        format!("{} {}", &digits[..3], &digits[3..])
    } else {
        digits
    }
}

/// Binds a listener for Settings, returns the port and the TXT records, and runs the pair-setup in the background.
pub fn start(name: &str, model: &str, directory: &str) -> Result<String, String> {
    if directory.trim().is_empty() {
        return Err("no folder for the pairing file was given".to_string());
    }
    let dir = PathBuf::from(directory);
    std::fs::create_dir_all(&dir).map_err(|e| format!("couldn't create {}: {e}", dir.display()))?;

    let file = fresh_identity();
    let mut info = PairableHostInfo::generate(
        if name.trim().is_empty() { HOST_NAME } else { name.trim() },
        if model.trim().is_empty() { HOST_MODEL } else { model.trim() },
    );
    info.identifier = file.identifier.clone();
    let irk_hex = hex(&info.alt_irk);

    // 0.0.0.0, not loopback: Settings reaches this listener over whatever interface the phone has — Wi-Fi, or the
    // cellular/AWDL link — and refusing one of them would make pairing depend on being on Wi-Fi.
    let listener = runtime()
        .block_on(async { TcpListener::bind((Ipv4Addr::UNSPECIFIED, 0)).await })
        .map_err(|e| format!("couldn't listen for Settings: {e}"))?;
    let port = listener
        .local_addr()
        .map_err(|e| format!("couldn't read the listening port: {e}"))?
        .port();
    let identifier = file.identifier.clone();
    let txt = info.mdns_txt_records(&identifier);

    let run = next_run();
    {
        let mut s = match status().lock() {
            Ok(s) => s,
            Err(poisoned) => poisoned.into_inner(),
        };
        *s = Status {
            state: "listening".to_string(),
            port,
            identifier: identifier.clone(),
            txt: txt.clone(),
            ..Default::default()
        };
    }
    runtime().spawn(async move { pairing(listener, info, file, dir, run, irk_hex).await });

    Ok(status_json(&snapshot()))
}

/// The last state of the current run.
pub fn poll() -> String {
    status_json(&snapshot())
}

/// Stops the run: the listener is dropped with its task, and nothing of this run writes again.
pub fn stop() -> String {
    let run = next_run();
    update(run, |s| {
        s.state = "stopped".to_string();
        s.pin.clear();
    });
    status_json(&snapshot())
}

async fn pairing(
    listener: TcpListener,
    info: PairableHostInfo,
    mut file: RpPairingFile,
    dir: PathBuf,
    run: u64,
    irk_hex: String,
) {
    let deadline = Instant::now() + RUN_LIMIT;
    for attempt in 1..=MAX_ATTEMPTS {
        if current_run() != run {
            return;
        }
        let left = deadline.saturating_duration_since(Instant::now());
        if left.is_zero() {
            update(run, |s| {
                s.state = "failed".to_string();
                s.error = format!("nothing paired within {} s", RUN_LIMIT.as_secs());
            });
            return;
        }
        let stream = match tokio::time::timeout(left, listener.accept()).await {
            Ok(Ok((stream, _))) => stream,
            Ok(Err(e)) => {
                update(run, |s| {
                    s.state = "failed".to_string();
                    s.error = format!("couldn't accept the connection: {e}");
                });
                return;
            }
            Err(_) => {
                update(run, |s| {
                    s.state = "failed".to_string();
                    s.error = format!("nothing paired within {} s", RUN_LIMIT.as_secs());
                });
                return;
            }
        };
        update(run, |s| {
            s.state = "connected".to_string();
            s.attempts = attempt;
            s.pin.clear();
        });

        let mut host = PairableHost::new(RpPairingSocket::new_device(stream), info.clone());
        let shown = Arc::new(AtomicBool::new(false));
        let outcome = {
            let flag = shown.clone();
            let accepted = tokio::time::timeout(
                ATTEMPT_LIMIT,
                host.accept(&mut file, move |pin: String| {
                    flag.store(true, Ordering::SeqCst);
                    async move {
                        let shown = spaced(&pin);
                        update(run, |s| {
                            s.pin = shown;
                            s.state = "code".to_string();
                        });
                    }
                }),
            )
            .await;
            match accepted {
                Ok(Ok(peer)) => Ok((peer.name, peer.model)),
                Ok(Err(error)) => Err(error.to_string()),
                Err(_) => Err("the connection went quiet".to_string()),
            }
        };

        match outcome {
            Ok((peer_name, peer_model)) => {
                let path = dir.join(OUTPUT_FILE);
                if let Some(parent) = path.parent() {
                    let _ = std::fs::create_dir_all(parent);
                }
                match std::fs::write(&path, file.to_bytes()) {
                    Ok(()) => {
                        #[cfg(unix)]
                        {
                            use std::os::unix::fs::PermissionsExt;
                            let _ = std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o600));
                        }
                        let _ = std::fs::write(dir.join(ALT_IRK_FILE), &irk_hex);
                        let saved = path.display().to_string();
                        update(run, |s| {
                            s.state = "paired".to_string();
                            s.peer_name = peer_name;
                            s.peer_model = peer_model;
                            s.file = saved;
                            s.error.clear();
                        });
                    }
                    Err(e) => {
                        update(run, |s| {
                            s.state = "failed".to_string();
                            s.error = format!("couldn't write {}: {e}", path.display());
                        });
                    }
                }
                return;
            }
            Err(error) => {
                let wrong_code = error.to_ascii_lowercase().contains("srp");
                let hint = if !shown.load(Ordering::SeqCst) {
                    "that connection closed before asking for a code"
                } else if wrong_code {
                    "that code didn't match"
                } else {
                    "pairing stopped before it finished"
                };
                update(run, |s| {
                    s.error = format!("{hint} ({error})");
                    s.pin.clear();
                    s.state = "listening".to_string();
                });
            }
        }
    }
    update(run, |s| {
        s.state = "failed".to_string();
        s.error = format!("pairing didn't finish after {MAX_ATTEMPTS} tries");
    });
}
