use std::process::Command;

#[test]
fn refuses_insecure_public_listener_and_ambiguous_origin() {
    for (extra, message) in [
        (
            vec!["--listen", "0.0.0.0:0", "--origin", "https://app.example"],
            "Public listeners require",
        ),
        (
            vec!["--origin", "https://app.example/path"],
            "exact HTTPS website origin",
        ),
        (
            vec!["--origin", "http://app.example"],
            "exact HTTPS website origin",
        ),
        (
            vec![
                "--origin",
                "https://app.example",
                "--tls-cert",
                "missing.pem",
            ],
            "--tls-key",
        ),
    ] {
        let result = Command::new(env!("CARGO_BIN_EXE_hey-tunnel"))
            .args(["--router-endpoint", "127.0.0.1:51820"])
            .args(extra)
            .output()
            .unwrap();
        assert!(!result.status.success());
        assert!(String::from_utf8_lossy(&result.stderr).contains(message));
    }
}
