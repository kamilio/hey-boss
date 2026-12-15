use std::time::Duration;

use futures_util::{SinkExt, StreamExt};
use tokio::{
    net::{TcpListener, UdpSocket},
    time::timeout,
};
use tokio_tungstenite::{
    connect_async,
    tungstenite::{Message, client::IntoClientRequest},
};

#[tokio::test]
async fn isolates_peers_and_rejects_other_origins_and_non_wireguard_data() {
    let router = UdpSocket::bind("127.0.0.1:0").await.unwrap();
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let url = format!("ws://{}/tunnel", listener.local_addr().unwrap());
    let bridge = tokio::spawn(hey_tunnel::bridge::serve(
        listener,
        router.local_addr().unwrap().to_string(),
        "https://app.example".into(),
        None,
    ));
    let request = |origin: &str| {
        let mut request = url.clone().into_client_request().unwrap();
        request
            .headers_mut()
            .insert("origin", origin.parse().unwrap());
        request
    };
    let denied = connect_async(request("https://wrong.example"))
        .await
        .unwrap_err();
    assert!(denied.to_string().contains("403"));
    let (mut first, _) = connect_async(request("https://app.example")).await.unwrap();
    let (mut second, _) = connect_async(request("https://app.example")).await.unwrap();
    let mut packet = vec![0; 148];
    packet[0] = 1;
    first
        .send(Message::Binary(packet.clone().into()))
        .await
        .unwrap();
    let mut buffer = [0; 200];
    let (size, first_address) = timeout(Duration::from_secs(2), router.recv_from(&mut buffer))
        .await
        .unwrap()
        .unwrap();
    assert_eq!(&buffer[..size], packet);
    second
        .send(Message::Binary(packet.clone().into()))
        .await
        .unwrap();
    let (_, second_address) = timeout(Duration::from_secs(2), router.recv_from(&mut buffer))
        .await
        .unwrap()
        .unwrap();
    assert_ne!(first_address, second_address);
    let mut response = vec![0; 92];
    response[0] = 2;
    router.send_to(&response, second_address).await.unwrap();
    assert_eq!(
        timeout(Duration::from_secs(2), second.next())
            .await
            .unwrap()
            .unwrap()
            .unwrap()
            .into_data(),
        response
    );
    assert!(
        timeout(Duration::from_millis(30), first.next())
            .await
            .is_err()
    );
    first
        .send(Message::Binary(b"not wireguard".to_vec().into()))
        .await
        .unwrap();
    assert!(
        timeout(Duration::from_millis(30), router.recv_from(&mut buffer))
            .await
            .is_err()
    );
    second.close(None).await.unwrap();
    assert!(matches!(
        timeout(Duration::from_secs(2), second.next()).await.unwrap(),
        Some(Ok(Message::Close(_)))
    ));
    bridge.abort();
}
