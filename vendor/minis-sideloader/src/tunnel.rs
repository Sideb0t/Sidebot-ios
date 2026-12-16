//! Step 3: the tunnel, opened the way SideInstaller opens it
//! (`tunnel_create_rppairing_multihost` in ../SideInstaller/rust-core/vendor/idevice-ffi):
//!
//! ```text
//! 10.7.0.1:49152 (RPPairing) → pair-verify → createListener
//!   → TLS-PSK → CDTunnel → software TCP stack → RSD → services
//! ```
//!
//! LocalDevVPN sends 10.7.0.1 back to this iPhone, and the iPhone opens the
//! tunnel listener on the same address, so there is one host to dial.

use std::net::{IpAddr, SocketAddr};
use std::path::Path;
use std::time::Duration;

use idevice::lockdown::LockdownClient;
use idevice::remote_pairing::{
    connect_tls_psk_tunnel_native, RemotePairingClient, RpPairingFile, RpPairingSocket,
};
use idevice::rsd::RsdHandshake;
use idevice::tcp::adapter::Adapter;
use idevice::tcp::handle::AdapterHandle;
use idevice::RsdService;
use tokio::net::TcpStream;
use tokio::time::timeout;

use crate::fail::{chain, Fail, Result};
use crate::ui;

/// The name this host gives in its messages to the device.
const HOSTNAME: &str = "sideloader";

/// A tunnel with its RSD handshake: what every service connects through.
pub struct Connection {
    pub adapter: AdapterHandle,
    pub handshake: RsdHandshake,
    _tunnel_fwd: Option<std::process::Child>,
}

impl Drop for Connection {
    fn drop(&mut self) {
        if let Some(mut child) = self._tunnel_fwd.take() {
            let _ = child.kill();
            let _ = child.wait();
        }
    }
}

pub struct DeviceInfo {
    pub name: String,
    pub product_type: String,
    pub ios_version: String,
    pub udid: String,
}

/// Pair-verify with the file at `path`, and nothing more: does this iPhone
/// still trust it?
pub async fn verify(addr: SocketAddr, path: &Path) -> Result<()> {
    let mut file = read_pairing(path).await?;
    pair_verified(addr, &mut file).await.map(|_| ())
}

/// The whole tunnel.
pub async fn open(addr: SocketAddr, path: &Path) -> Result<Connection> {
    let mut file = read_pairing(path).await?;
    let mut rpc = pair_verified(addr, &mut file).await?;

    let port = step(
        "asking the iPhone for a tunnel listener",
        15,
        rpc.create_tcp_listener(),
    )
    .await?;
    ui::detail(&format!("tunnel listener on port {port}"));
    let _tunnel_fwd = if let Ok(tc) = std::env::var("SB_TAILCAT_ADDR") {
        let tc = tc.trim().to_string();
        if tc.is_empty() {
            None
        } else {
            let bin = std::env::var("SB_TAILCAT_BIN").unwrap_or_else(|_| "tailcat".into());
            let mapping = format!("{port}:10.7.0.1:{port}");
            ui::activity("forwarding tunnel port via tailcat");
            let log_file = std::fs::File::create("/tmp/tailcat_fwd.log").ok();
            let stdout = log_file
                .as_ref()
                .and_then(|f| f.try_clone().ok())
                .map(std::process::Stdio::from)
                .unwrap_or_else(std::process::Stdio::null);
            let stderr = log_file
                .map(std::process::Stdio::from)
                .unwrap_or_else(std::process::Stdio::null);
            let child = std::process::Command::new(&bin)
                .args(["forward", &tc, &mapping])
                .stdin(std::process::Stdio::null())
                .stdout(stdout)
                .stderr(stderr)
                .spawn()
                .map_err(|e| {
                    Fail::new(
                        format!("Couldn't start `{bin}` to forward tunnel port {port}."),
                        e.to_string(),
                    )
                })?;
            Some(child)
        }
    } else {
        None
    };
    ui::activity("connecting to the tunnel listener");
    let stream = {
        let start = std::time::Instant::now();
        loop {
            match TcpStream::connect((addr.ip(), port)).await {
                Ok(s) => break s,
                Err(_) if start.elapsed() < Duration::from_secs(10) => {
                    tokio::time::sleep(Duration::from_millis(150)).await;
                }
                Err(e) => {
                    return Err(Fail::new(
                        format!(
                            "The iPhone opened a tunnel port but {}:{port} can't be reached.",
                            addr.ip()
                        ),
                        e.to_string(),
                    ))
                }
            }
        }
    };
    let tunnel = step(
        "starting the encrypted tunnel",
        20,
        connect_tls_psk_tunnel_native(stream, rpc.encryption_key()),
    )
    .await?;
    let client_ip: IpAddr = tunnel.info.client_address.parse().map_err(|e| {
        Fail::new(
            "The tunnel reported an address sideloader can't read.",
            format!("{e}"),
        )
    })?;
    let server_ip: IpAddr = tunnel.info.server_address.parse().map_err(|e| {
        Fail::new(
            "The tunnel reported an address sideloader can't read.",
            format!("{e}"),
        )
    })?;
    let mtu = tunnel.info.mtu as usize;
    let rsd_port = tunnel.info.server_rsd_port;
    ui::detail(&format!(
        "tunnel up: {client_ip} → {server_ip}, MTU {mtu}, RSD on {rsd_port}"
    ));

    let mut adapter = Adapter::new(Box::new(tunnel.into_inner()), client_ip, server_ip);
    adapter.set_mss(mtu.saturating_sub(60));
    let mut adapter = adapter.to_async_handle();
    ui::activity("reaching RSD inside the tunnel");
    let rsd = match timeout(Duration::from_secs(15), adapter.connect(rsd_port)).await {
        Ok(Ok(s)) => s,
        Ok(Err(e)) => {
            return Err(Fail::new(
                "The tunnel came up, but RSD inside it didn't answer.",
                e.to_string(),
            ))
        }
        Err(_) => {
            return Err(Fail::new(
                "The tunnel came up, but RSD inside it didn't answer.",
                "timed out",
            ))
        }
    };
    let handshake = step("reading the iPhone's services", 15, RsdHandshake::new(rsd)).await?;
    ui::detail(&format!(
        "RSD: {} services, protocol {}",
        handshake.services.len(),
        handshake.protocol_version
    ));
    Ok(Connection { adapter, handshake, _tunnel_fwd })
}

impl Connection {
    /// Name, model, iOS version and UDID, from lockdownd inside the tunnel.
    pub async fn describe(&mut self) -> Result<DeviceInfo> {
        let mut lockdown = step(
            "asking lockdownd about this iPhone",
            15,
            LockdownClient::connect_rsd(&mut self.adapter, &mut self.handshake),
        )
        .await?;
        let values = step(
            "asking lockdownd about this iPhone",
            15,
            lockdown.get_value(None, None),
        )
        .await?;
        let field = |key: &str| {
            values
                .as_dictionary()
                .and_then(|d| d.get(key))
                .and_then(|v| v.as_string())
                .map(str::to_string)
        };
        // RSD's own properties carry the UDID too, if lockdownd leaves it out.
        let udid = field("UniqueDeviceID").or_else(|| {
            self.handshake
                .properties
                .get("UniqueDeviceID")
                .and_then(|v| v.as_string())
                .map(str::to_string)
        });
        let udid = udid.ok_or_else(|| {
            Fail::new(
                "This iPhone didn't say its UDID, which signing needs.",
                "no UniqueDeviceID from lockdownd or RSD",
            )
        })?;
        Ok(DeviceInfo {
            name: field("DeviceName").unwrap_or_else(|| "iPhone".into()),
            product_type: field("ProductType").unwrap_or_else(|| "iPhone".into()),
            ios_version: field("ProductVersion").unwrap_or_else(|| "?".into()),
            udid,
        })
    }
}

async fn read_pairing(path: &Path) -> Result<RpPairingFile> {
    RpPairingFile::read_from_file(path).await.map_err(|e| {
        Fail::new(
            format!(
                "Couldn't read the pairing file at {}. Pair again with the pairing helper in rootshell, then run the sideloader again.",
                path.display()
            ),
            chain(&e),
        )
    })
}

/// Connect to the RPPairing listener and pair-verify, without the fallback to
/// pair-setup that `RemotePairingClient::connect` takes: the device refuses a
/// computer-initiated pair-setup, so it would only hang up.
async fn pair_verified(
    addr: SocketAddr,
    file: &mut RpPairingFile,
) -> Result<RemotePairingClient<RpPairingSocket<TcpStream>>> {
    let stream = match timeout(Duration::from_secs(10), TcpStream::connect(addr)).await {
        Ok(Ok(s)) => s,
        Ok(Err(e)) => return Err(Fail::new(
            format!(
                "Couldn't reach this iPhone at {addr}. Connect LocalDevVPN, and check Wi-Fi is on."
            ),
            e.to_string(),
        )),
        Err(_) => {
            return Err(Fail::new(
                format!("Nothing answered at {addr}. Connect LocalDevVPN, and check Wi-Fi is on."),
                "connect timed out",
            ))
        }
    };
    let mut rpc = RemotePairingClient::new(RpPairingSocket::new(stream), HOSTNAME);
    step("greeting the iPhone", 10, rpc.attempt_pair_verify()).await?;
    ui::activity("checking the pairing with it");
    match timeout(Duration::from_secs(15), rpc.validate_pairing(file)).await {
        Ok(Ok(())) => Ok(rpc),
        Ok(Err(e)) => Err(Fail::new(
            "This iPhone doesn't accept the pairing file (it was removed in Settings, or the \
             iPhone was reset). Pair again with the pairing helper in rootshell, then run the sideloader again.",
            chain(&e),
        )),
        Err(_) => Err(Fail::new(
            "The iPhone stopped answering while checking the pairing.",
            "pair-verify timed out",
        )),
    }
}

/// Await `future` for up to `secs`, showing `what` on the live screen while
/// it runs, and naming it if it fails or runs out.
pub async fn step<T, E: std::error::Error>(
    what: &str,
    secs: u64,
    future: impl std::future::Future<Output = std::result::Result<T, E>>,
) -> Result<T> {
    ui::activity(what);
    match timeout(Duration::from_secs(secs), future).await {
        Ok(Ok(v)) => Ok(v),
        Ok(Err(e)) => Err(Fail::new(format!("Failed while {what}."), chain(&e))),
        Err(_) => Err(Fail::new(
            format!("Timed out while {what}."),
            format!("no answer within {secs} s"),
        )),
    }
}
