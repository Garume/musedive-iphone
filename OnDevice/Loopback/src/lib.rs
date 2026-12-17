//! A WireGuard peer on this iPhone's loopback interface. Only the two configured
//! IPv4 addresses are reflected; no Internet forwarding, device files or logs.
use boringtun::{
    noise::{Tunn, TunnResult},
    x25519::{PublicKey, StaticSecret},
};
use std::{
    io,
    net::{Ipv4Addr, SocketAddr, UdpSocket},
    sync::{atomic::{AtomicBool, Ordering}, Arc},
    thread::{self, JoinHandle},
    time::{Duration, Instant},
};

const INTERFACE: [u8; 4] = [10, 7, 1, 1];
const DEVICE: [u8; 4] = [10, 7, 0, 1];

fn reflect(packet: &mut [u8]) -> bool {
    if packet.len() < 20 || packet[0] >> 4 != 4 { return false; }
    let header = (packet[0] as usize & 15) * 4;
    let length = u16::from_be_bytes([packet[2], packet[3]]) as usize;
    if header < 20 || header > packet.len() || length != packet.len()
        || packet[12..16] != INTERFACE || packet[16..20] != DEVICE {
        return false;
    }
    for offset in 0..4 { packet.swap(12 + offset, 16 + offset); }
    // Swapping addresses preserves the sums in IPv4 and TCP/UDP checksums.
    // Ports, payload, fragmentation information and checksums remain unchanged.
    true
}

struct Server {
    alive: Arc<AtomicBool>,
    stop: Arc<AtomicBool>,
    address: SocketAddr,
    worker: Option<JoinHandle<Tunn>>,
    tunnel: Option<Tunn>,
}

impl Server {
    fn start(private: [u8; 32], public: [u8; 32], port: u16) -> io::Result<Self> {
        let mut server = Self {
            alive: Arc::new(AtomicBool::new(false)),
            stop: Arc::new(AtomicBool::new(false)),
            address: (Ipv4Addr::LOCALHOST, port).into(),
            worker: None,
            tunnel: Some(Tunn::new(StaticSecret::from(private), PublicKey::from(public), None, None, 0, None)),
        };
        server.resume()?;
        Ok(server)
    }

    fn resume(&mut self) -> io::Result<()> {
        if self.alive.load(Ordering::Acquire) { return Ok(()); }
        self.pause();
        let socket = UdpSocket::bind(self.address)?;
        socket.set_read_timeout(Some(Duration::from_millis(100)))?;
        self.address = socket.local_addr()?;
        let mut tunnel = self.tunnel.take().ok_or_else(|| io::Error::other("WireGuard state unavailable"))?;
        self.stop.store(false, Ordering::Release);
        let stopped = self.stop.clone();
        let running = self.alive.clone();
        self.alive.store(true, Ordering::Release);
        let worker = thread::Builder::new().name("musedive-loopback".into()).spawn(move || {
            let mut incoming = vec![0; 65_536];
            let mut plain = vec![0; 65_568];
            let mut outgoing = vec![0; 65_568];
            let mut peer = None;
            let mut timer = Instant::now();
            while !stopped.load(Ordering::Acquire) {
                match socket.recv_from(&mut incoming) {
                    Ok((length, endpoint)) if endpoint.ip().is_loopback() => {
                        if stopped.load(Ordering::Acquire) { break; }
                        let result = tunnel.decapsulate(Some(endpoint.ip()), &incoming[..length], &mut plain);
                        match result {
                            TunnResult::WriteToNetwork(message) => {
                                let _ = socket.send_to(message, endpoint);
                                peer = Some(endpoint);
                                // Flush packets queued by the WireGuard handshake.
                                while let TunnResult::WriteToNetwork(message) = tunnel.decapsulate(Some(endpoint.ip()), &[], &mut plain) {
                                    let _ = socket.send_to(message, endpoint);
                                }
                            }
                            TunnResult::WriteToTunnelV4(packet, _) => {
                                peer = Some(endpoint);
                                if reflect(packet) {
                                    if let TunnResult::WriteToNetwork(message) = tunnel.encapsulate(packet, &mut outgoing) {
                                        let _ = socket.send_to(message, endpoint);
                                    }
                                }
                            }
                            TunnResult::Done => peer = Some(endpoint),
                            TunnResult::Err(_) | TunnResult::WriteToTunnelV6(_, _) => {}
                        }
                    }
                    Ok(_) => {}
                    Err(error) if matches!(error.kind(), io::ErrorKind::WouldBlock | io::ErrorKind::TimedOut | io::ErrorKind::Interrupted) => {}
                    Err(_) => break,
                }
                if timer.elapsed() >= Duration::from_millis(250) {
                    if let TunnResult::WriteToNetwork(message) = tunnel.update_timers(&mut outgoing) {
                        if let Some(endpoint) = peer { let _ = socket.send_to(message, endpoint); }
                    }
                    timer = Instant::now();
                }
            }
            running.store(false, Ordering::Release);
            tunnel
        });
        match worker {
            Ok(worker) => { self.worker = Some(worker); Ok(()) }
            Err(error) => { self.alive.store(false, Ordering::Release); Err(error) }
        }
    }

    fn pause(&mut self) {
        let Some(worker) = self.worker.take() else { return; };
        self.stop.store(true, Ordering::Release);
        // Wake recv_from so teardown normally does not wait for its read timeout.
        if let Ok(wake) = UdpSocket::bind((Ipv4Addr::LOCALHOST, 0)) { let _ = wake.send_to(&[0], self.address); }
        // Keep counters and negotiated keys in memory while the socket is closed.
        // WireGuard still has this session; forgetting it would stall a quick reconnect.
        self.tunnel = worker.join().ok();
        self.alive.store(false, Ordering::Release);
    }
}

impl Drop for Server {
    fn drop(&mut self) { self.pause(); }
}

/// # Safety
/// Both non-null pointers must reference 32 readable bytes for this call.
#[no_mangle]
pub unsafe extern "C" fn md_loopback_start(private: *const u8, public: *const u8, port: u16) -> *mut std::ffi::c_void {
    if private.is_null() || public.is_null() || port == 0 { return std::ptr::null_mut(); }
    let private: [u8; 32] = std::ptr::read_unaligned(private.cast());
    let public: [u8; 32] = std::ptr::read_unaligned(public.cast());
    match Server::start(private, public, port) {
        Ok(server) => Box::into_raw(Box::new(server)).cast(),
        Err(_) => std::ptr::null_mut(),
    }
}

/// # Safety
/// A non-null handle must be live and must not be stopped concurrently.
#[no_mangle]
pub unsafe extern "C" fn md_loopback_running(handle: *const std::ffi::c_void) -> i32 {
    if handle.is_null() { return 0; }
    i32::from((*handle.cast::<Server>()).alive.load(Ordering::Acquire))
}

/// # Safety
/// The live handle must not be used concurrently during pause or resume.
#[no_mangle]
pub unsafe extern "C" fn md_loopback_pause(handle: *mut std::ffi::c_void) {
    if !handle.is_null() { (*handle.cast::<Server>()).pause(); }
}

/// # Safety
/// The live handle must not be used concurrently during pause or resume.
#[no_mangle]
pub unsafe extern "C" fn md_loopback_resume(handle: *mut std::ffi::c_void) -> i32 {
    if handle.is_null() { return 0; }
    i32::from((*handle.cast::<Server>()).resume().is_ok())
}

/// # Safety
/// Transfer a live handle once; no concurrent use of the handle is allowed.
#[no_mangle]
pub unsafe extern "C" fn md_loopback_stop(handle: *mut std::ffi::c_void) {
    if !handle.is_null() { drop(Box::from_raw(handle.cast::<Server>())); }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn packet() -> Vec<u8> {
        let mut p = vec![0; 28];
        p[0] = 0x45; p[3] = 28; p[8] = 64; p[9] = 17;
        p[12..16].copy_from_slice(&INTERFACE); p[16..20].copy_from_slice(&DEVICE);
        p[20..28].copy_from_slice(&[0xc0, 0x00, 0x12, 0x34, 0, 8, 0, 0]);
        let sum = p[..20].chunks_exact(2).map(|b| u16::from_be_bytes([b[0], b[1]]) as u32).sum::<u32>();
        let checksum = !((sum & 0xffff) + (sum >> 16)) as u16;
        p[10..12].copy_from_slice(&checksum.to_be_bytes()); p
    }

    #[test]
    fn reflection_preserves_headers_and_payload() {
        let mut actual = packet(); let original = actual.clone();
        assert!(reflect(&mut actual));
        assert_eq!(&actual[12..16], &DEVICE); assert_eq!(&actual[16..20], &INTERFACE);
        assert_eq!(&actual[..12], &original[..12]); assert_eq!(&actual[20..], &original[20..]);
        let sum = actual[..20].chunks_exact(2).map(|b| u16::from_be_bytes([b[0], b[1]]) as u32).sum::<u32>();
        assert_eq!((sum & 0xffff) + (sum >> 16), 0xffff);
    }

    #[test]
    fn other_routes_and_malformed_packets_are_dropped() {
        for position in [0, 2, 12, 16] { let mut p = packet(); p[position] ^= 0x10; assert!(!reflect(&mut p)); }
        for length in 0..28 { assert!(!reflect(&mut packet()[..length])); }
        let mut extra = packet(); extra.push(0); assert!(!reflect(&mut extra));
    }

    #[test]
    fn real_wireguard_handshake_reflection_and_replay_rejection() {
        let server_key = StaticSecret::from([7; 32]); let client_key = StaticSecret::from([9; 32]);
        let mut server = Server::start(server_key.to_bytes(), PublicKey::from(&client_key).to_bytes(), 0).unwrap();
        let socket = UdpSocket::bind((Ipv4Addr::LOCALHOST, 0)).unwrap();
        socket.set_read_timeout(Some(Duration::from_secs(1))).unwrap();
        let mut client = Tunn::new(client_key, PublicKey::from(&server_key), None, None, 1, None);
        let mut out = vec![0; 4096]; let mut input = vec![0; 4096]; let mut plain = vec![0; 4096];
        let TunnResult::WriteToNetwork(hello) = client.format_handshake_initiation(&mut out, false) else { panic!("handshake"); };
        socket.send_to(hello, server.address).unwrap();
        let (length, _) = socket.recv_from(&mut input).unwrap();
        match client.decapsulate(Some(Ipv4Addr::LOCALHOST.into()), &input[..length], &mut plain) {
            TunnResult::WriteToNetwork(reply) => { socket.send_to(reply, server.address).unwrap(); }
            other => panic!("handshake response: {other:?}"),
        }
        let mut expected = packet(); assert!(reflect(&mut expected));
        let TunnResult::WriteToNetwork(encrypted) = client.encapsulate(&packet(), &mut out) else { panic!("encrypt"); };
        let replay = encrypted.to_vec(); socket.send_to(encrypted, server.address).unwrap();
        let (length, _) = socket.recv_from(&mut input).unwrap();
        match client.decapsulate(Some(Ipv4Addr::LOCALHOST.into()), &input[..length], &mut plain) {
            TunnResult::WriteToTunnelV4(actual, _) => assert_eq!(actual, expected),
            other => panic!("reflection: {other:?}"),
        }
        socket.send_to(&replay, server.address).unwrap();
        assert!(socket.recv_from(&mut input).is_err());
        assert!(server.alive.load(Ordering::Acquire));
        server.pause();
        assert!(!server.alive.load(Ordering::Acquire));
        // The socket is released, but the same client session works after resume.
        let occupied = UdpSocket::bind(server.address).unwrap();
        assert!(server.resume().is_err());
        drop(occupied);
        server.resume().unwrap();
        let TunnResult::WriteToNetwork(encrypted) = client.encapsulate(&packet(), &mut out) else { panic!("resume encrypt"); };
        socket.send_to(encrypted, server.address).unwrap();
        let (length, _) = socket.recv_from(&mut input).unwrap();
        match client.decapsulate(Some(Ipv4Addr::LOCALHOST.into()), &input[..length], &mut plain) {
            TunnResult::WriteToTunnelV4(actual, _) => assert_eq!(actual, expected),
            other => panic!("resume reflection: {other:?}"),
        }
        socket.send_to(&replay, server.address).unwrap();
        assert!(socket.recv_from(&mut input).is_err());
    }

    #[test]
    fn occupied_port_fails_and_stop_releases_port() {
        let first = Server::start([7; 32], [9; 32], 0).unwrap(); let port = first.address.port();
        assert!(Server::start([7; 32], [9; 32], port).is_err());
        drop(first);
        assert!(Server::start([7; 32], [9; 32], port).is_ok());
        unsafe {
            assert!(md_loopback_start(std::ptr::null(), std::ptr::null(), port).is_null());
            assert_eq!(md_loopback_running(std::ptr::null()), 0);
            assert_eq!(md_loopback_resume(std::ptr::null_mut()), 0);
            md_loopback_pause(std::ptr::null_mut());
        }
    }
}
