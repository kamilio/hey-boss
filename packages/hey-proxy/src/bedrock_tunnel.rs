use crate::{config::Config, proxy::bedrock::Provider};
use anyhow::{Context, Result, bail, ensure};
use std::{path::Path, process::Stdio, time::Duration};
use tokio::{process::Command, time::Instant};

// Own the whole SSH connection, including ProxyCommand helpers. The service
// manager restarts us; no failed inference request is ever replayed here.
struct ProcessGroup(u32);
impl Drop for ProcessGroup {
    fn drop(&mut self) {
        // SAFETY: SSH was started in its own process group, never ours.
        unsafe { libc::kill(-(self.0 as i32), libc::SIGKILL) };
    }
}

fn client(socket: &Path) -> Result<reqwest::Client> {
    Ok(reqwest::Client::builder()
        .no_proxy()
        .redirect(reqwest::redirect::Policy::none())
        .unix_socket(socket.to_path_buf())
        .pool_max_idle_per_host(0)
        .timeout(Duration::from_secs(5))
        .build()?)
}

async fn monitor(client: reqwest::Client) -> Result<()> {
    let mut last_response = Instant::now();
    loop {
        // Probe the socket itself: the local proxy's cached catalog can return
        // 200 even when SSH forwarding is broken. Any complete HTTP response
        // proves transport works; AWS/catalog errors must not restart SSH.
        let response = async {
            client
                .get("http://localhost/bedrock/v1/models")
                .send()
                .await?
                .bytes()
                .await
        }
        .await;
        match response {
            Ok(_) => last_response = Instant::now(),
            Err(error) if last_response.elapsed() >= Duration::from_secs(20) => {
                return Err(error)
                    .context("Bedrock SSH forwarding stopped responding; reconnecting");
            }
            Err(_) => {}
        }
        tokio::time::sleep(Duration::from_secs(5)).await;
    }
}

async fn supervise(mut command: Command, client: reqwest::Client) -> Result<()> {
    use tokio::signal::unix::{SignalKind, signal};
    let mut term = signal(SignalKind::terminate())?;
    let mut interrupt = signal(SignalKind::interrupt())?;
    let mut child = command.process_group(0).kill_on_drop(true).spawn()?;
    let group = ProcessGroup(child.id().context("SSH did not start")?);
    let result = tokio::select! {
        status = child.wait() => {
            bail!("Bedrock SSH exited ({})", status?);
        }
        result = monitor(client) => result,
        _ = term.recv() => Ok(()),
        _ = interrupt.recv() => Ok(()),
    };
    drop(group);
    let _ = child.wait().await;
    result
}

pub(crate) async fn run(config: &Config, host: &str) -> Result<()> {
    let Some(Provider::Relay { relay_socket }) = &config.bedrock else {
        bail!("Configure providers.bedrock.relay_socket first");
    };
    let remote = config
        .ssh_hosts
        .iter()
        .find(|remote| remote.host() == host)
        .and_then(|remote| remote.settings())
        .context("Choose a configured SSH host with Bedrock enabled")?;
    ensure!(
        matches!(remote.bedrock, Some(Provider::Aws { .. }))
            && remote.mode == crate::config::Mode::Standalone,
        "Bedrock tunnel requires a standalone SSH host with an AWS region"
    );
    let port = remote.listen.map_or(8080, |listen| listen.port());
    let mut command = Command::new("ssh");
    command
        .args([
            "-NT",
            "-o",
            "BatchMode=yes",
            "-o",
            "ConnectTimeout=10",
            "-o",
            "LogLevel=FATAL",
            "-o",
            "ExitOnForwardFailure=yes",
            "-o",
            "StreamLocalBindUnlink=yes",
            "-o",
            "StreamLocalBindMask=0177",
            "-o",
            "ServerAliveInterval=10",
            "-o",
            "ServerAliveCountMax=2",
            "-o",
            "ControlMaster=no",
            "-o",
            "ControlPath=none",
            "-L",
        ])
        .arg(format!("{}:127.0.0.1:{port}", relay_socket.display()))
        .arg("--")
        .arg(host)
        .env("SFT_NO_BROWSER", "1")
        .stdin(Stdio::null());
    supervise(command, client(relay_socket)?).await
}

#[cfg(test)]
mod tests {
    use super::*;
    use tokio::{
        io::{AsyncReadExt, AsyncWriteExt},
        net::UnixListener,
    };

    #[tokio::test(start_paused = true)]
    async fn missing_socket_exits_within_recovery_deadline() {
        let dir = tempfile::tempdir().unwrap();
        let started = Instant::now();
        let error = monitor(client(&dir.path().join("absent.sock")).unwrap())
            .await
            .unwrap_err();
        assert!(error.to_string().contains("reconnecting"));
        assert!(started.elapsed() <= Duration::from_secs(25));
    }

    #[tokio::test]
    async fn complete_http_error_is_transport_success_but_stalled_body_is_not() {
        let dir = tempfile::tempdir().unwrap();
        let socket = dir.path().join("relay.sock");
        let listener = UnixListener::bind(&socket).unwrap();
        let server = tokio::spawn(async move {
            for body in [true, false] {
                let (mut stream, _) = listener.accept().await.unwrap();
                let mut request = [0; 1024];
                stream.read(&mut request).await.unwrap();
                stream
                    .write_all(b"HTTP/1.1 503 Service Unavailable\r\nContent-Length: 2\r\n\r\n")
                    .await
                    .unwrap();
                if body {
                    stream.write_all(b"{}").await.unwrap();
                } else {
                    tokio::time::sleep(Duration::from_secs(6)).await;
                }
            }
        });
        let client = client(&socket).unwrap();
        let response = client
            .get("http://localhost/bedrock/v1/models")
            .send()
            .await
            .unwrap();
        assert_eq!(response.status(), 503);
        assert_eq!(response.bytes().await.unwrap().as_ref(), b"{}");
        let response = client
            .get("http://localhost/bedrock/v1/models")
            .send()
            .await
            .unwrap();
        assert!(response.bytes().await.unwrap_err().is_timeout());
        server.await.unwrap();
    }

    #[tokio::test]
    async fn live_forwarding_survives_http_errors_then_expires_after_disconnect() {
        let dir = tempfile::tempdir().unwrap();
        let socket = dir.path().join("relay.sock");
        let listener = UnixListener::bind(&socket).unwrap();
        let server = tokio::spawn(async move {
            loop {
                let (mut stream, _) = listener.accept().await.unwrap();
                let mut request = [0; 1024];
                stream.read(&mut request).await.unwrap();
                stream.write_all(b"HTTP/1.1 503 Service Unavailable\r\nContent-Length: 2\r\nConnection: close\r\n\r\n{}").await.unwrap();
            }
        });
        let mut monitor = tokio::spawn(monitor(client(&socket).unwrap()));
        assert!(
            tokio::time::timeout(Duration::from_secs(26), &mut monitor)
                .await
                .is_err()
        );
        server.abort();
        let _ = server.await;
        let result = tokio::time::timeout(Duration::from_secs(25), monitor)
            .await
            .unwrap()
            .unwrap();
        assert!(result.unwrap_err().to_string().contains("reconnecting"));
    }

    #[tokio::test]
    async fn ssh_exit_returns_without_waiting_for_health_deadline() {
        let dir = tempfile::tempdir().unwrap();
        let mut command = Command::new("/bin/sh");
        command.args(["-c", "exit 7"]);
        let result = tokio::time::timeout(
            Duration::from_secs(2),
            supervise(command, client(&dir.path().join("absent.sock")).unwrap()),
        )
        .await
        .unwrap();
        assert!(
            result
                .unwrap_err()
                .to_string()
                .contains("Bedrock SSH exited")
        );
    }

    #[tokio::test]
    async fn broken_forwarding_kills_live_ssh_and_its_helper() {
        let dir = tempfile::tempdir().unwrap();
        let pids = dir.path().join("pids");
        let mut command = Command::new("/bin/sh");
        command
            .args(["-c", "sleep 300 & echo $$ $! > \"$1\"; wait", "test"])
            .arg(&pids);
        let result = supervise(command, client(&dir.path().join("absent.sock")).unwrap()).await;
        assert!(result.unwrap_err().to_string().contains("reconnecting"));
        let pids = std::fs::read_to_string(pids).unwrap();
        for pid in pids.split_whitespace() {
            let pid: i32 = pid.parse().unwrap();
            // A reparented helper may briefly remain a zombie; it cannot run.
            let output = std::process::Command::new("ps")
                .args(["-o", "stat=", "-p", &pid.to_string()])
                .output()
                .unwrap();
            let state = String::from_utf8(output.stdout).unwrap();
            assert!(
                state.trim().is_empty() || state.trim().starts_with('Z'),
                "{pid}: {state}"
            );
        }
    }
}
