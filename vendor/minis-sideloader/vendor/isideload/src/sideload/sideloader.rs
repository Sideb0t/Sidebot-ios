use crate::{
    dev::{
        app_groups::AppGroupsApi,
        app_ids::AppIdsApi,
        developer_session::DeveloperSession,
        devices::DevicesApi,
        teams::{DeveloperTeam, TeamsApi},
    },
    sideload::{
        TeamSelection,
        application::{Application, SpecialApp},
        builder::MaxCertsBehavior,
        cert_identity::CertificateIdentity,
        sign,
    },
    util::storage::SideloadingStorage,
};
#[cfg(feature = "install")]
use crate::util::device::IdeviceInfo;

use std::path::PathBuf;

use futures_util::future::{try_join, try_join3, try_join_all};
#[cfg(feature = "install")]
use idevice::provider::IdeviceProvider;
use rootcause::{option_ext::OptionExt, prelude::*};
use tracing::{info, warn};

/// Whether [`Sideloader::sign_app`] enables the Increased Memory Limit
/// capability on the app's App IDs before the profile is requested. The
/// profile then grants `com.apple.developer.kernel.increased-memory-limit`, and
/// the app is signed with it, which raises the memory iOS lets it use.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum MemoryLimit {
    /// Leave the App IDs as they are.
    Off,
    /// Enable Increased Memory Limit, and fail if Apple refuses: the app needs
    /// it (Madeira).
    Required,
    /// Enable Increased Memory Limit unless the app is an app store that
    /// refreshes itself (see `renews_own_app_id`); if Apple refuses, sign
    /// without it.
    Preferred,
    /// Preferred plus Extended Virtual Addressing and Increased Debugging
    /// Memory Limit — the three kernel entitlements an emulator or a heavy
    /// game needs. If Apple refuses the extra two, Increased Memory Limit is
    /// requested on its own; if that is refused too, the app is signed
    /// without any of them and the log says which part was lost.
    Extended,
}

impl MemoryLimit {
    /// The mode to use for an app that is `special`.
    fn for_app(self, special: Option<&SpecialApp>) -> MemoryLimit {
        match (self, special) {
            (MemoryLimit::Preferred, Some(app)) if renews_own_app_id(app) => MemoryLimit::Off,
            (limit, _) => limit,
        }
    }
}

/// The App Group identifiers an app needs, in the order they are registered.
/// The first is the app's primary group: it is the one written to
/// `ALTAppGroups`, the one a store computes its own paths from.
///
/// A SideStore or AltStore install gets its store's group, named
/// `group.<store bundle id>.<team id>` so two teams can never collide in
/// Apple's global App Group namespace. LiveContainer gets its own group first
/// and then SideStore's and AltStore's: that is what its Diagnose page checks
/// and what lets a LiveContainer host an embedded SideStore, whichever store
/// holds its guest apps (`LCSharedUtils.appGroupID` walks exactly these
/// candidates). Any other app gets one group of its own.
///
/// `bundle_id` is the app's main bundle identifier after `update_bundle_id`,
/// so it already ends in `.<team id>` the way these groups do.
pub fn app_group_ids(
    bundle_id: &str,
    special: Option<&SpecialApp>,
    team_id: &str,
) -> Vec<String> {
    let own = format!("group.{bundle_id}");
    let side_store = format!("group.com.SideStore.SideStore.{team_id}");
    let alt_store = format!("group.com.rileytestut.AltStore.{team_id}");
    match special {
        Some(SpecialApp::SideStoreLc) => vec![side_store],
        Some(SpecialApp::LiveContainer) => vec![own, side_store, alt_store],
        Some(SpecialApp::SideStore) => vec![side_store],
        Some(SpecialApp::AltStore) => vec![alt_store],
        Some(SpecialApp::StikStore) => vec![format!("group.app.stik.store.{team_id}")],
        None => vec![own],
    }
}

/// Whether `app` is an app store that refreshes itself. Once Apple expires its
/// App ID (7 days after it was registered, on a free team), it registers a new
/// one and refreshes by installing that App ID's profiles, without signing
/// itself again. LiveContainer on its own is refreshed by whatever installed it.
///
/// SideStore doesn't enable Increased Memory Limit on the App ID it registers
/// for a free team: SideSign's `Feature.freeFeatures` is App Groups and
/// Inter-App Audio only (SideStore issue #1616; the fix, SideSign PR #4, was
/// still unmerged on 2026-10-28, and SideStore's `develop` pins SideSign
/// 752d1ef). A SideStore signed with the entitlement, or a LiveContainer it
/// lives in, would then get profiles that grant less than its signature claims.
/// AltStore enables it again (AltSign b2c8861), and StikStore wasn't checked;
/// none of them needs the memory, so all four are left alone.
fn renews_own_app_id(app: &SpecialApp) -> bool {
    !matches!(app, SpecialApp::LiveContainer)
}

pub struct Sideloader {
    team_selection: TeamSelection,
    storage: Box<dyn SideloadingStorage>,
    dev_session: DeveloperSession,
    machine_name: String,
    apple_email: String,
    max_certs_behavior: MaxCertsBehavior,
    //extensions_behavior: ExtensionsBehavior,
    // Only `install_app` reads it.
    #[cfg_attr(not(feature = "install"), allow(dead_code))]
    delete_app_after_install: bool,
    team: Option<DeveloperTeam>,
}

impl Sideloader {
    /// Construct a new `Sideloader` instance with the provided configuration
    ///
    /// See [`crate::sideload::SideloaderBuilder`] for more details and a more convenient way to construct a `Sideloader`.
    pub fn new(
        dev_session: DeveloperSession,
        apple_email: String,
        team_selection: TeamSelection,
        max_certs_behavior: MaxCertsBehavior,
        machine_name: String,
        storage: Box<dyn SideloadingStorage>,
        //extensions_behavior: ExtensionsBehavior,
        delete_app_after_install: bool,
    ) -> Self {
        Sideloader {
            team_selection,
            storage,
            dev_session,
            machine_name,
            apple_email,
            max_certs_behavior,
            //extensions_behavior,
            delete_app_after_install,
            team: None,
        }
    }

    /// Sign the app at the provided path and return the path to the signed app bundle (in a temp dir). To sign and install, see [`Self::install_app`].
    ///
    /// `memory_limit` says whether the App IDs get Increased Memory Limit
    /// first (see [`MemoryLimit`]).
    /// `register_device` is a device's (name, UDID) to register with the team
    /// first, since the provisioning profile only covers registered devices.
    /// `pairing_file` is that device's RPPairing record, which goes encrypted
    /// into AltStore's bundle and is ignored for every other app.
    /// `app_group` is false for an app that renews its own profile (Madeira):
    /// its App IDs then get no app group, so that a new App ID it registers
    /// later, which comes with none, yields a profile that still covers it.
    #[allow(clippy::too_many_arguments)]
    pub async fn sign_app(
        &mut self,
        app_path: PathBuf,
        team: Option<DeveloperTeam>,
        memory_limit: MemoryLimit,
        app_group: bool,
        register_device: Option<(&str, &str)>,
        pairing_file: Option<&[u8]>,
    ) -> Result<(PathBuf, Option<SpecialApp>), Report> {
        let team = match team {
            Some(t) => t,
            None => self.get_team().await?,
        };

        // Requests that don't depend on each other go out together, each on its
        // own copy of the developer session. Anisette headers are fetched once
        // first, so every copy reuses them instead of asking the server again.
        self.dev_session
            .get_headers()
            .await
            .context("Failed to get anisette headers")?;
        let mut device_session = self.dev_session.clone();
        let mut cert_session = self.dev_session.clone();
        let mut app_id_session = self.dev_session.clone();
        let mut group_session = self.dev_session.clone();

        let registration = async {
            if let Some((name, udid)) = register_device
                && let Err(e) = device_session
                    .ensure_device_registered(&team, name, udid, None)
                    .await
            {
                bail!("device registration failed for UDID {udid}: {e}");
            }
            Ok::<(), Report>(())
        };

        let certificate = async {
            Ok::<_, Report>(
                CertificateIdentity::retrieve(
                    &self.machine_name,
                    &self.apple_email,
                    &mut cert_session,
                    &team,
                    self.storage.as_ref(),
                    &self.max_certs_behavior,
                )
                .await
                .context("Failed to retrieve certificate identity")?,
            )
        };

        // Extracting the archive is blocking work, so it runs off this task and
        // the requests above keep moving meanwhile.
        let bundle = async {
            let mut app = tokio::task::spawn_blocking(move || Application::new(app_path))
                .await
                .map_err(|e| report!("Failed to open application archive: {e}"))??;
            let special = app.get_special_app();
            let wanted_memory_limit = memory_limit;
            let memory_limit = wanted_memory_limit.for_app(special.as_ref());
            if memory_limit != wanted_memory_limit
                && let Some(special) = &special
            {
                info!("Leaving Increased Memory Limit off: {special} renews its own App ID");
            }

            let main_bundle_id = app.main_bundle_id()?;
            let main_app_name = app.main_app_name()?;
            let main_app_id_str = format!("{}.{}", main_bundle_id, team.team_id);
            app.update_bundle_id(&main_bundle_id, &main_app_id_str)?;

            let group_identifiers = if app_group {
                app_group_ids(&main_app_id_str, special.as_ref(), &team.team_id)
            } else {
                Vec::new()
            };
            let group_identifier = group_identifiers.first().cloned().unwrap_or_default();

            let (mut app_ids, app_groups) = try_join(
                app.register_app_ids(&mut app_id_session, &team),
                async {
                    let mut groups = Vec::with_capacity(group_identifiers.len());
                    for (index, identifier) in group_identifiers.iter().enumerate() {
                        // Apple takes the group's identifier as its name; the
                        // app's own name is used for the first so the portal
                        // list reads like the app.
                        let name = if index == 0 {
                            main_app_name.as_str()
                        } else {
                            identifier.as_str()
                        };
                        match group_session
                            .ensure_app_group(&team, name, identifier, None)
                            .await
                        {
                            Ok(group) => groups.push(group),
                            // The app's own group is required; a store group
                            // LiveContainer also reads (SideStore's, AltStore's)
                            // is best effort: a team that can't create one still
                            // gets its app signed, as before this change.
                            Err(_) if index > 0 => warn!(
                                "Couldn't create the extra app group {identifier}; continuing \
                                 without it"
                            ),
                            Err(e) => return Err(e),
                        }
                    }
                    Ok::<_, Report>(groups)
                },
            )
            .await?;

            let main_app_id = app_ids
                .iter()
                .find(|app_id| app_id.identifier == main_app_id_str)
                .cloned()
                .ok_or_else(|| {
                    report!(
                        "Main app ID {} not found in registered app IDs",
                        main_app_id_str
                    )
                })?;

            // Each App ID is configured on its own session, all at once.
            try_join_all(app_ids.iter_mut().map(|app_id| {
                let mut session = app_id_session.clone();
                let (team, app_groups) = (&team, &app_groups);
                async move {
                    if !app_groups.is_empty() {
                        app_id.ensure_group_feature(&mut session, team).await?;
                        for (index, group) in app_groups.iter().enumerate() {
                            match session.assign_app_group(team, group, app_id, None).await {
                                Ok(()) => {}
                                // Assigned in order, the app's own group first:
                                // an extra store group that Apple refuses must
                                // not cost the install.
                                Err(_) if index > 0 => warn!(
                                    "Couldn't assign the extra app group {}; continuing without it",
                                    group.identifier
                                ),
                                Err(e) => return Err(e),
                            }
                        }
                    }
                    if memory_limit != MemoryLimit::Off {
                        let caps: &[&str] = if memory_limit == MemoryLimit::Extended {
                            &[
                                "INCREASED_MEMORY_LIMIT",
                                "INCREASED_MEMORY_LIMIT_DEBUGGING",
                                "EXTENDED_VIRTUAL_ADDRESSING",
                            ]
                        } else {
                            &["INCREASED_MEMORY_LIMIT"]
                        };
                        match session.add_memory_capabilities(team, app_id, caps).await {
                            Ok(()) => {
                                info!(
                                    "Memory entitlements enabled for {}: {}",
                                    app_id.identifier,
                                    caps.join(", ")
                                )
                            }
                            Err(e) if memory_limit == MemoryLimit::Extended => {
                                warn!(
                                    "Couldn't enable Extended Virtual Addressing / Increased Debugging Memory Limit for {}; trying Increased Memory Limit alone: {e}",
                                    app_id.identifier
                                );
                                match session.add_increased_memory_limit(team, app_id).await {
                                    Ok(()) => info!(
                                        "Increased Memory Limit enabled for {} (the extended pair was refused)",
                                        app_id.identifier
                                    ),
                                    Err(e2) => warn!(
                                        "Couldn't enable Increased Memory Limit for {}, signing without it: {e2}",
                                        app_id.identifier
                                    ),
                                }
                            }
                            Err(e) if memory_limit == MemoryLimit::Preferred => warn!(
                                "Couldn't enable Increased Memory Limit for {}, signing without it: {e}",
                                app_id.identifier
                            ),
                            Err(e) => return Err(e),
                        }
                    }
                    Ok::<(), Report>(())
                }
            }))
            .await?;

            info!("App IDs configured");
            Ok::<_, Report>((app, special, group_identifier, main_app_id))
        };

        let ((), cert_identity, (mut app, special, group_identifier, main_app_id)) =
            try_join3(registration, certificate, bundle).await?;

        // The profile has to come after the device and App IDs are set up; the
        // certificate goes into the bundle meanwhile.
        let dev_session = &mut self.dev_session;
        let ((), provisioning_profile) = try_join(
            async {
                app.apply_special_app_behavior(
                    &special,
                    &group_identifier,
                    &cert_identity,
                    register_device.map(|(_, udid)| udid),
                    pairing_file,
                )
                .await
                .context("Failed to modify app bundle")?;
                Ok::<(), Report>(())
            },
            async {
                let profile = dev_session
                    .download_team_provisioning_profile(&team, &main_app_id, None)
                    .await?;
                info!("Acquired provisioning profile");
                Ok::<_, Report>(profile)
            },
        )
        .await?;

        app.bundle.write_info()?;
        for ext in app.bundle.app_extensions_mut() {
            ext.write_info()?;
        }
        for ext in app.bundle.frameworks_mut() {
            ext.write_info()?;
        }

        // `sign` writes embedded.mobileprovision into the app and each .appex
        // as it signs them, since the profile is sealed into CodeResources.
        // Hosts read an extension's copy back: AltStore-family apps reject an
        // extension without one.
        sign::sign(
            &mut app,
            &cert_identity,
            &provisioning_profile,
            &special,
            &team,
        )
        .context("Failed to sign app")?;

        info!("App signed!");

        Ok((app.bundle.bundle_dir.clone(), special))
    }

    #[cfg(feature = "install")]
    /// Sign and install an app to a device. `memory_limit` and `pairing_file`
    /// are as for [`Self::sign_app`].
    pub async fn install_app(
        &mut self,
        device_provider: &impl IdeviceProvider,
        app_path: PathBuf,
        memory_limit: MemoryLimit,
        pairing_file: Option<&[u8]>,
    ) -> Result<Option<SpecialApp>, Report> {
        let device_info = IdeviceInfo::from_device(device_provider).await?;

        let team = self.get_team().await?;
        let (signed_app_path, special_app) = self
            .sign_app(
                app_path,
                Some(team),
                memory_limit,
                true,
                Some((&device_info.name, &device_info.udid)),
                pairing_file,
            )
            .await?;

        info!("Transferring App...");

        crate::sideload::install::install_app(device_provider, &signed_app_path, |progress| {
            info!("Installing: {}%", progress);
        })
        .await
        .context("Failed to install app on device")?;

        if self.delete_app_after_install
            && let Err(e) = tokio::fs::remove_dir_all(signed_app_path).await
        {
            tracing::warn!("Failed to remove temporary signed app file: {}", e);
        }

        Ok(special_app)
    }

    /// Get the developer team according to the configured team selection behavior
    pub async fn get_team(&mut self) -> Result<DeveloperTeam, Report> {
        if let Some(team) = &self.team {
            return Ok(team.clone());
        }
        let teams = self.dev_session.list_teams().await?;
        let team = match teams.len() {
            0 => {
                bail!("No developer teams available")
            }
            1 => teams.into_iter().next().ok_or_report()?,
            _ => {
                info!(
                    "Multiple developer teams found, {} as per configuration",
                    self.team_selection
                );
                match &self.team_selection {
                    TeamSelection::First => teams.into_iter().next().ok_or_report()?,
                    TeamSelection::PromptOnce(prompt_fn)
                    | TeamSelection::PromptAlways(prompt_fn) => {
                        let selection =
                            prompt_fn(&teams).ok_or_else(|| report!("No team selected"))?;
                        teams
                            .into_iter()
                            .find(|t| t.team_id == selection)
                            .ok_or_else(|| report!("No team found with ID {}", selection))?
                    }
                }
            }
        };
        if !matches!(&self.team_selection, TeamSelection::PromptAlways(_)) {
            self.team = Some(team.clone());
        }
        Ok(team)
    }

    /// Use `team` without asking Apple, for a caller that has already listed the
    /// teams and picked one as the team selection would.
    pub fn set_team(&mut self, team: DeveloperTeam) {
        self.team = Some(team);
    }

    pub fn get_dev_session(&mut self) -> &mut DeveloperSession {
        &mut self.dev_session
    }

    pub fn get_email(&self) -> &str {
        &self.apple_email
    }
}

#[cfg(test)]
mod tests {
    use super::{MemoryLimit, SpecialApp, app_group_ids};

    const TEAM: &str = "TEAMID1234";

    /// The group a store reads its own paths from is always the first one, and
    /// two teams can never share an identifier because it ends in the team id.
    #[test]
    fn each_app_gets_the_groups_it_reads() {
        let id = |s: &str| format!("{s}.{TEAM}");
        assert_eq!(
            app_group_ids(&id("com.SideStore.SideStore"), Some(&SpecialApp::SideStore), TEAM),
            ["group.com.SideStore.SideStore.TEAMID1234"]
        );
        assert_eq!(
            app_group_ids(&id("com.rileytestut.AltStore"), Some(&SpecialApp::AltStore), TEAM),
            ["group.com.rileytestut.AltStore.TEAMID1234"]
        );
        assert_eq!(
            app_group_ids(&id("app.stik.store"), Some(&SpecialApp::StikStore), TEAM),
            ["group.app.stik.store.TEAMID1234"]
        );
        // SideStore living in LiveContainer: its own group only, since that is
        // the one SideStore inside it opens.
        assert_eq!(
            app_group_ids(&id("com.kdt.livecontainer"), Some(&SpecialApp::SideStoreLc), TEAM),
            ["group.com.SideStore.SideStore.TEAMID1234"]
        );
        // LiveContainer on its own: its own group first, then both stores', as
        // its Diagnose page walks them (LCSharedUtils.appGroupID).
        assert_eq!(
            app_group_ids(&id("com.kdt.livecontainer"), Some(&SpecialApp::LiveContainer), TEAM),
            [
                "group.com.kdt.livecontainer.TEAMID1234",
                "group.com.SideStore.SideStore.TEAMID1234",
                "group.com.rileytestut.AltStore.TEAMID1234",
            ]
        );
        // Everything else gets one group of its own, as before.
        assert_eq!(
            app_group_ids(&id("com.example.app"), None, TEAM),
            ["group.com.example.app.TEAMID1234"]
        );
    }

    #[test]
    fn memory_limit_leaves_out_the_app_stores_that_refresh_themselves() {
        use MemoryLimit::{Off, Preferred, Required};
        let stores = [
            SpecialApp::SideStore,
            SpecialApp::SideStoreLc,
            SpecialApp::AltStore,
            SpecialApp::StikStore,
        ];
        for store in &stores {
            assert_eq!(Preferred.for_app(Some(store)), Off, "{store}");
            // An app that needs it gets it, whatever it is.
            assert_eq!(Required.for_app(Some(store)), Required, "{store}");
            assert_eq!(Off.for_app(Some(store)), Off, "{store}");
        }
        assert_eq!(Preferred.for_app(Some(&SpecialApp::LiveContainer)), Preferred);
        for limit in [Off, Required, Preferred] {
            assert_eq!(limit.for_app(None), limit);
        }
    }
}
