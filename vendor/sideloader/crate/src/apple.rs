//! Apple ID sign-in, the developer portal and signing, in-process.
//!
//! This is the Apple half of the sideloader: the GrandSlam sign-in with its
//! second factor through an Anisette server, the team's App IDs, its
//! development certificates and provisioning profiles, and the signature that
//! carries them — the same vendored `isideload` crate the Rust sideloader in
//! `vendor/minis-sideloader` runs from Open Minis's shell.
//!
//! The sign-in is saved the way that tool saves it: `<storage>/<sha256(email)>/key`
//! is the signing key (isideload's own storage), and `session.json` beside it
//! holds the developer token Apple issued, so every later App ID, certificate,
//! profile or signature reuses the session instead of signing in again. A full
//! sign-in is rate-limited by Apple (HTTP 429), so it is done once.
//!
//! What Apple is waiting for — a 2FA code, which way to send it, which
//! certificate to revoke — is published as JSON by `sidebot_apple_pending`,
//! and the app answers with `sidebot_apple_answer`. A call here can therefore
//! wait for a person while it runs on its own thread.

use std::path::{Path, PathBuf};
use std::sync::{Mutex, OnceLock};
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use base64::Engine as _;
use isideload::anisette::{remote_v3::RemoteV3AnisetteProvider, AnisetteDataGenerator, AnisetteProvider};
use isideload::auth::apple_account::{AppToken, AppleAccount, TwoFactorCallbackParams, TwoFactorCallbackResponse};
use isideload::auth::grandslam::GrandSlam;
use isideload::dev::app_ids::AppIdsApi;
use isideload::dev::certificates::CertificatesApi;
use isideload::dev::developer_session::DeveloperSession;
use isideload::dev::teams::{DeveloperTeam, TeamsApi};
use isideload::sideload::builder::MaxCertsBehavior;
use isideload::sideload::cert_identity::CertificateIdentity;
use isideload::sideload::sideloader::{MemoryLimit, Sideloader};
use isideload::sideload::{SideloaderBuilder, TeamSelection};
use isideload::util::fs_storage::FsStorage;
use rootcause::prelude::*;
use serde::{Deserialize, Serialize};
use std::sync::Arc;
use tokio::sync::{oneshot, RwLock};

use crate::error_text::report_text;

/// Anisette servers on Apple's macOS ADI library, in the order SideInstaller's
/// Auto tries them. The Android-library servers are left out: Apple refuses the
/// developer token they lead to (-80046) after the password and the code have
/// gone through.
pub const SERVERS: &[&str] = &[
    "https://new.ani.sidestore.io",
    "https://mac-ani.jkcoxson.com",
    "https://ani.iloader.app",
    "https://ani3.stikstore.app",
    "https://ani.jkcoxson.com",
    "https://ani2.stikstore.app",
    "https://anisette.lillq.me",
];

/// The name the signing certificate is made for, as Xcode names a Mac's.
const MACHINE_NAME: &str = "SideBot";

/// How long a call waits for the person in front of the app: a code typed in,
/// a choice tapped, a certificate picked to revoke. Apple's own prompts time
/// out well inside this.
const ANSWER_TIMEOUT: Duration = Duration::from_secs(600);

/// Sign in again this long before Apple's stated expiry rather than race it.
const EXPIRY_MARGIN: u64 = 10 * 60;

// MARK: - The question Apple is waiting on

enum Reply {
    /// A call that is not blocking a runtime thread waits here.
    Async(oneshot::Sender<String>),
    /// `sign_app` asks which certificate to revoke from inside its own future;
    /// that caller waits on a thread of its own.
    Blocking(std::sync::mpsc::Sender<String>),
}

struct Prompt {
    json: String,
    reply: Option<Reply>,
}

static PROMPT: OnceLock<Mutex<Option<Prompt>>> = OnceLock::new();

fn prompt_slot() -> &'static Mutex<Option<Prompt>> {
    PROMPT.get_or_init(|| Mutex::new(None))
}

fn publish(json: String) {
    let mut slot = prompt_slot().lock().unwrap_or_else(|e| e.into_inner());
    *slot = Some(Prompt { json, reply: None });
}

/// The JSON of the question on screen, or `{"need":""}` when there is none.
pub fn pending_json() -> String {
    let slot = prompt_slot().lock().unwrap_or_else(|e| e.into_inner());
    match slot.as_ref() {
        Some(prompt) => prompt.json.clone(),
        None => "{\"need\":\"\"}".to_string(),
    }
}

/// Hands the app's answer to the call that is waiting for it. `false` when
/// nothing is waiting (an answer that arrived after a timeout).
pub fn answer(value: &str) -> bool {
    let mut slot = prompt_slot().lock().unwrap_or_else(|e| e.into_inner());
    let Some(mut prompt) = slot.take() else { return false };
    match prompt.reply.take() {
        Some(Reply::Async(tx)) => tx.send(value.to_string()).is_ok(),
        Some(Reply::Blocking(tx)) => tx.send(value.to_string()).is_ok(),
        None => false,
    }
}

fn clear_prompt() {
    let mut slot = prompt_slot().lock().unwrap_or_else(|e| e.into_inner());
    *slot = None;
}

fn options_json(options: &[(String, String)]) -> String {
    let rows: Vec<String> = options
        .iter()
        .map(|(value, label)| {
            format!(
                "{{\"value\":{},\"label\":{}}}",
                serde_json::to_string(value).unwrap_or_else(|_| "\"\"".into()),
                serde_json::to_string(label).unwrap_or_else(|_| "\"\"".into())
            )
        })
        .collect();
    format!("[{}]", rows.join(","))
}

fn need_json(need: &str, text: &str, options: &[(String, String)]) -> String {
    format!(
        "{{\"need\":{},\"text\":{},\"options\":{}}}",
        serde_json::to_string(need).unwrap_or_else(|_| "\"\"".into()),
        serde_json::to_string(text).unwrap_or_else(|_| "\"\"".into()),
        options_json(options)
    )
}

/// The code or the choice as the sign-in understands it: `code:123456`,
/// `sms:<id>`, `voice:<id>`, `devices`, `resend`, `abort`, or `revoke:<serial>`.
enum Answer {
    Code(String),
    Sms(u32),
    Voice(u32),
    Devices,
    Resend,
    Revoke(String),
    Abort,
}

fn answer_kind(value: &str) -> Answer {
    let value = value.trim();
    match value.split_once(':') {
        Some(("code", rest)) if !rest.is_empty() => Answer::Code(rest.to_string()),
        Some(("sms", rest)) => Answer::Sms(rest.parse().unwrap_or(0)),
        Some(("voice", rest)) => Answer::Voice(rest.parse().unwrap_or(0)),
        Some(("revoke", rest)) if !rest.is_empty() => Answer::Revoke(rest.to_string()),
        _ => match value {
            "devices" => Answer::Devices,
            "resend" => Answer::Resend,
            "abort" | "" => Answer::Abort,
            // A bare code is what someone types in the field.
            digits if digits.chars().all(|c| c.is_ascii_digit()) => Answer::Code(digits.to_string()),
            _ => Answer::Abort,
        },
    }
}

/// Apple is waiting for the second factor: publish the question and wait for
/// the app to answer it.
async fn ask_two_factor(params: TwoFactorCallbackParams) -> Result<TwoFactorCallbackResponse, Report> {
    let (tx, rx) = oneshot::channel();
    let mut options: Vec<(String, String)> = Vec::new();
    for number in &params.numbers {
        if number.push_mode != "voice" {
            options.push((format!("sms:{}", number.id), format!("Text a code to {}", number.number_with_dial_code)));
        }
        options.push((format!("voice:{}", number.id), format!("Call {}", number.number_with_dial_code)));
    }
    options.push(("devices".to_string(), "Send the code to my Apple devices".to_string()));
    if !params.unknown {
        options.push(("resend".to_string(), "Send the code again".to_string()));
    }
    options.push(("abort".to_string(), "Cancel the sign-in".to_string()));

    let text = if let Some(error) = &params.last_error {
        format!("Apple: {error}")
    } else if params.unknown {
        "Choose how Apple should send the verification code.".to_string()
    } else if params.voice {
        format!(
            "Apple is calling {} with the code.",
            params
                .numbers
                .iter()
                .find(|n| Some(n.id) == params.selected_number_id)
                .map(|n| n.number_with_dial_code.clone())
                .unwrap_or_else(|| "your trusted number".into())
        )
    } else if params.sms {
        format!(
            "Apple sent the code by text to {}.",
            params
                .numbers
                .iter()
                .find(|n| Some(n.id) == params.selected_number_id)
                .map(|n| n.number_with_dial_code.clone())
                .unwrap_or_else(|| "your trusted number".into())
        )
    } else {
        "Apple sent a code to your Apple devices. Enter it here.".to_string()
    };
    let need = if params.unknown { "choice" } else { "2fa" };
    publish(need_json(need, &text, &options));
    {
        let mut slot = prompt_slot().lock().unwrap_or_else(|e| e.into_inner());
        if let Some(prompt) = slot.as_mut() {
            prompt.reply = Some(Reply::Async(tx));
        }
    }

    let value = match tokio::time::timeout(ANSWER_TIMEOUT, rx).await {
        Ok(Ok(value)) => value,
        _ => "abort".to_string(),
    };
    clear_prompt();
    Ok(match answer_kind(&value) {
        Answer::Code(code) => TwoFactorCallbackResponse::SubmitCode(code),
        Answer::Sms(id) => TwoFactorCallbackResponse::SendSms(id),
        Answer::Voice(id) => TwoFactorCallbackResponse::CallNumber(id),
        Answer::Devices => TwoFactorCallbackResponse::SendToDevices,
        Answer::Resend => TwoFactorCallbackResponse::ResendCode,
        _ => TwoFactorCallbackResponse::Abort,
    })
}

/// The same question, asked from `sign_app`'s own thread: Apple's refusal to
/// make one more certificate is answered with the serial to revoke.
fn ask_revoke(certs: &[(String, String)]) -> Option<String> {
    let (tx, rx) = std::sync::mpsc::channel();
    let mut options: Vec<(String, String)> = certs
        .iter()
        .map(|(serial, label)| (format!("revoke:{serial}"), label.clone()))
        .collect();
    options.push(("abort".to_string(), "Keep everything and stop".to_string()));
    let text = "Apple allows no more signing certificates on this account, so one must be \
                revoked to make SideBot's own. Apps signed with a revoked certificate stop \
                opening, on every device, until they are signed again. This cannot be undone."
        .to_string();
    publish(need_json("need_revoke", &text, &options));
    {
        let mut slot = prompt_slot().lock().unwrap_or_else(|e| e.into_inner());
        if let Some(prompt) = slot.as_mut() {
            prompt.reply = Some(Reply::Blocking(tx));
        }
    }
    let wait = || match rx.recv_timeout(ANSWER_TIMEOUT) {
        Ok(value) => value,
        Err(_) => "abort".to_string(),
    };
    // `sign_app` calls this from its own future, which this crate drives with `Runtime::block_on` on the thread the
    // app called us on: waiting here blocks nothing that anything else needs.
    let value = wait();
    clear_prompt();
    match answer_kind(&value) {
        Answer::Revoke(serial) => Some(serial),
        _ => None,
    }
}

// MARK: - The saved sign-in

/// What is kept between calls: Apple's developer token and the account it
/// belongs to, beside isideload's signing key.
#[derive(Serialize, Deserialize, Debug, Clone)]
struct SavedSession {
    apple_id: String,
    adsid: String,
    token: String,
    duration: u64,
    expiry: u64,
    saved_at: u64,
    #[serde(default)]
    team: String,
    #[serde(default)]
    team_id: String,
    /// The Anisette server this sign-in went through: the first one a later call tries, so the same server that
    /// issued the session is asked again before falling back to the built-in list.
    #[serde(default)]
    anisette_url: String,
}

impl SavedSession {
    fn expires_at(&self) -> Option<u64> {
        stated_expiry(self.expiry).or_else(|| (self.duration > 0).then(|| self.saved_at.saturating_add(self.duration)))
    }

    fn usable(&self, apple_id: &str, now: u64) -> bool {
        self.apple_id == apple_id
            && self
                .expires_at()
                .is_none_or(|expires| now.saturating_add(EXPIRY_MARGIN) < expires)
    }

    fn app_token(&self) -> AppToken {
        AppToken { token: self.token.clone(), duration: self.duration, expiry: self.expiry }
    }
}

/// Apple doesn't document the unit of a token's expiry, so both are read.
fn stated_expiry(expiry: u64) -> Option<u64> {
    match expiry {
        e if e >= 100_000_000_000 => Some(e / 1000),
        e if e >= 1_000_000_000 => Some(e),
        _ => None,
    }
}

fn unix_now() -> u64 {
    SystemTime::now().duration_since(UNIX_EPOCH).map(|d| d.as_secs()).unwrap_or(0)
}

/// One folder per account, named from the email so a person can see whose it is,
/// and next to the `<sha256>/key` isideload keeps for the same account.
fn account_folder(storage: &Path, apple_id: &str) -> PathBuf {
    let safe: String = apple_id
        .trim()
        .to_lowercase()
        .chars()
        .map(|c| if c.is_ascii_alphanumeric() || ".-_@".contains(c) { c } else { '_' })
        .take(80)
        .collect();
    storage.join(if safe.is_empty() { "account".to_string() } else { safe })
}

fn session_path(storage: &Path, apple_id: &str) -> PathBuf {
    account_folder(storage, apple_id).join("session.json")
}

fn load_session(storage: &Path, apple_id: &str) -> Option<SavedSession> {
    let bytes = std::fs::read(session_path(storage, apple_id)).ok()?;
    serde_json::from_slice(&bytes).ok()
}

fn store_session(storage: &Path, session: &SavedSession) -> Result<(), String> {
    let path = session_path(storage, &session.apple_id);
    if let Some(parent) = path.parent() {
        std::fs::create_dir_all(parent).map_err(|e| format!("Couldn't create {}: {e}", parent.display()))?;
    }
    let data = serde_json::to_vec(session).map_err(|e| e.to_string())?;
    std::fs::write(&path, data).map_err(|e| format!("Couldn't write {}: {e}", path.display()))
}

/// Drops the saved token and the account's signing key: the next call signs in
/// from scratch, and the certificate Apple issued stays as it is until it is
/// revoked or expires.
pub fn sign_out(storage: &Path, apple_id: &str) -> String {
    let mut removed = Vec::new();
    for path in [session_path(storage, apple_id), account_folder(storage, apple_id).join("key")] {
        if std::fs::remove_file(&path).is_ok() {
            removed.push(path.display().to_string());
        }
    }
    if removed.is_empty() {
        "nothing was saved for this account".to_string()
    } else {
        format!("removed {}", removed.join(", "))
    }
}

struct Opened {
    apple_id: String,
    team: DeveloperTeam,
    developer: DeveloperSession,
    storage: FsStorage,
}

fn host_of(url: &str) -> String {
    url.trim_start_matches("https://").trim_start_matches("http://").trim_end_matches('/').to_string()
}

fn candidates(pick: &str) -> Vec<String> {
    let pick = pick.trim().trim_end_matches('/').to_string();
    if !pick.is_empty() {
        return vec![pick];
    }
    SERVERS.iter().map(|s| s.to_string()).collect()
}

fn first_line(text: &str) -> String {
    text.lines()
        .map(|line| line.trim_start_matches([' ', '●', '│', '├', '│', '↳']).trim())
        .find(|line| !line.is_empty())
        .unwrap_or(text)
        .to_string()
}

/// Advice when another server cannot help: the same account meets the same
/// answer, and retrying risks Apple locking it.
fn stops_sign_in(error: &str) -> Option<&'static str> {
    if ["-20101", "-20970", "-22406"].iter().any(|c| error.contains(c)) {
        return Some(
            "Apple rejected the Apple ID or the password. Check both and try again. If you are \
             sure they are right, Apple may be limiting sign-ins: wait a while first.",
        );
    }
    if error.contains("429") || error.to_ascii_lowercase().contains("too many") {
        return Some("Apple is limiting sign-in attempts for now. Wait a while, then try again.");
    }
    if error.contains("No 2FA") {
        return Some("Sign-in cancelled: no verification code was entered.");
    }
    None
}

/// Opens the account's developer session: the saved token first (the portal
/// needs no sign-in for it), then a full GrandSlam sign-in through an Anisette
/// server, with the second factor asked in the app.
async fn open(apple_id: &str, password: &str, anisette_url: &str, storage: &Path, remember: bool) -> Result<Opened, String> {
    let apple_id = apple_id.trim().to_lowercase();
    if apple_id.is_empty() {
        return Err("No Apple ID was given.".to_string());
    }
    if std::fs::create_dir_all(storage).is_err() {
        return Err(format!("Couldn't create {}", storage.display()));
    }
    let now = unix_now();
    let saved = if remember { load_session(storage, &apple_id) } else { None };

    if let Some(saved) = saved.as_ref().filter(|s| s.usable(&apple_id, now)) {
        match resume_saved(saved, anisette_url, storage).await {
            Ok((developer, teams)) => {
                let team = teams.first().cloned().ok_or("Apple listed no developer team for this account.")?;
                return Ok(Opened { apple_id, team, developer, storage: FsStorage::new(storage.to_path_buf()) });
            }
            Err(ResumeFailure::Refused(detail)) => {
                if password.is_empty() {
                    return Err(format!(
                        "The saved Apple session has expired and the password is needed again. Sign in with the Apple ID and password. ({detail})"
                    ));
                }
            }
            Err(ResumeFailure::Unreachable(detail)) => {
                if password.is_empty() {
                    return Err(format!(
                        "Couldn't reach an Anisette server to reuse the saved Apple session: {detail}. The session is still saved — try again."
                    ));
                }
            }
        }
    }

    if password.is_empty() {
        return Err("The saved Apple session has expired and the password is needed again. Sign in with the Apple ID and password.".to_string());
    }

    let anisette = RemoteV3AnisetteProvider::new(
        anisette_url,
        Box::new(FsStorage::new(storage.to_path_buf())),
        "0".to_string(),
    )
    .map_err(|e| format!("anisette server {anisette_url}: {}", report_text(&e)))?;
    let mut account = AppleAccount::builder(&apple_id)
        .anisette_provider(anisette)
        .build()
        .await
        .map_err(|e| format!("Couldn't reach Apple: {}", report_text(&e)))?;

    // A saved token is checked before signing in again: Apple rate-limits full
    // sign-ins, and the portal answers a valid token without one.
    if let Some(saved) = saved {
        if saved.usable(&apple_id, now) {
            let mut developer = DeveloperSession::new(
                saved.app_token(),
                saved.adsid.clone(),
                account.grandslam_client.clone(),
                account.anisette_generator.clone(),
            );
            match developer.list_teams().await {
                Ok(teams) if !teams.is_empty() => {
                    let team = teams.first().cloned().ok_or("Apple listed no developer team for this account.")?;
                    return Ok(Opened { apple_id, team, developer, storage: FsStorage::new(storage.to_path_buf()) });
                }
                _ => { /* the token was refused: sign in */ }
            }
        }
    }

    if account.anisette_generator.runs_android_adi().await {
        return Err(format!(
            "The Anisette server {anisette_url} makes its data with Apple's Android library, and \
             Apple refuses the developer token for it. Choose another server."
        ));
    }
    account.anisette_generator.require_current_mac_identity().await;

    account
        .login(&password, |params| ask_two_factor(params))
        .await
        .map_err(|e| format!("Apple ID sign-in failed: {}", report_text(&e)))?;

    let token = account
        .get_app_token("xcode.auth")
        .await
        .map_err(|e| format!("Apple signed in but issued no developer token: {}", report_text(&e)))?;
    let adsid = account
        .spd
        .as_ref()
        .and_then(|spd| spd.get("adsid"))
        .and_then(|value| value.as_string())
        .ok_or("Apple's answer carried no account id.")?
        .to_string();

    let mut developer = DeveloperSession::new(
        token.clone(),
        adsid.clone(),
        account.grandslam_client.clone(),
        account.anisette_generator.clone(),
    );
    let teams = developer
        .list_teams()
        .await
        .map_err(|e| format!("Couldn't list the developer team: {}", report_text(&e)))?;
    let team = teams.first().cloned().ok_or("Apple listed no developer team for this account.")?;

    if remember {
        let session = SavedSession {
            apple_id: apple_id.clone(),
            adsid,
            token: token.token.clone(),
            duration: token.duration,
            expiry: token.expiry,
            saved_at: now,
            team: team.name.clone().unwrap_or_default(),
            team_id: team.team_id.clone(),
            anisette_url: anisette_url.to_string(),
        };
        store_session(storage, &session)?;
    }
    Ok(Opened { apple_id, team, developer, storage: FsStorage::new(storage.to_path_buf()) })
}

/// Why a saved session could not be reused: the network/Anisette side failed, or Apple answered the portal and
/// refused the token. The two mean different things to the person — one is worth retrying, the other needs a
/// fresh sign-in — so they are never folded into one "session expired" message.
enum ResumeFailure {
    Unreachable(String),
    Refused(String),
}

/// Tries the saved developer token against the portal through every Anisette server that answers: the one sign-in
/// used first, then the built-in list. A single unreachable or slow server is not an expired session — before this,
/// one failed Anisette request 50 seconds after sign-in was reported as "the saved session has expired" and the
/// App IDs never loaded even though Apple's token was still valid on disk.
async fn resume_saved(
    saved: &SavedSession,
    anisette_url: &str,
    storage: &Path,
) -> Result<(DeveloperSession, Vec<DeveloperTeam>), ResumeFailure> {
    let mut servers: Vec<String> = Vec::new();
    {
        let mut push = |raw: &str, servers: &mut Vec<String>| {
            let server = raw.trim().trim_end_matches('/').to_string();
            if !server.is_empty() && !servers.iter().any(|s| s == &server) {
                servers.push(server);
            }
        };
        push(anisette_url, &mut servers);
        push(&saved.anisette_url, &mut servers);
        for server in SERVERS {
            push(server, &mut servers);
        }
    }
    if servers.is_empty() {
        return Err(ResumeFailure::Unreachable("no Anisette server is configured".to_string()));
    }
    let mut unreachable: Vec<String> = Vec::new();
    let mut refused: Vec<String> = Vec::new();
    for server in servers {
        let anisette = match RemoteV3AnisetteProvider::new(
            &server,
            Box::new(FsStorage::new(storage.to_path_buf())),
            "0".to_string(),
        ) {
            Ok(provider) => provider,
            Err(error) => {
                unreachable.push(format!("{}: {}", host_of(&server), first_line(&report_text(&error))));
                continue;
            }
        };
        let client_info = match anisette.get_client_info().await {
            Ok(info) => info,
            Err(error) => {
                unreachable.push(format!("{}: {}", host_of(&server), first_line(&report_text(&error))));
                continue;
            }
        };
        let client = match GrandSlam::without_url_bag(client_info, false) {
            Ok(client) => client,
            Err(error) => {
                unreachable.push(format!("{}: {}", host_of(&server), first_line(&report_text(&error))));
                continue;
            }
        };
        let mut developer = DeveloperSession::new(
            saved.app_token(),
            saved.adsid.clone(),
            Arc::new(client),
            AnisetteDataGenerator::new(Arc::new(RwLock::new(anisette))),
        );
        match developer.list_teams().await {
            Ok(teams) if !teams.is_empty() => return Ok((developer, teams)),
            Ok(_) => refused.push(format!("{}: Apple listed no developer team", host_of(&server))),
            Err(error) => refused.push(format!("{}: {}", host_of(&server), first_line(&report_text(&error)))),
        }
    }
    if !refused.is_empty() {
        Err(ResumeFailure::Refused(refused.join("; ")))
    } else {
        Err(ResumeFailure::Unreachable(unreachable.join("; ")))
    }
}

/// A saved session tried against the portal alone: no URL bag, no sign-in.
/// (Kept as the single-server building block used by `resume_saved` below.)
#[allow(dead_code)]
async fn reuse_without_url_bag(
    saved: &SavedSession,
    anisette_url: &str,
    storage: &Path,
) -> Result<(DeveloperSession, Vec<DeveloperTeam>), String> {
    let anisette = RemoteV3AnisetteProvider::new(
        anisette_url,
        Box::new(FsStorage::new(storage.to_path_buf())),
        "0".to_string(),
    )
    .map_err(|e| report_text(&e))?;
    let client_info = anisette.get_client_info().await.map_err(|e| report_text(&e))?;
    let client = GrandSlam::without_url_bag(client_info, false).map_err(|e| report_text(&e))?;
    let mut developer = DeveloperSession::new(
        saved.app_token(),
        saved.adsid.clone(),
        Arc::new(client),
        AnisetteDataGenerator::new(Arc::new(RwLock::new(anisette))),
    );
    let teams = developer.list_teams().await.map_err(|e| report_text(&e))?;
    Ok((developer, teams))
}

// MARK: - Sign in, list, sign

fn session_json(opened: &Opened, session: Option<&SavedSession>) -> String {
    let expires = session.and_then(|s| s.expires_at()).unwrap_or(0);
    format!(
        "{{\"ok\":true,\"apple_id\":{},\"team\":{},\"team_id\":{},\"expires\":{}}}",
        serde_json::to_string(&opened.apple_id).unwrap_or_default(),
        serde_json::to_string(opened.team.name.as_deref().unwrap_or("")).unwrap_or_default(),
        serde_json::to_string(&opened.team.team_id).unwrap_or_default(),
        expires
    )
}

/// The certificate the key in storage has on this account, as a `.p12` the app's
/// own signer (ZSign, for container guests) can use. `None` while Apple holds no
/// certificate for the key yet.
async fn export_p12(opened: &Opened) -> Option<(String, String)> {
    let mut developer = opened.developer.clone();
    let identity = CertificateIdentity::retrieve_existing(&opened.apple_id, &mut developer, &opened.team, &opened.storage)
        .await
        .ok()
        .flatten()?;
    let password = if identity.machine_id.is_empty() { MACHINE_NAME.to_string() } else { identity.machine_id.clone() };
    let p12 = identity.as_p12(&password).await.ok()?;
    Some((base64::engine::general_purpose::STANDARD.encode(p12), password))
}

pub async fn sign_in(
    apple_id: &str,
    password: &str,
    anisette_url: &str,
    storage: &Path,
) -> Result<String, String> {
    let mut last_error = String::new();
    for server in candidates(anisette_url) {
        match open(apple_id, password, &server, storage, true).await {
            Ok(opened) => {
                let session = load_session(storage, &opened.apple_id);
                let mut json = session_json(&opened, session.as_ref());
                if let Some((p12, password)) = export_p12(&opened).await {
                    json = json.trim_end_matches('}').to_string()
                        + &format!(
                            ",\"p12\":{},\"p12_password\":{}}}",
                            serde_json::to_string(&p12).unwrap_or_default(),
                            serde_json::to_string(&password).unwrap_or_default()
                        );
                }
                return Ok(json);
            }
            Err(error) => {
                if let Some(advice) = stops_sign_in(&error) {
                    return Err(advice.to_string());
                }
                last_error = format!("{}: {}", host_of(&server), first_line(&error));
            }
        }
    }
    Err(format!(
        "Couldn't sign in through any Anisette server. Last answer — {last_error}"
    ))
}

pub fn state(apple_id: &str, storage: &Path) -> String {
    let now = unix_now();
    match load_session(storage, apple_id) {
        Some(session) => {
            let expires = session.expires_at().unwrap_or(0);
            let live = session.usable(&apple_id.trim().to_lowercase(), now);
            format!(
                "{{\"ok\":true,\"signed_in\":{},\"expired\":{},\"apple_id\":{},\"team\":{},\"team_id\":{},\"expires\":{}}}",
                live,
                !live,
                serde_json::to_string(&session.apple_id).unwrap_or_default(),
                serde_json::to_string(&session.team).unwrap_or_default(),
                serde_json::to_string(&session.team_id).unwrap_or_default(),
                expires
            )
        }
        None => "{\"ok\":true,\"signed_in\":false,\"expired\":false,\"apple_id\":\"\",\"team\":\"\",\"team_id\":\"\",\"expires\":0}".to_string(),
    }
}

pub async fn app_ids(apple_id: &str, storage: &Path) -> Result<String, String> {
    match app_ids_live(apple_id, storage).await {
        Ok(json) => {
            let path = app_ids_cache_path(storage, apple_id);
            if let Some(parent) = path.parent() {
                let _ = std::fs::create_dir_all(parent);
            }
            let _ = std::fs::write(&path, json.as_bytes());
            Ok(json)
        }
        Err(error) => {
            // Apple's list from the last successful call is still useful when the network is down; the caller sees
            // `"cached": true` so the page can say the list came from disk.
            if let Ok(cached) = std::fs::read_to_string(app_ids_cache_path(storage, apple_id)) {
                let trimmed = cached.trim_end();
                if trimmed.ends_with('}') {
                    let mut value = trimmed.to_string();
                    value.pop();
                    if !value.ends_with('{') { value.push(','); }
                    value.push_str("\"cached\":true}");
                    return Ok(value);
                }
            }
            Err(error)
        }
    }
}

fn app_ids_cache_path(storage: &Path, apple_id: &str) -> PathBuf {
    account_folder(storage, &apple_id.trim().to_lowercase()).join("app_ids.json")
}

async fn app_ids_live(apple_id: &str, storage: &Path) -> Result<String, String> {
    let mut opened = open(apple_id, "", "", storage, true).await?;
    let response = opened
        .developer
        .list_app_ids(&opened.team, None)
        .await
        .map_err(|e| format!("Couldn't list the App IDs: {}", report_text(&e)))?;
    let rows: Vec<String> = response
        .app_ids
        .iter()
        .map(|app| {
            let expires = app
                .expiration_date
                .as_ref()
                .map(|date| SystemTime::from(*date).duration_since(UNIX_EPOCH).map(|d| d.as_secs()).unwrap_or(0))
                .unwrap_or(0);
            format!(
                "{{\"id\":{},\"bundle\":{},\"name\":{},\"expires\":{},\"mem\":{}}}",
                serde_json::to_string(&app.app_id_id).unwrap_or_default(),
                serde_json::to_string(&app.identifier).unwrap_or_default(),
                serde_json::to_string(&app.name).unwrap_or_default(),
                expires,
                app.features.contains_key("INCREASED_MEMORY_LIMIT")
            )
        })
        .collect();
    Ok(format!(
        "{{\"ok\":true,\"team\":{},\"team_id\":{},\"available\":{},\"items\":[{}]}}",
        serde_json::to_string(opened.team.name.as_deref().unwrap_or("")).unwrap_or_default(),
        serde_json::to_string(&opened.team.team_id).unwrap_or_default(),
        response.available_quantity.unwrap_or(-1),
        rows.join(",")
    ))
}

pub async fn certificates(apple_id: &str, storage: &Path) -> Result<String, String> {
    let mut opened = open(apple_id, "", "", storage, true).await?;
    let certs = opened
        .developer
        .list_ios_certs(&opened.team)
        .await
        .map_err(|e| format!("Couldn't list the certificates: {}", report_text(&e)))?;
    let rows: Vec<String> = certs
        .iter()
        .map(|cert| {
            let expires = cert
                .expiration_date
                .as_ref()
                .map(|date| SystemTime::from(*date).duration_since(UNIX_EPOCH).map(|d| d.as_secs()).unwrap_or(0))
                .unwrap_or(0);
            format!(
                "{{\"serial\":{},\"name\":{},\"machine\":{},\"expires\":{},\"id\":{}}}",
                serde_json::to_string(cert.serial_number.as_deref().unwrap_or("")).unwrap_or_default(),
                serde_json::to_string(cert.name.as_deref().unwrap_or("")).unwrap_or_default(),
                serde_json::to_string(cert.machine_name.as_deref().unwrap_or("")).unwrap_or_default(),
                expires,
                serde_json::to_string(cert.certificate_id.as_deref().unwrap_or("")).unwrap_or_default()
            )
        })
        .collect();
    Ok(format!(
        "{{\"ok\":true,\"team\":{},\"items\":[{}]}}",
        serde_json::to_string(opened.team.name.as_deref().unwrap_or("")).unwrap_or_default(),
        rows.join(",")
    ))
}

/// Signs the app at `app_path` (an `.ipa`, or an unpacked `.app`) for `udid`:
/// the device is registered with the team, the app's App IDs get their groups,
/// Apple issues the profile, and the bundle is signed with the account's own
/// certificate. Writes the JSON of `sign_in`'s shape plus the signed bundle.
#[allow(clippy::too_many_arguments)]
pub async fn sign(
    apple_id: &str,
    storage: &Path,
    app_path: &str,
    udid: &str,
    device_name: &str,
    memory: bool,
) -> Result<String, String> {
    let opened = open(apple_id, "", "", storage, true).await?;
    let mut developer_for_p12 = opened.developer.clone();
    let mut sideloader: Sideloader = SideloaderBuilder::new(opened.developer.clone(), opened.apple_id.clone())
        .team_selection(TeamSelection::First)
        .max_certs_behavior(MaxCertsBehavior::Prompt(Box::new(move |certs| {
            let rows: Vec<(String, String)> = certs
                .iter()
                .map(|cert| {
                    (
                        cert.serial_number.clone().unwrap_or_default(),
                        format!(
                            "{} — made on {}",
                            cert.name.as_deref().unwrap_or("certificate"),
                            cert.machine_name.as_deref().unwrap_or("unknown machine")
                        ),
                    )
                })
                .filter(|(serial, _)| !serial.is_empty())
                .collect();
            let serial = ask_revoke(&rows)?;
            Some(vec![serial])
        })))
        .storage(Box::new(FsStorage::new(storage.to_path_buf())))
        .machine_name(MACHINE_NAME.to_string())
        .build();
    sideloader.set_team(opened.team.clone());

    let path = PathBuf::from(app_path);
    if !path.exists() {
        return Err(format!("{app_path} does not exist"));
    }
    let register = if udid.trim().is_empty() {
        None
    } else {
        Some((if device_name.trim().is_empty() { "iPhone" } else { device_name.trim() }, udid.trim()))
    };
    let (app_dir, _special) = sideloader
        .sign_app(
            path,
            Some(opened.team.clone()),
            if memory { MemoryLimit::Extended } else { MemoryLimit::Off },
            true,
            register,
            None,
        )
        .await
        .map_err(|e| format!("Signing failed: {}", report_text(&e)))?;

    let info: plist::Dictionary = plist::from_file(app_dir.join("Info.plist"))
        .map_err(|e| format!("The signed app has no readable Info.plist: {e}"))?;
    let text = |key: &str| info.get(key).and_then(|v| v.as_string()).map(str::to_string);
    let bundle = text("CFBundleIdentifier").ok_or("The signed app has no bundle identifier.")?;
    let name = text("CFBundleDisplayName")
        .filter(|n| !n.is_empty())
        .or_else(|| text("CFBundleName"))
        .unwrap_or_else(|| "the app".into());
    let version = text("CFBundleShortVersionString").unwrap_or_default();

    let identity = CertificateIdentity::retrieve_existing(&opened.apple_id, &mut developer_for_p12, &opened.team, &opened.storage)
        .await
        .ok()
        .flatten();
    let mut json = format!(
        "{{\"ok\":true,\"apple_id\":{},\"team\":{},\"team_id\":{},\"bundle\":{},\"name\":{},\"version\":{},\"app_dir\":{}}}",
        serde_json::to_string(&opened.apple_id).unwrap_or_default(),
        serde_json::to_string(opened.team.name.as_deref().unwrap_or("")).unwrap_or_default(),
        serde_json::to_string(&opened.team.team_id).unwrap_or_default(),
        serde_json::to_string(&bundle).unwrap_or_default(),
        serde_json::to_string(&name).unwrap_or_default(),
        serde_json::to_string(&version).unwrap_or_default(),
        serde_json::to_string(&app_dir.display().to_string()).unwrap_or_default()
    );
    if let Some(identity) = identity {
        let password = if identity.machine_id.is_empty() { MACHINE_NAME.to_string() } else { identity.machine_id.clone() };
        if let Ok(p12) = identity.as_p12(&password).await {
            json = json.trim_end_matches('}').to_string()
                + &format!(
                    ",\"p12\":{},\"p12_password\":{}}}",
                    serde_json::to_string(&base64::engine::general_purpose::STANDARD.encode(p12)).unwrap_or_default(),
                    serde_json::to_string(&password).unwrap_or_default()
                );
        }
    }
    Ok(json)
}

pub async fn revoke(apple_id: &str, storage: &Path, serial: &str) -> Result<String, String> {
    if serial.trim().is_empty() {
        return Err("No certificate serial was given.".to_string());
    }
    let mut opened = open(apple_id, "", "", storage, true).await?;
    opened
        .developer
        .revoke_development_cert(&opened.team, serial.trim(), None)
        .await
        .map_err(|e| format!("Apple refused to revoke {serial}: {}", report_text(&e)))?;
    Ok(format!("{{\"ok\":true,\"serial\":{}}}", serde_json::to_string(serial.trim()).unwrap_or_default()))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn answers_are_read_the_way_the_app_writes_them() {
        assert!(matches!(answer_kind("code:123456"), Answer::Code(code) if code == "123456"));
        assert!(matches!(answer_kind("123456"), Answer::Code(code) if code == "123456"));
        assert!(matches!(answer_kind("sms:3"), Answer::Sms(3)));
        assert!(matches!(answer_kind("voice:7"), Answer::Voice(7)));
        assert!(matches!(answer_kind("devices"), Answer::Devices));
        assert!(matches!(answer_kind("revoke:ABC123"), Answer::Revoke(serial) if serial == "ABC123"));
        assert!(matches!(answer_kind("body scan"), Answer::Abort));
    }

    #[test]
    fn a_session_lives_beside_the_signing_key_and_never_outside_its_folder() {
        let storage = Path::new("/store");
        assert_eq!(account_folder(storage, "Someone@Example.com"), PathBuf::from("/store/someone@example.com"));
        assert_eq!(account_folder(storage, "../../etc/passwd"), PathBuf::from("/store/.._.._etc_passwd"));
        assert_eq!(account_folder(storage, ""), PathBuf::from("/store/account"));
        assert_eq!(session_path(storage, "a@b.c"), PathBuf::from("/store/a@b.c/session.json"));
    }

    #[test]
    fn a_session_is_usable_only_for_its_own_account_and_before_it_expires() {
        let now = 1_789_300_000;
        let session = SavedSession {
            apple_id: "a@b.c".into(),
            adsid: "001234-05-abcdef".into(),
            token: "AAAABLwIAAAAAGW".into(),
            duration: 31_536_000,
            expiry: 0,
            saved_at: now,
            team: "Team".into(),
            team_id: "TEAMID1234".into(),
            anisette_url: "https://new.ani.sidestore.io".into(),
        };
        assert!(session.usable("a@b.c", now));
        assert!(!session.usable("other@b.c", now));
        assert!(!session.usable("a@b.c", now + 31_536_000));
        assert_eq!(session.expires_at(), Some(now + 31_536_000));
    }

    #[test]
    fn a_question_nobody_answered_is_no_question() {
        clear_prompt();
        assert_eq!(pending_json(), "{\"need\":\"\"}");
        assert!(!answer("code:1"));
    }

    #[test]
    fn the_question_reaches_the_app_as_json() {
        let _ = publish(need_json("2fa", "Enter the code", &[("abort".into(), "Cancel".into())]));
        let json = pending_json();
        assert!(json.contains("\"need\":\"2fa\""), "{json}");
        assert!(json.contains("\"value\":\"abort\""), "{json}");
        clear_prompt();
    }
}

#[cfg(test)]
mod live {
    //! A network smoke test of the whole Apple stack — Anisette, the GrandSlam client, TLS — with an account that
    //! does not exist, so Apple answers with its own refusal instead of anything happening to a real one. Run it by
    //! hand: `cargo test -- --ignored --nocapture reaches_apple`.

    use super::*;

    #[test]
    #[ignore]
    fn reaches_apple() {
        let storage = std::env::temp_dir().join(format!("sidebot-apple-selftest-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&storage);
        let result = crate::apple_runtime().block_on(sign_in(
            "sidepickle.selftest.nonexistent@example.invalid",
            "not-a-password",
            "https://mac-ani.jkcoxson.com",
            &storage,
        ));
        println!("sign_in -> {result:?}");
        let _ = std::fs::remove_dir_all(&storage);
    }
}
