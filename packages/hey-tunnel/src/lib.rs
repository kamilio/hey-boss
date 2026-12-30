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
    socket::{dns, tcp},
    time::{Duration, Instant},
    wire::{DnsQueryType, HardwareAddress, IpAddress, IpCidr},
};
use web_time::Instant as Clock;
mod tls;
use tls::{Connection, Tls};

#[cfg(target_arch = "wasm32")]
use wasm_bindgen::prelude::*;

#[cfg(all(not(target_arch = "wasm32"), not(target_os = "ios")))]
pub mod bridge;
#[cfg(all(not(target_arch = "wasm32"), not(target_os = "ios")))]
pub mod logging;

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
    connections: HashMap<u32, Connection>,
    next_id: u32,
    next_port: u16,
    started: Clock,
    local: IpAddr,
    backend: Option<IpAddress>,
    dns: Option<(SocketHandle, dns::QueryHandle)>,
    tls: Option<Tls>,
    initiated: bool,
    encrypted: VecDeque<Vec<u8>>,
    receive_buffer: Vec<u8>,
}

#[cfg_attr(target_arch = "wasm32", wasm_bindgen)]
impl Tunnel {
    #[cfg_attr(target_arch = "wasm32", wasm_bindgen(constructor))]
    pub fn new(
        private_key: &str,
        router_public_key: &str,
        tunnel_address: &str,
        backend_address: &str,
        dns_server: Option<String>,
    ) -> Result<Tunnel, String> {
        let local: IpAddr = tunnel_address
            .parse()
            .map_err(|_| "Invalid tunnel IP address")?;
        valid_address(local, local)?;
        let backend = backend_address.parse::<IpAddr>().ok();
        if let Some(ip) = backend {
            valid_address(local, ip)?;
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
        let mut sockets = SocketSet::new(vec![]);
        let dns = if backend.is_none() {
            let server: IpAddr = dns_server
                .ok_or("A private dns_server is required for a backend hostname")?
                .parse()
                .map_err(|_| "Invalid DNS server IP address")?;
            valid_address(local, server)?;
            let handle = sockets.add(dns::Socket::new(&[server.into()], vec![]));
            let query = sockets
                .get_mut::<dns::Socket>(handle)
                .start_query(
                    interface.context(),
                    backend_address,
                    if local.is_ipv4() {
                        DnsQueryType::A
                    } else {
                        DnsQueryType::Aaaa
                    },
                )
                .map_err(|e| e.to_string())?;
            Some((handle, query))
        } else {
            None
        };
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
            sockets,
            connections: HashMap::new(),
            next_id: 0,
            next_port: 49152 + (u16::from_le_bytes(random()?) % 16384),
            started: Clock::now(),
            local,
            backend: backend.map(Into::into),
            dns,
            tls: None,
            initiated: false,
            encrypted: VecDeque::new(),
            receive_buffer: vec![0; 65535 + 256],
        })
    }

    pub fn configure_tls(&mut self, server_name: &str, ca_certificate: &str) -> Result<(), String> {
        if !self.connections.is_empty() {
            return Err("Configure TLS before opening connections".into());
        }
        self.tls = Some(Tls::new(server_name, ca_certificate)?);
        Ok(())
    }

    pub fn ready(&self) -> bool {
        self.backend.is_some() && self.wireguard.time_since_last_handshake().is_some()
    }

    pub fn open(&mut self, port: u16) -> Result<u32, String> {
        if port == 0 || self.connections.len() >= MAX_SOCKETS {
            return Err("Invalid port or too many open connections".into());
        }
        let mut socket = tcp::Socket::new(
            tcp::SocketBuffer::new(vec![0; 65536]),
            tcp::SocketBuffer::new(vec![0; 65536]),
        );
        // Keep quiet response streams alive and detect a lost backend.
        socket.set_keep_alive(Some(Duration::from_secs(20)));
        socket.set_timeout(Some(Duration::from_secs(30)));
        socket.set_nagle_enabled(false);
        socket
            .connect(
                self.interface.context(),
                (
                    self.backend.ok_or("Backend DNS lookup has not completed")?,
                    port,
                ),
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
        let tls = self.tls.as_ref().map(Tls::connect).transpose()?;
        self.connections
            .insert(self.next_id, Connection::new(self.sockets.add(socket), tls));
        Ok(self.next_id)
    }

    pub fn write(&mut self, id: u32, bytes: &[u8]) -> Result<usize, String> {
        let connection = self.connections.get_mut(&id).ok_or("Unknown connection")?;
        connection.write(
            self.sockets.get_mut::<tcp::Socket>(connection.handle),
            bytes,
        )
    }

    pub fn read(&mut self, id: u32) -> Result<Vec<u8>, String> {
        let connection = self.connections.get_mut(&id).ok_or("Unknown connection")?;
        connection.read(self.sockets.get_mut::<tcp::Socket>(connection.handle))
    }

    pub fn finished(&mut self, id: u32) -> Result<bool, String> {
        let connection = self.connections.get(&id).ok_or("Unknown connection")?;
        Ok(connection.finished(self.sockets.get::<tcp::Socket>(connection.handle)))
    }

    pub fn close(&mut self, id: u32) {
        if let Some(connection) = self.connections.remove(&id) {
            let handle = connection.handle;
            self.sockets.get_mut::<tcp::Socket>(handle).abort();
            self.interface
                .poll(self.now(), &mut self.device, &mut self.sockets);
            self.sockets.remove(handle);
        }
    }

    /// Next TCP, DNS or WireGuard deadline, in milliseconds.
    pub fn next_delay(&mut self) -> u32 {
        let wg = self.wireguard.next_timer().as_millis() as u32;
        self.interface
            .poll_delay(self.now(), &self.sockets)
            .map_or(wg, |delay| wg.min(delay.total_millis() as u32))
    }

    /// Called on I/O or a protocol deadline.
    pub fn poll(&mut self) -> Result<(), String> {
        let now = self.now();
        self.interface
            .poll(now, &mut self.device, &mut self.sockets);
        if let Some((handle, query)) = self.dns {
            match self
                .sockets
                .get_mut::<dns::Socket>(handle)
                .get_query_result(query)
            {
                Ok(addresses) => {
                    let backend = addresses
                        .into_iter()
                        .find(|ip| valid_address(self.local, (*ip).into()).is_ok())
                        .ok_or("DNS returned no usable backend address")?;
                    self.backend = Some(backend);
                    self.sockets.remove(handle);
                    self.dns = None;
                }
                Err(dns::GetQueryResultError::Pending) => {}
                Err(error) => return Err(format!("Private DNS lookup failed: {error}")),
            }
        }
        for connection in self.connections.values_mut() {
            connection.poll(self.sockets.get_mut::<tcp::Socket>(connection.handle));
        }
        let mut buffer = [0; MTU + 256];
        if !self.initiated {
            let result = self.wireguard.encapsulate(&[], &mut buffer);
            Self::collect(
                result,
                self.local,
                &mut self.device.incoming,
                &mut self.encrypted,
            )?;
            self.initiated = true;
        }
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
        let buffer = &mut self.receive_buffer;
        let result = self.wireguard.decapsulate(None, packet, buffer);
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
            let result = self.wireguard.decapsulate(None, &[], buffer);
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

fn valid_address(local: IpAddr, address: IpAddr) -> Result<(), String> {
    if local.is_ipv4() != address.is_ipv4()
        || address.is_unspecified()
        || address.is_multicast()
        || matches!(address, IpAddr::V4(ip) if ip.is_broadcast())
    {
        return Err(
            "Tunnel, backend and DNS must be unicast addresses of the same IP family".into(),
        );
    }
    Ok(())
}
