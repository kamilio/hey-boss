use std::{sync::Arc, time::Duration};

use futures_util::{SinkExt, StreamExt};
use tokio::{
    io::{AsyncRead, AsyncWrite},
    net::{TcpListener, UdpSocket, lookup_host},
    sync::Semaphore,
    time::timeout,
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
) -> Result<(), Error> {
    let slots = Arc::new(Semaphore::new(128));
    loop {
        let (stream, _) = listener.accept().await?;
        let Ok(slot) = slots.clone().try_acquire_owned() else {
            continue;
        };
        let origin = origin.clone();
        let router = router.clone();
        let tls = tls.clone();
        tokio::spawn(async move {
            let _slot = slot;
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
    loop {
        let keep_open = timeout(Duration::from_secs(90), async {
            tokio::select! {
                message = websocket.next() => match message {
                    Some(Ok(Message::Binary(bytes))) if valid_packet(&bytes) => { udp.send(&bytes).await?; },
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
