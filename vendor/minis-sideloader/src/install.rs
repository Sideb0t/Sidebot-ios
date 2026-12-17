//! Step 6: upload the signed app to /PublicStaging over AFC and install it with
//! installation_proxy, as `DeviceConnection.installSignedApp` does.
//!
//! The upload is checked file by file before installing: installd accepts a
//! bundle with a sealed file missing and installs it without a word, and the
//! app then fails to open.

use std::path::{Path, PathBuf};

use idevice::afc::opcode::AfcFopenMode;
use idevice::afc::AfcClient;
use idevice::installation_proxy::InstallationProxyClient;
use idevice::misagent::MisagentClient;
use idevice::RsdService;

use crate::fail::{chain, Fail, Result};
use crate::tunnel::Connection;
use crate::ui;

const STAGING: &str = "/PublicStaging";
/// How much of a file is read from disk at a time before it goes up in AFC packets. Large enough that the
/// tunnel never waits for the disk, small enough that a 200 MB binary is never held whole in memory.
const UPLOAD_BLOCK: usize = 8 * 1024 * 1024;

/// One file or folder of the bundle, relative to its root.
#[derive(Debug, PartialEq)]
pub struct Entry {
    pub relative: String,
    pub is_dir: bool,
    pub size: u64,
}

/// Returns what went up, as "51.0 MB, 412 files".
pub async fn install(connection: &mut Connection, app_dir: &Path) -> Result<String> {
    let bundle_name = app_dir
        .file_name()
        .and_then(|n| n.to_str())
        .ok_or_else(|| {
            Fail::new(
                "The signed app has no folder name.",
                app_dir.display().to_string(),
            )
        })?;
    let remote_root = format!("{STAGING}/{bundle_name}");
    let entries = bundle_entries(app_dir).map_err(|e| {
        Fail::new(
            format!("Couldn't read {}.", app_dir.display()),
            e.to_string(),
        )
    })?;
    let total: u64 = entries.iter().map(|e| e.size).sum();
    let files = entries.iter().filter(|e| !e.is_dir).count();
    let size = format!("{:.1} MB, {files} files", total as f64 / 1_048_576.0);
    ui::status(&format!(
        "uploading {files} files ({:.1} MB)",
        total as f64 / 1_048_576.0
    ));

    let mut afc = AfcClient::connect_rsd(&mut connection.adapter, &mut connection.handshake)
        .await
        .map_err(|e| Fail::new("Couldn't open AFC on this iPhone.", chain(&e)))?;
    // Left from an earlier run, it would mix old files into this upload.
    let _ = afc.remove_all(remote_root.clone()).await;
    let _ = afc.mk_dir(STAGING).await;
    afc.mk_dir(remote_root.clone()).await.map_err(|e| {
        Fail::new(
            format!("Couldn't create {remote_root} on this iPhone."),
            chain(&e),
        )
    })?;

    let started = std::time::Instant::now();
    let mut sent: u64 = 0;
    for entry in &entries {
        let remote = format!("{remote_root}/{}", entry.relative);
        if entry.is_dir {
            afc.mk_dir(remote.clone())
                .await
                .map_err(|e| Fail::new(format!("Couldn't create {remote}."), chain(&e)))?;
            continue;
        }
        let mut file = afc
            .open(remote.clone(), AfcFopenMode::WrOnly)
            .await
            .map_err(|e| {
                Fail::new(
                    format!("Couldn't create {remote} on this iPhone."),
                    chain(&e),
                )
            })?;
        // Streamed in blocks instead of `fs::read` of the whole file: a 200 MB binary read whole is a 200 MB
        // allocation on a phone, and the upload waits for all of it before the first packet leaves. The AFC
        // traffic is byte for byte the same (1 MB packets inside `write_entire`); only the memory and the moment
        // the first packet leaves change.
        {
            use std::io::Read as _;
            let mut source = std::fs::File::open(app_dir.join(&entry.relative)).map_err(|e| {
                Fail::new(
                    format!("Couldn't read {}.", entry.relative),
                    e.to_string(),
                )
            })?;
            let mut block = vec![0u8; UPLOAD_BLOCK];
            loop {
                let mut filled = 0usize;
                while filled < block.len() {
                    match source.read(&mut block[filled..]) {
                        Ok(0) => break,
                        Ok(n) => filled += n,
                        Err(e) => {
                            return Err(Fail::new(
                                format!("Couldn't read {}.", entry.relative),
                                e.to_string(),
                            ))
                        }
                    }
                }
                if filled == 0 {
                    break;
                }
                let end = filled < block.len();
                file.write_entire(&block[..filled]).await.map_err(|e| {
                    Fail::new(
                        format!("The upload of {} broke off.", entry.relative),
                        chain(&e),
                    )
                })?;
                if end {
                    break;
                }
            }
        }
        file.close().await.map_err(|e| {
            Fail::new(
                format!("The upload of {} broke off.", entry.relative),
                chain(&e),
            )
        })?;
        sent += entry.size;
        ui::progress("uploaded", sent, total);
    }
    ui::progress("uploaded", total, total);
    ui::progress_end();
    ui::detail(&format!(
        "upload took {:.1} s",
        started.elapsed().as_secs_f64()
    ));

    // Every file, at its size: an incomplete bundle installs "fine".
    ui::status("checking every file arrived whole");
    let mut missing = Vec::new();
    for entry in entries.iter().filter(|e| !e.is_dir) {
        let remote = format!("{remote_root}/{}", entry.relative);
        match afc.get_file_info(remote).await {
            Ok(info) if info.size as u64 == entry.size => {}
            Ok(info) => missing.push(format!(
                "{} ({} of {} bytes)",
                entry.relative, info.size, entry.size
            )),
            Err(_) => missing.push(entry.relative.clone()),
        }
    }
    if !missing.is_empty() {
        return Err(Fail::new(
            format!(
                "{} files didn't arrive whole on the iPhone. Run sideloader again.",
                missing.len()
            ),
            missing.join(", "),
        ));
    }
    ui::ok("upload checked: every file arrived whole");

    let mut proxy =
        InstallationProxyClient::connect_rsd(&mut connection.adapter, &mut connection.handshake)
            .await
            .map_err(|e| {
                Fail::new(
                    "Couldn't reach installation_proxy on this iPhone.",
                    chain(&e),
                )
            })?;
    // Without PackageType Developer, installd never reads the embedded profile
    // and rejects the bundle with 0xe8008015.
    let mut options = plist::Dictionary::new();
    options.insert("PackageType".into(), "Developer".into());
    ui::status("installing");
    let installed = proxy
        .install_with_callback(
            remote_root.clone(),
            Some(plist::Value::Dictionary(options)),
            |(percent, _): (u64, ())| async move {
                ui::percent("installed", percent);
            },
            (),
        )
        .await;
    ui::progress_end();
    if let Err(e) = installed {
        let raw = chain(&e);
        return Err(Fail::new(install_advice(&raw), raw));
    }
    let _ = afc.remove_all(remote_root).await;
    Ok(size)
}

/// Installs one or more `.mobileprovision` files over `misagent` without
/// re-uploading the full IPA (the fast SideStore-style refresh path).
pub async fn install_profiles(connection: &mut Connection, paths: &[PathBuf]) -> Result<usize> {
    if paths.is_empty() {
        return Err(Fail::new("No provisioning profiles provided.", "empty profile list"));
    }
    let mut misagent = MisagentClient::connect_rsd(&mut connection.adapter, &mut connection.handshake)
        .await
        .map_err(|e| Fail::new("Couldn't open misagent on this iPhone.", chain(&e)))?;
    let mut count = 0usize;
    for path in paths {
        let data = tokio::fs::read(path).await.map_err(|e| {
            Fail::new(format!("Couldn't read profile {}", path.display()), e.to_string())
        })?;
        misagent.install(data).await.map_err(|e| {
            Fail::new(
                format!("Failed to install profile {}", path.display()),
                chain(&e),
            )
        })?;
        count += 1;
    }
    Ok(count)
}

pub async fn list_user_apps(connection: &mut Connection) -> Result<Vec<String>> {
    let mut proxy = InstallationProxyClient::connect_rsd(&mut connection.adapter, &mut connection.handshake)
        .await
        .map_err(|e| Fail::new("Couldn't open installation_proxy on this iPhone.", chain(&e)))?;
    let apps = proxy
        .get_apps(Some("User"), None)
        .await
        .map_err(|e| Fail::new("Couldn't list installed apps.", chain(&e)))?;
    let mut bundles: Vec<String> = apps.into_keys().collect();
    bundles.sort();
    Ok(bundles)
}

/// One line of `app-list` output: the bot reads it back field by field, so a
/// tab inside a display name becomes a space instead of an extra column.
pub fn app_line(bundle: &str, name: &str, system: bool, version: &str) -> String {
    format!(
        "APP\t{}\t{}\t{}\t{}",
        bundle,
        name.replace(['\t', '\n', '\r'], " ").trim(),
        if system { "system" } else { "user" },
        version
    )
}

/// Every app on this iPhone - Apple's own and the user's - with the name the
/// Home Screen shows and whether Apple ships it (#73). The Mini App's
/// "Системні" tab draws this; `list_user_apps` above stays as it is, because
/// the install path uses it to prove an app landed.
pub async fn list_all_apps(connection: &mut Connection) -> Result<Vec<(String, String, bool, String)>> {
    use idevice::services::core_device::AppServiceClient;
    let mut svc = AppServiceClient::connect_rsd(&mut connection.adapter, &mut connection.handshake)
        .await
        .map_err(|e| Fail::new("Couldn't open the app list service on this iPhone.", chain(&e)))?;
    // includeRemovableApps + includeDefaultApps: Apple's own apps, including
    // the ones iOS lets you delete. Hidden/internal/clip apps are left out.
    let apps = svc
        .list_apps(false, true, false, false, true)
        .await
        .map_err(|e| Fail::new("Couldn't read the app list.", chain(&e)))?;
    let mut out: Vec<(String, String, bool, String)> = apps
        .into_iter()
        .map(|a| {
            (
                a.bundle_identifier,
                if a.name.trim().is_empty() { String::new() } else { a.name },
                a.is_first_party,
                a.bundle_version.unwrap_or_default(),
            )
        })
        .collect();
    out.sort_by(|a, b| {
        (a.2, a.1.to_lowercase(), a.0.clone()).cmp(&(b.2, b.1.to_lowercase(), b.0.clone()))
    });
    Ok(out)
}

pub async fn uninstall_app(connection: &mut Connection, bundle: &str) -> Result<String> {    let mut proxy = InstallationProxyClient::connect_rsd(&mut connection.adapter, &mut connection.handshake)
        .await
        .map_err(|e| Fail::new("Couldn't open installation_proxy on this iPhone.", chain(&e)))?;
    let apps = proxy
        .get_apps(Some("User"), None)
        .await
        .map_err(|e| Fail::new("Couldn't list installed apps.", chain(&e)))?;
    let prefix = format!("{bundle}.");
    let target = if apps.contains_key(bundle) {
        bundle.to_string()
    } else if let Some(found) = apps.keys().find(|k| k.starts_with(&prefix)) {
        found.clone()
    } else {
        return Err(Fail::new(
            format!("App {bundle} is not installed on this iPhone."),
            "bundle not found in InstallationProxy",
        ));
    };
    proxy
        .uninstall(&target, None)
        .await
        .map_err(|e| Fail::new(format!("Couldn't uninstall {target}."), chain(&e)))?;
    Ok(target)
}

fn install_advice(raw: &str) -> String {
    let lower = raw.to_ascii_lowercase();
    // `Engine.isAppLimitError`'s two phrasings.
    if lower.contains("maximum number of installed apps")
        || lower.contains("maximum number of apps for free development profiles")
    {
        "This iPhone already has 3 apps signed with a free Apple Account. Delete one, then run sideloader again.".into()
    } else if lower.contains("0xe8008015") || lower.contains("provisioning") {
        "installd refused the provisioning profile. Run sideloader again; if it keeps failing, the \
         profile may not include this iPhone."
            .into()
    } else {
        "installd refused the app.".into()
    }
}

/// Every folder and file under `root`, each folder before what's in it, in a
/// stable order.
pub fn bundle_entries(root: &Path) -> std::io::Result<Vec<Entry>> {
    let mut out = Vec::new();
    walk(root, root, &mut out)?;
    Ok(out)
}

fn walk(root: &Path, dir: &Path, out: &mut Vec<Entry>) -> std::io::Result<()> {
    let mut children: Vec<PathBuf> = std::fs::read_dir(dir)?
        .map(|entry| entry.map(|e| e.path()))
        .collect::<std::io::Result<_>>()?;
    children.sort();
    for path in children {
        let relative = path
            .strip_prefix(root)
            .map_err(|e| std::io::Error::other(e.to_string()))?
            .to_string_lossy()
            .replace('\\', "/");
        // Follows symlinks: AFC uploads their contents as plain files.
        let meta = std::fs::metadata(&path)?;
        if meta.is_dir() {
            out.push(Entry {
                relative,
                is_dir: true,
                size: 0,
            });
            walk(root, &path, out)?;
        } else {
            out.push(Entry {
                relative,
                is_dir: false,
                size: meta.len(),
            });
        }
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn folders_come_before_their_files_and_sizes_add_up() {
        let root =
            std::env::temp_dir().join(format!("sideloader-bundle-{}/Demo.app", std::process::id()));
        let _ = std::fs::remove_dir_all(&root);
        std::fs::create_dir_all(root.join("Frameworks/Core.framework")).unwrap();
        std::fs::write(root.join("Info.plist"), b"1234").unwrap();
        std::fs::write(root.join("Demo"), vec![0u8; 100]).unwrap();
        std::fs::write(root.join("Frameworks/Core.framework/Core"), vec![0u8; 10]).unwrap();
        let entries = bundle_entries(&root).unwrap();
        let names: Vec<&str> = entries.iter().map(|e| e.relative.as_str()).collect();
        assert_eq!(
            names,
            [
                "Demo",
                "Frameworks",
                "Frameworks/Core.framework",
                "Frameworks/Core.framework/Core",
                "Info.plist"
            ]
        );
        assert_eq!(entries.iter().map(|e| e.size).sum::<u64>(), 114);
        let framework = names
            .iter()
            .position(|n| *n == "Frameworks/Core.framework")
            .unwrap();
        let inside = names
            .iter()
            .position(|n| *n == "Frameworks/Core.framework/Core")
            .unwrap();
        assert!(framework < inside);
    }

    #[test]
    fn install_refusals_get_advice() {
        assert!(
            install_advice("ApplicationVerificationFailed: 0xe8008015 profile")
                .contains("provisioning profile")
        );
        assert!(
            install_advice("This device has reached the maximum number of installed apps")
                .contains("3 apps")
        );
        assert!(install_advice("something else").contains("refused"));
    }

    /// #73: `app-list` rows are read by the Mini App's Системні tab.
    #[test]
    fn an_app_row_names_the_bundle_and_who_ships_it() {
        assert_eq!(
            app_line("com.apple.Preferences", "Налаштування", true, "1.0"),
            "APP\tcom.apple.Preferences\tНалаштування\tsystem\t1.0"
        );
        assert_eq!(
            app_line("com.kdt.livecontainer", "Live\tContainer", false, ""),
            "APP\tcom.kdt.livecontainer\tLive Container\tuser\t"
        );
    }
}
