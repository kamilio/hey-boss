use hey_tunnel::{Tunnel, generate_private_key, public_key};

#[test]
fn invalid_configuration_and_untrusted_datagrams_do_not_panic() {
    let private = generate_private_key().unwrap();
    let router = public_key(&generate_private_key().unwrap()).unwrap();
    for (local, backend) in [
        ("224.0.0.1", "10.0.0.1"),
        ("255.255.255.255", "10.0.0.1"),
        ("ff02::1", "fd77::1"),
        ("10.0.0.2", "255.255.255.255"),
        ("10.0.0.2", "::1"),
    ] {
        assert!(Tunnel::new(&private, &router, local, backend, None).is_err());
    }
    let mut tunnel = Tunnel::new(&private, &router, "10.0.0.2", "10.0.0.1", None).unwrap();
    // A relay without keys may send malformed packets, forged handshakes or
    // encrypted data; none may create application data or break the client.
    for length in [0, 1, 4, 32, 64, 92, 148, 1280, 65535] {
        for kind in 0..=4 {
            let mut packet = vec![0; length];
            if let Some(first) = packet.first_mut() {
                *first = kind;
            }
            tunnel.receive(&packet).unwrap();
        }
    }
    assert!(tunnel.take_packet().is_none());
    let connection = tunnel.open(80).unwrap();
    tunnel.poll().unwrap();
    let initiation = tunnel.take_packet().unwrap();
    assert_eq!(&initiation[..4], &[1, 0, 0, 0]);
    assert_eq!(initiation.len(), 148);
    assert!(tunnel.read(connection).unwrap().is_empty());
}

#[test]
fn quiet_handshake_waits_for_wireguard_retry_unless_tcp_is_due_first() {
    let private = generate_private_key().unwrap();
    let router = public_key(&generate_private_key().unwrap()).unwrap();
    let mut tunnel = Tunnel::new(&private, &router, "10.0.0.2", "10.0.0.1", None).unwrap();
    tunnel.poll().unwrap();
    let retry = tunnel.next_delay();
    assert!((1000..=5000).contains(&retry));
    tunnel.open(80).unwrap();
    assert_eq!(tunnel.next_delay(), 0);
    tunnel.poll().unwrap();
    assert!((1..retry).contains(&tunnel.next_delay()));
}
