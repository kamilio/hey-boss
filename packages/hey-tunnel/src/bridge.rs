use std::{
    collections::HashMap,
    net::IpAddr,
    sync::{Arc, Weak},
    time::Duration,
};

use futures_util::{SinkExt, StreamExt};
use tokio::{
    io::{AsyncRead, AsyncWrite},
    net::{TcpListener, UdpSocket, lookup_host},
    sync::Semaphore,
    time::{Instant, timeout, timeout_at},
};
use tokio_tungstenite::{
    accept_hdr_async_with_config,
    tungstenite::{
        Message,
        handshake::server::{ErrorResponse, Request, Response},
        protocol::WebSocketConfig,
    },
};

type Error = Box<dyn std::error::Error + Send + Sync>;

/// Each browser gets its own UDP socket, so WireGuard endpoint roaming and
/// cookie replies behave exactly as they do for an ordinary UDP client.
pub async fn serve(
    listener: TcpListener,
    router: String,
    origin: String,
    tls: Option<Arc<rustls::ServerConfig>>,
    proxy_limits: bool,
) -> Result<(), Error> {
    if proxy_limits && !listener.local_addr()?.ip().is_loopback() {
        return Err("Proxy limits require a loopback listener".into());
    }
    let slots = Arc::new(Semaphore::new(128));
    let mut clients: HashMap<IpAddr, (Instant, u32, Weak<Semaphore>)> = HashMap::new();
    loop {
        let (stream, address) = listener.accept().await?;
        let Ok(slot) = slots.clone().try_acquire_owned() else {
            continue;
        };
        let client_slot = if proxy_limits {
            None
        } else {
            let now = Instant::now();
            clients.retain(|_, (since, _, active)| {
                now.duration_since(*since) < Duration::from_secs(10) || active.strong_count() > 0
            });
            if clients.len() >= 1024 && !clients.contains_key(&address.ip()) {
                continue;
            }
            let (since, attempts, active) =
                clients.entry(address.ip()).or_insert((now, 0, Weak::new()));
            if now.duration_since(*since) >= Duration::from_secs(10) {
                *since = now;
                *attempts = 0;
            }
            if *attempts >= 10 {
                continue;
            }
            *attempts += 1;
            let client = active.upgrade().unwrap_or_else(|| {
                let client = Arc::new(Semaphore::new(8));
                *active = Arc::downgrade(&client);
                client
            });
            let Ok(slot) = client.try_acquire_owned() else {
                continue;
            };
            Some(slot)
        };
        let origin = origin.clone();
        let router = router.clone();
        let tls = tls.clone();
        tokio::spawn(async move {
            let _slots = (slot, client_slot);
            let result: Result<(), Error> = async {
                stream.set_nodelay(true)?;
                if let Some(tls) = tls {
                    let stream = timeout(
                        Duration::from_secs(10),
                        tokio_rustls::TlsAcceptor::from(tls).accept(stream),
                    )
                    .await??;
                    connection(stream, &router, origin).await
                } else {
                    connection(stream, &router, origin).await
                }
            }
            .await;
            if let Err(error) = result {
                eprintln!("Tunnel connection closed: {error}");
            }
        });
    }
}

async fn connection<S: AsyncRead + AsyncWrite + Unpin>(
    stream: S,
    router: &str,
    origin: String,
) -> Result<(), Error> {
    let config = WebSocketConfig::default()
        .max_message_size(Some(65535))
        .max_frame_size(Some(65535));
    let mut websocket = timeout(
        Duration::from_secs(10),
        accept_hdr_async_with_config(
            stream,
            move |request: &Request, response: Response| -> Result<Response, ErrorResponse> {
                if request.uri().path() != "/tunnel"
                    || request.uri().query().is_some()
                    || request
                        .headers()
                        .get("origin")
                        .and_then(|v| v.to_str().ok())
                        != Some(origin.as_str())
                {
                    return Err(Response::builder()
                        .status(403)
                        .body(Some("Origin or path rejected".into()))
                        .unwrap());
                }
                Ok(response)
            },
            Some(config),
        ),
    )
    .await??;
    // Resolve again for each connection so a router's dynamic DNS can change.
    let router = timeout(Duration::from_secs(10), lookup_host(router))
        .await??
        .next()
        .ok_or("Router endpoint has no IP address")?;
    let udp = UdpSocket::bind(if router.is_ipv4() {
        "0.0.0.0:0"
    } else {
        "[::]:0"
    })
    .await?;
    udp.connect(router).await?;
    let mut buffer = vec![0; 65535];
    let authenticate_by = Instant::now() + Duration::from_secs(10);
    let mut authenticated = false;
    let mut handshakes = 0;
    loop {
        let deadline = if authenticated {
            Instant::now() + Duration::from_secs(90)
        } else {
            authenticate_by
        };
        let keep_open = timeout_at(deadline, async {
            tokio::select! {
                message = websocket.next() => match message {
                    Some(Ok(Message::Binary(bytes))) if valid_packet(&bytes) => {
                        if !authenticated {
                            if bytes[0] != 1 || handshakes >= 4 { return Err("WireGuard authentication required".into()); }
                            handshakes += 1;
                        }
                        udp.send(&bytes).await?;
                    },
                    Some(Ok(Message::Ping(bytes))) => { websocket.send(Message::Pong(bytes)).await?; },
                    Some(Ok(Message::Pong(_))) => {},
                    Some(Ok(Message::Close(_))) => {
                        // Tungstenite queues the close reply; send it before dropping TLS/TCP.
                        websocket.flush().await?;
                        return Ok(false);
                    },
                    None => return Ok(false),
                    Some(Err(error)) => return Err(Error::from(error)),
                    _ => return Err("Expected a WireGuard binary packet".into()),
                },
                result = udp.recv(&mut buffer) => {
                    let count = result?;
                    if valid_packet(&buffer[..count]) {
                        if buffer[0] == 2 { authenticated = true; }
                        websocket.send(Message::Binary(buffer[..count].to_vec().into())).await?;
                    }
                }
            }
            Ok::<_, Error>(true)
        }).await??;
        if !keep_open {
            return Ok(());
        }
    }
}

fn valid_packet(bytes: &[u8]) -> bool {
    let Some(header) = bytes.get(..4) else {
        return false;
    };
    match (header, bytes.len()) {
        ([1, 0, 0, 0], 148) | ([2, 0, 0, 0], 92) | ([3, 0, 0, 0], 64) => true,
        ([4, 0, 0, 0], 32..=65535) => true,
        _ => false,
    }
}
