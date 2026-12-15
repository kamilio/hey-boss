use std::{
    collections::{HashMap, VecDeque},
    net::IpAddr,
};

use base64::{Engine, engine::general_purpose::STANDARD};
use boringtun::{
    noise::{Tunn, TunnResult},
    x25519::{PublicKey, StaticSecret},
};
use smoltcp::{
    iface::{Config, Interface, SocketHandle, SocketSet},
    phy::{Device, DeviceCapabilities, Medium, RxToken, TxToken},
    socket::tcp,
    time::{Duration, Instant},
    wire::{HardwareAddress, IpAddress, IpCidr},
};
use web_time::Instant as Clock;

#[cfg(target_arch = "wasm32")]
use wasm_bindgen::prelude::*;

#[cfg(not(target_arch = "wasm32"))]
pub mod bridge;

const MTU: usize = 1280;
const MAX_SOCKETS: usize = 32;

fn key(value: &str) -> Result<[u8; 32], String> {
    STANDARD
        .decode(value)
        .map_err(|_| "Invalid base64 key")?
        .try_into()
        .map_err(|_| "WireGuard keys must contain 32 bytes".into())
}

fn random<const N: usize>() -> Result<[u8; N], String> {
    let mut bytes = [0; N];
    getrandom::getrandom(&mut bytes).map_err(|e| e.to_string())?;
    Ok(bytes)
}

#[cfg_attr(target_arch = "wasm32", wasm_bindgen)]
pub fn generate_private_key() -> Result<String, String> {
    Ok(STANDARD.encode(StaticSecret::from(random::<32>()?).to_bytes()))
}

#[cfg_attr(target_arch = "wasm32", wasm_bindgen)]
pub fn public_key(private_key: &str) -> Result<String, String> {
    Ok(STANDARD.encode(PublicKey::from(&StaticSecret::from(key(private_key)?)).as_bytes()))
}

#[derive(Default)]
struct Packets {
    incoming: VecDeque<Vec<u8>>,
    outgoing: VecDeque<Vec<u8>>,
}

struct Received(Vec<u8>);
struct Transmit<'a>(&'a mut VecDeque<Vec<u8>>);

impl RxToken for Received {
    fn consume<R, F: FnOnce(&[u8]) -> R>(self, f: F) -> R {
        f(&self.0)
    }
}

impl TxToken for Transmit<'_> {
    fn consume<R, F: FnOnce(&mut [u8]) -> R>(self, len: usize, f: F) -> R {
        let mut packet = vec![0; len];
        let result = f(&mut packet);
        self.0.push_back(packet);
        result
    }
}

impl Device for Packets {
    type RxToken<'a> = Received;
    type TxToken<'a> = Transmit<'a>;

    fn receive(&mut self, _: Instant) -> Option<(Received, Transmit<'_>)> {
        self.incoming
            .pop_front()
            .map(|packet| (Received(packet), Transmit(&mut self.outgoing)))
    }

    fn transmit(&mut self, _: Instant) -> Option<Transmit<'_>> {
        (self.outgoing.len() < 256).then(|| Transmit(&mut self.outgoing))
    }

    fn capabilities(&self) -> DeviceCapabilities {
        let mut caps = DeviceCapabilities::default();
        caps.medium = Medium::Ip;
        caps.max_transmission_unit = MTU;
        caps.max_burst_size = Some(16);
        caps
    }
}

/// One WireGuard peer and TCP connections to a single private backend address.
#[cfg_attr(target_arch = "wasm32", wasm_bindgen)]
pub struct Tunnel {
    wireguard: Tunn,
    device: Packets,
    interface: Interface,
    sockets: SocketSet<'static>,
    connections: HashMap<u32, SocketHandle>,
    next_id: u32,
    next_port: u16,
    started: Clock,
    local: IpAddr,
    backend: IpAddress,
    encrypted: VecDeque<Vec<u8>>,
}

#[cfg_attr(target_arch = "wasm32", wasm_bindgen)]
impl Tunnel {
    #[cfg_attr(target_arch = "wasm32", wasm_bindgen(constructor))]
    pub fn new(
        private_key: &str,
        router_public_key: &str,
        tunnel_address: &str,
        backend_address: &str,
    ) -> Result<Tunnel, String> {
        let local: IpAddr = tunnel_address
            .parse()
            .map_err(|_| "Invalid tunnel IP address")?;
        let backend: IpAddr = backend_address
            .parse()
            .map_err(|_| "Backend must be an IP address")?;
        if local.is_ipv4() != backend.is_ipv4()
            || local.is_unspecified()
            || local.is_multicast()
            || matches!(local, IpAddr::V4(ip) if ip.is_broadcast())
            || backend.is_unspecified()
            || backend.is_multicast()
            || matches!(backend, IpAddr::V4(ip) if ip.is_broadcast())
        {
            return Err(
                "Tunnel and backend must be unicast addresses of the same IP family".into(),
            );
        }
        let mut device = Packets::default();
        let mut config = Config::new(HardwareAddress::Ip);
        config.random_seed = u64::from_le_bytes(random()?);
        let mut interface = Interface::new(config, &mut device, Instant::ZERO);
        interface.update_ip_addrs(|addresses| {
            addresses
                .push(IpCidr::new(
                    local.into(),
                    if local.is_ipv4() { 32 } else { 128 },
                ))
                .unwrap();
        });
        match local {
            IpAddr::V4(ip) => {
                interface
                    .routes_mut()
                    .add_default_ipv4_route(ip)
                    .map_err(|e| e.to_string())?;
            }
            IpAddr::V6(ip) => {
                interface
                    .routes_mut()
                    .add_default_ipv6_route(ip)
                    .map_err(|e| e.to_string())?;
            }
        }
        Ok(Self {
            wireguard: Tunn::new(
                StaticSecret::from(key(private_key)?),
                PublicKey::from(key(router_public_key)?),
                None,
                Some(25),
                u32::from_le_bytes(random()?),
                None,
            ),
            device,
            interface,
            sockets: SocketSet::new(vec![]),
            connections: HashMap::new(),
            next_id: 0,
            next_port: 49152 + (u16::from_le_bytes(random()?) % 16384),
            started: Clock::now(),
            local,
            backend: backend.into(),
            encrypted: VecDeque::new(),
        })
    }

    pub fn open(&mut self, port: u16) -> Result<u32, String> {
        if port == 0 || self.connections.len() >= MAX_SOCKETS {
            return Err("Invalid port or too many open connections".into());
        }
        let mut socket = tcp::Socket::new(
            tcp::SocketBuffer::new(vec![0; 65536]),
            tcp::SocketBuffer::new(vec![0; 65536]),
        );
        socket.set_timeout(Some(Duration::from_secs(30)));
        socket.set_nagle_enabled(false);
        socket
            .connect(
                self.interface.context(),
                (self.backend, port),
                (IpAddress::from(self.local), self.next_port),
            )
            .map_err(|e| e.to_string())?;
        self.next_port = if self.next_port == u16::MAX {
            49152
        } else {
            self.next_port + 1
        };
        self.next_id = self
            .next_id
            .checked_add(1)
            .ok_or("Connection IDs exhausted")?;
        self.connections
            .insert(self.next_id, self.sockets.add(socket));
        Ok(self.next_id)
    }

    pub fn write(&mut self, id: u32, bytes: &[u8]) -> Result<usize, String> {
        let socket = self.socket(id)?;
        if !socket.can_send() {
            return Ok(0);
        }
        socket.send_slice(bytes).map_err(|e| e.to_string())
    }

    pub fn read(&mut self, id: u32) -> Result<Vec<u8>, String> {
        let socket = self.socket(id)?;
        if !socket.can_recv() {
            return Ok(Vec::new());
        }
        socket
            .recv(|bytes| (bytes.len(), bytes.to_vec()))
            .map_err(|e| e.to_string())
    }

    pub fn finished(&mut self, id: u32) -> Result<bool, String> {
        let socket = self.socket(id)?;
        Ok(!socket.may_recv()
            && !matches!(
                socket.state(),
                tcp::State::SynSent | tcp::State::SynReceived
            ))
    }

    pub fn close(&mut self, id: u32) {
        if let Some(handle) = self.connections.remove(&id) {
            self.sockets.get_mut::<tcp::Socket>(handle).abort();
            self.interface
                .poll(self.now(), &mut self.device, &mut self.sockets);
            self.sockets.remove(handle);
        }
    }

    /// Called on a short browser timer and after receiving or writing data.
    pub fn poll(&mut self) -> Result<(), String> {
        let now = self.now();
        self.interface
            .poll(now, &mut self.device, &mut self.sockets);
        let mut buffer = [0; MTU + 256];
        while let Some(packet) = self.device.outgoing.pop_front() {
            let result = self.wireguard.encapsulate(&packet, &mut buffer);
            Self::collect(
                result,
                self.local,
                &mut self.device.incoming,
                &mut self.encrypted,
            )?;
        }
        let result = self.wireguard.update_timers(&mut buffer);
        Self::collect(
            result,
            self.local,
            &mut self.device.incoming,
            &mut self.encrypted,
        )
    }

    pub fn receive(&mut self, packet: &[u8]) -> Result<(), String> {
        if packet.len() > 65535 {
            return Err("Oversized WireGuard packet".into());
        }
        let mut buffer = vec![0; 65535 + 256];
        let result = self.wireguard.decapsulate(None, packet, &mut buffer);
        // Authentication failures and replays are untrusted network input.
        if matches!(result, TunnResult::Err(_)) {
            return Ok(());
        }
        Self::collect(
            result,
            self.local,
            &mut self.device.incoming,
            &mut self.encrypted,
        )?;
        loop {
            let result = self.wireguard.decapsulate(None, &[], &mut buffer);
            if matches!(result, TunnResult::Done) {
                break;
            }
            Self::collect(
                result,
                self.local,
                &mut self.device.incoming,
                &mut self.encrypted,
            )?;
        }
        Ok(())
    }

    pub fn take_packet(&mut self) -> Option<Vec<u8>> {
        self.encrypted.pop_front()
    }
}

impl Tunnel {
    fn now(&self) -> Instant {
        Instant::from_millis(self.started.elapsed().as_millis() as i64)
    }

    fn socket(&mut self, id: u32) -> Result<&mut tcp::Socket<'static>, String> {
        let handle = *self.connections.get(&id).ok_or("Unknown connection")?;
        Ok(self.sockets.get_mut::<tcp::Socket>(handle))
    }

    fn collect(
        result: TunnResult<'_>,
        local: IpAddr,
        incoming: &mut VecDeque<Vec<u8>>,
        outgoing: &mut VecDeque<Vec<u8>>,
    ) -> Result<(), String> {
        match result {
            TunnResult::Done => {}
            TunnResult::Err(error) => return Err(format!("WireGuard: {error:?}")),
            TunnResult::WriteToNetwork(bytes) => {
                if outgoing.len() >= 256 {
                    return Err("Tunnel transport is not draining".into());
                }
                outgoing.push_back(bytes.to_vec());
            }
            TunnResult::WriteToTunnelV4(bytes, _) | TunnResult::WriteToTunnelV6(bytes, _) => {
                if Tunn::dst_address(bytes) == Some(local) && incoming.len() < 256 {
                    incoming.push_back(bytes.to_vec());
                }
            }
        }
        Ok(())
    }
}
