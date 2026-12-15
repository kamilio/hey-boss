use std::{
    io::{self, Read, Write},
    sync::Arc,
};

use rustls::{
    ClientConfig, ClientConnection, RootCertStore,
    pki_types::{CertificateDer, ServerName, pem::PemObject},
};
use smoltcp::{iface::SocketHandle, socket::tcp};

pub struct Tls {
    config: Arc<ClientConfig>,
    name: ServerName<'static>,
}

impl Tls {
    pub fn new(name: &str, ca_certificate: &str) -> Result<Self, String> {
        let mut roots = RootCertStore::from_iter(webpki_roots::TLS_SERVER_ROOTS.iter().cloned());
        if !ca_certificate.is_empty() {
            let mut count = 0;
            for certificate in CertificateDer::pem_slice_iter(ca_certificate.as_bytes()) {
                roots
                    .add(certificate.map_err(|e| e.to_string())?)
                    .map_err(|e| e.to_string())?;
                count += 1;
            }
            if count == 0 {
                return Err("CA certificate contains no PEM certificates".into());
            }
        }
        let mut config =
            ClientConfig::builder_with_provider(Arc::new(rustls::crypto::ring::default_provider()))
                .with_safe_default_protocol_versions()
                .map_err(|e| e.to_string())?
                .with_root_certificates(roots)
                .with_no_client_auth();
        config.alpn_protocols = vec![b"http/1.1".to_vec()];
        Ok(Self {
            config: Arc::new(config),
            name: ServerName::try_from(name.to_owned()).map_err(|e| e.to_string())?,
        })
    }

    pub fn connect(&self) -> Result<ClientConnection, String> {
        let mut connection = ClientConnection::new(self.config.clone(), self.name.clone())
            .map_err(|e| e.to_string())?;
        connection.set_buffer_limit(Some(65536));
        Ok(connection)
    }
}

pub struct Connection {
    pub handle: SocketHandle,
    pub tls: Option<ClientConnection>,
    error: Option<String>,
    tls_finished: bool,
}

impl Connection {
    pub fn new(handle: SocketHandle, tls: Option<ClientConnection>) -> Self {
        Self {
            handle,
            tls,
            error: None,
            tls_finished: false,
        }
    }

    pub fn poll(&mut self, socket: &mut tcp::Socket<'_>) {
        if self.error.is_some() {
            return;
        }
        if let Err(error) = self.transfer(socket) {
            self.error = Some(error);
        }
    }

    fn transfer(&mut self, socket: &mut tcp::Socket<'_>) -> Result<(), String> {
        let Some(tls) = &mut self.tls else {
            return Ok(());
        };
        while socket.can_recv() && tls.wants_read() {
            let count = socket
                .recv(|bytes| {
                    let result = tls.read_tls(&mut &bytes[..]);
                    (result.as_ref().copied().unwrap_or(0), result)
                })
                .map_err(|e| e.to_string())?
                .map_err(|e| e.to_string())?;
            if count == 0 {
                break;
            }
            tls.process_new_packets().map_err(|e| format!("TLS: {e}"))?;
        }
        while tls.wants_write() && socket.can_send() {
            match tls.write_tls(&mut TcpWriter(socket)) {
                Ok(0) => break,
                Ok(_) => {}
                Err(error) if error.kind() == io::ErrorKind::WouldBlock => break,
                Err(error) => return Err(error.to_string()),
            }
        }
        if tls.wants_read()
            && !socket.may_recv()
            && !matches!(
                socket.state(),
                tcp::State::SynSent | tcp::State::SynReceived
            )
        {
            // Notify rustls of EOF so a missing close_notify is distinguishable
            // from a valid end of stream when the HTTP body has no length.
            tls.read_tls(&mut io::empty()).map_err(|e| e.to_string())?;
        }
        Ok(())
    }

    pub fn write(&mut self, socket: &mut tcp::Socket<'_>, bytes: &[u8]) -> Result<usize, String> {
        if let Some(error) = &self.error {
            return Err(error.clone());
        }
        if let Some(tls) = &mut self.tls {
            if tls.is_handshaking() {
                return Ok(0);
            }
            return match tls.writer().write(bytes) {
                Err(error) if error.kind() == io::ErrorKind::WouldBlock => Ok(0),
                result => result.map_err(|e| e.to_string()),
            };
        }
        if !socket.can_send() {
            return Ok(0);
        }
        socket.send_slice(bytes).map_err(|e| e.to_string())
    }

    pub fn read(&mut self, socket: &mut tcp::Socket<'_>) -> Result<Vec<u8>, String> {
        if let Some(error) = &self.error {
            return Err(error.clone());
        }
        if let Some(tls) = &mut self.tls {
            let mut bytes = [0; 16384];
            return match tls.reader().read(&mut bytes) {
                Ok(count) => {
                    self.tls_finished = count == 0;
                    Ok(bytes[..count].to_vec())
                }
                Err(error) if error.kind() == io::ErrorKind::WouldBlock => Ok(Vec::new()),
                Err(error) => Err(format!("TLS: {error}")),
            };
        }
        if !socket.can_recv() {
            return Ok(Vec::new());
        }
        socket
            .recv(|bytes| (bytes.len(), bytes.to_vec()))
            .map_err(|e| e.to_string())
    }

    pub fn finished(&self, socket: &tcp::Socket<'_>) -> bool {
        if self.tls.is_some() {
            return self.tls_finished;
        }
        !socket.may_recv()
            && !matches!(
                socket.state(),
                tcp::State::SynSent | tcp::State::SynReceived
            )
    }
}

struct TcpWriter<'a, 'b>(&'a mut tcp::Socket<'b>);

impl Write for TcpWriter<'_, '_> {
    fn write(&mut self, bytes: &[u8]) -> io::Result<usize> {
        if !self.0.can_send() {
            return Err(io::ErrorKind::WouldBlock.into());
        }
        self.0
            .send_slice(bytes)
            .map_err(|e| io::Error::other(e.to_string()))
    }
    fn flush(&mut self) -> io::Result<()> {
        Ok(())
    }
}
