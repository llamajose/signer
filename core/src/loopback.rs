//! Built-in loopback for the free WireGuard app, and a connection probe.
//!
//! iOS won't let an app connect to its own lockdownd/remotepairingd directly.
//! A VPN that hands packets for 10.7.0.1 back to the phone makes those
//! connections look like they come from a computer. LocalDevVPN did that by
//! itself; the WireGuard app can't, so Signer runs the other end of the tunnel:
//! a userspace WireGuard peer on 127.0.0.1:51820 (boringtun) that swaps the
//! source and destination address of every packet and sends it straight back.
//!
//! The WireGuard app gets a one-time config: interface 10.7.0.10, peer
//! 127.0.0.1:51820, AllowedIPs 10.7.0.1/32. It only works while Signer is
//! running and only on Wi-Fi (iOS doesn't route a VPN to 127.0.0.1 on cellular).

use std::net::{IpAddr, Ipv4Addr, SocketAddr};
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use base64::Engine;
use boringtun::noise::{Tunn, TunnResult};
use boringtun::x25519::{PublicKey, StaticSecret};
use tokio::net::{TcpStream, UdpSocket};

use crate::{CoreError, core};

pub(crate) const LISTEN: SocketAddr = SocketAddr::new(IpAddr::V4(Ipv4Addr::LOCALHOST), 51820);
const DEVICE: Ipv4Addr = Ipv4Addr::new(10, 7, 0, 1);
const PHONE_ADDRESS: &str = "10.7.0.10/32";

static RUNNING: AtomicBool = AtomicBool::new(false);
/// Unix seconds of the last packet from the WireGuard app (0 = never).
static LAST_PACKET: AtomicU64 = AtomicU64::new(0);

#[derive(Debug, Clone, uniffi::Record)]
pub struct LoopbackStatus {
    /// The UDP server is listening.
    pub running: bool,
    /// Seconds since the WireGuard app last sent anything, if it ever did.
    pub seconds_since_packet: Option<u64>,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct ConnectionProbe {
    /// lockdownd answered on 10.7.0.1:62078.
    pub lockdown: bool,
    /// remotepairingd answered on 10.7.0.1:49152.
    pub remote_pairing: bool,
}

struct Keys {
    server: StaticSecret,
    client: StaticSecret,
}

fn b64() -> base64::engine::GeneralPurpose {
    base64::engine::general_purpose::STANDARD
}

fn random_key() -> Result<[u8; 32], CoreError> {
    use ring::rand::SecureRandom;
    let mut bytes = [0u8; 32];
    ring::rand::SystemRandom::new()
        .fill(&mut bytes)
        .map_err(|_| CoreError::internal("Couldn't generate a WireGuard key."))?;
    Ok(bytes)
}

/// Keys are created once and kept, so the WireGuard config only needs importing once.
fn keys() -> Result<Keys, CoreError> {
    let path = core()?.storage_dir.join("loopback-keys");
    let parse = |text: &str| -> Option<Keys> {
        let mut lines = text.lines();
        let decode = |line: Option<&str>| -> Option<[u8; 32]> { b64().decode(line?.trim()).ok()?.try_into().ok() };
        Some(Keys { server: StaticSecret::from(decode(lines.next())?), client: StaticSecret::from(decode(lines.next())?) })
    };
    if let Some(keys) = std::fs::read_to_string(&path).ok().as_deref().and_then(parse) {
        return Ok(keys);
    }
    let (server, client) = (random_key()?, random_key()?);
    std::fs::write(&path, format!("{}\n{}\n", b64().encode(server), b64().encode(client))).map_err(CoreError::internal)?;
    Ok(Keys { server: StaticSecret::from(server), client: StaticSecret::from(client) })
}

/// The config to import into the WireGuard app.
#[uniffi::export]
pub fn loopback_config() -> Result<String, CoreError> {
    let keys = keys()?;
    let server_public = PublicKey::from(&keys.server);
    Ok(format!(
        "[Interface]\nPrivateKey = {}\nAddress = {PHONE_ADDRESS}\n\n[Peer]\nPublicKey = {}\nAllowedIPs = {DEVICE}/32\nEndpoint = {LISTEN}\n",
        b64().encode(keys.client.to_bytes()),
        b64().encode(server_public.as_bytes()),
    ))
}

#[uniffi::export]
pub fn loopback_status() -> LoopbackStatus {
    let last = LAST_PACKET.load(Ordering::Relaxed);
    LoopbackStatus {
        running: RUNNING.load(Ordering::Relaxed),
        seconds_since_packet: (last > 0).then(|| now().saturating_sub(last)),
    }
}

fn now() -> u64 {
    SystemTime::now().duration_since(UNIX_EPOCH).map(|d| d.as_secs()).unwrap_or(0)
}

/// Starts the loopback server if it isn't running. Safe to call often (app
/// launch, every return to the foreground): after a suspension the old socket
/// is usually dead, so it rebinds.
#[uniffi::export]
pub fn start_loopback() -> Result<(), CoreError> {
    if RUNNING.swap(true, Ordering::SeqCst) {
        return Ok(());
    }
    let keys = match keys() {
        Ok(keys) => keys,
        Err(e) => {
            RUNNING.store(false, Ordering::SeqCst);
            return Err(e);
        }
    };
    core()?.runtime.spawn(async move {
        if let Err(e) = serve(keys).await {
            tracing::warn!("WireGuard loopback stopped: {e}");
        }
        RUNNING.store(false, Ordering::SeqCst);
    });
    Ok(())
}

async fn serve(keys: Keys) -> std::io::Result<()> {
    let socket = Arc::new(UdpSocket::bind(LISTEN).await?);
    tracing::info!("WireGuard loopback listening on {LISTEN}");
    let client_public = PublicKey::from(&keys.client);
    let tunnel = Arc::new(Mutex::new(Tunn::new(keys.server, client_public, None, None, 0, None)));
    let peer: Arc<Mutex<Option<SocketAddr>>> = Arc::new(Mutex::new(None));

    // Handshake retries, keepalives and rekeys.
    let timers = {
        let (socket, tunnel, peer) = (socket.clone(), tunnel.clone(), peer.clone());
        tokio::spawn(async move {
            let mut out = vec![0u8; 2048];
            loop {
                tokio::time::sleep(Duration::from_millis(250)).await;
                let packet = {
                    let mut tunn = tunnel.lock().unwrap();
                    match tunn.update_timers(&mut out) {
                        TunnResult::WriteToNetwork(p) => Some(p.to_vec()),
                        _ => None,
                    }
                };
                let to = *peer.lock().unwrap();
                if let (Some(p), Some(to)) = (packet, to) {
                    let _ = socket.send_to(&p, to).await;
                }
            }
        })
    };

    let mut datagram = vec![0u8; 65_535];
    let mut plain = vec![0u8; 65_535];
    let mut out = vec![0u8; 65_535 + 64];
    let result = loop {
        let (len, from) = match socket.recv_from(&mut datagram).await {
            Ok(v) => v,
            Err(e) => break Err(e),
        };
        LAST_PACKET.store(now(), Ordering::Relaxed);
        *peer.lock().unwrap() = Some(from);

        // Everything the tunnel wants sent back, collected outside the lock.
        let mut replies: Vec<Vec<u8>> = Vec::new();
        {
            let mut tunn = tunnel.lock().unwrap();
            match tunn.decapsulate(Some(from.ip()), &datagram[..len], &mut plain) {
                TunnResult::WriteToNetwork(p) => {
                    replies.push(p.to_vec());
                    // Flush anything queued behind the handshake.
                    while let TunnResult::WriteToNetwork(p) = tunn.decapsulate(None, &[], &mut plain) {
                        replies.push(p.to_vec());
                    }
                }
                TunnResult::WriteToTunnelV4(packet, _) => {
                    if reflect(packet) {
                        if let TunnResult::WriteToNetwork(p) = tunn.encapsulate(packet, &mut out) {
                            replies.push(p.to_vec());
                        }
                    }
                }
                TunnResult::Err(e) => tracing::debug!("WireGuard loopback: {e:?}"),
                _ => {}
            }
        }
        for reply in replies {
            let _ = socket.send_to(&reply, from).await;
        }
    };
    timers.abort();
    result
}

/// Swaps source and destination of an IPv4 packet headed to 10.7.0.1, so it
/// comes back as if 10.7.0.1 sent it. IP and TCP/UDP checksums are sums over
/// both addresses, so swapping them leaves the checksums valid.
fn reflect(packet: &mut [u8]) -> bool {
    if packet.len() < 20 || packet[0] >> 4 != 4 || packet[16..20] != DEVICE.octets() {
        return false;
    }
    for i in 0..4 {
        packet.swap(12 + i, 16 + i);
    }
    true
}

/// Checks whether this iPhone answers on 10.7.0.1 right now, whatever loops it
/// back (LocalDevVPN, the WireGuard loopback, a proxy app with a 10.7.0.1 route).
#[uniffi::export]
pub async fn probe_connection() -> ConnectionProbe {
    async fn open(port: u16) -> bool {
        matches!(
            tokio::time::timeout(Duration::from_millis(2500), TcpStream::connect((DEVICE, port))).await,
            Ok(Ok(_))
        )
    }
    let Ok(core) = core() else { return ConnectionProbe { lockdown: false, remote_pairing: false } };
    let handle = core.runtime.spawn(async { tokio::join!(open(62078), open(49152)) });
    match handle.await {
        Ok((lockdown, remote_pairing)) => ConnectionProbe { lockdown, remote_pairing },
        Err(_) => ConnectionProbe { lockdown: false, remote_pairing: false },
    }
}

#[cfg(test)]
mod tests {
    use super::reflect;

    #[test]
    fn swaps_addresses_for_the_device_only() {
        let mut packet = [0u8; 40];
        packet[0] = 0x45;
        packet[12..16].copy_from_slice(&[10, 7, 0, 10]);
        packet[16..20].copy_from_slice(&[10, 7, 0, 1]);
        assert!(reflect(&mut packet));
        assert_eq!(&packet[12..16], &[10, 7, 0, 1]);
        assert_eq!(&packet[16..20], &[10, 7, 0, 10]);
        // Already reflected (now headed to 10.7.0.10): left alone.
        assert!(!reflect(&mut packet));
    }

    /// Full WireGuard round trip against the server: handshake, then a packet to
    /// 10.7.0.1 must come back with the addresses swapped.
    #[test]
    fn round_trip_through_server() {
        use super::*;
        let rt = tokio::runtime::Runtime::new().unwrap();
        rt.block_on(async {
            let server = StaticSecret::from(random_key().unwrap());
            let client = StaticSecret::from(random_key().unwrap());
            let server_public = PublicKey::from(&server);
            tokio::spawn(serve(Keys { server, client: client.clone() }));
            tokio::time::sleep(Duration::from_millis(200)).await;

            let socket = UdpSocket::bind("127.0.0.1:0").await.unwrap();
            let mut tunn = Tunn::new(client, server_public, None, None, 1, None);
            let mut buf = vec![0u8; 4096];
            let mut out = vec![0u8; 4096];
            // Handshake initiation.
            let init = match tunn.format_handshake_initiation(&mut out, false) {
                TunnResult::WriteToNetwork(p) => p.to_vec(),
                other => panic!("no initiation: {other:?}"),
            };
            socket.send_to(&init, LISTEN).await.unwrap();
            let (n, _) = socket.recv_from(&mut buf).await.unwrap();
            match tunn.decapsulate(None, &buf[..n], &mut out) {
                TunnResult::WriteToNetwork(p) => { let p = p.to_vec(); socket.send_to(&p, LISTEN).await.unwrap(); }
                TunnResult::Done => {}
                other => panic!("bad handshake response: {other:?}"),
            }
            // A fake TCP SYN to 10.7.0.1:62078 from 10.7.0.10.
            let mut packet = vec![0u8; 40];
            packet[0] = 0x45; packet[3] = 40; packet[8] = 64; packet[9] = 6;
            packet[12..16].copy_from_slice(&[10, 7, 0, 10]);
            packet[16..20].copy_from_slice(&[10, 7, 0, 1]);
            let sealed = match tunn.encapsulate(&packet, &mut out) {
                TunnResult::WriteToNetwork(p) => p.to_vec(),
                other => panic!("encapsulate: {other:?}"),
            };
            socket.send_to(&sealed, LISTEN).await.unwrap();
            let (n, _) = tokio::time::timeout(Duration::from_secs(3), socket.recv_from(&mut buf)).await.unwrap().unwrap();
            match tunn.decapsulate(None, &buf[..n], &mut out) {
                TunnResult::WriteToTunnelV4(p, _) => {
                    assert_eq!(&p[12..16], &[10, 7, 0, 1]);
                    assert_eq!(&p[16..20], &[10, 7, 0, 10]);
                }
                other => panic!("expected reflected packet: {other:?}"),
            }
        });
    }
}
