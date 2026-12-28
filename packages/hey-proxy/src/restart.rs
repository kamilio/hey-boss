//! Serve new traffic with the installed router while the managed process drains.
use anyhow::{Context, Result, ensure};
use std::{net::SocketAddr, process::Command, time::Duration};
use tokio::{net::TcpListener, time::sleep};

#[cfg(target_os = "macos")]
fn managed_pid() -> Result<i32> {
    let agent = format!("gui/{}/com.hey-proxy", unsafe { libc::getuid() });
    for label in [&agent, "system/local.hey-proxy"] {
        let output = Command::new("launchctl").args(["print", label]).output()?;
        if output.status.success() {
            let text = String::from_utf8(output.stdout)?;
            return Ok(text
                .lines()
                .find_map(|l| l.trim().strip_prefix("pid = "))
                .context("Waiting for launchd to start hey-proxy")?
                .parse()?);
        }
    }
    anyhow::bail!("No managed hey-proxy service")
}

#[cfg(not(target_os = "macos"))]
fn managed_pid() -> Result<i32> {
    let output = Command::new("systemctl")
        .args([
            "--user",
            "show",
            "hey-proxy.service",
            "-p",
            "MainPID",
            "--value",
        ])
        .output()?;
    ensure!(output.status.success(), "Cannot identify managed hey-proxy");
    Ok(String::from_utf8(output.stdout)?.trim().parse()?)
}

pub async fn run(addr: SocketAddr, router: axum::Router) -> Result<()> {
    let pid = managed_pid()?;
    let mut serving = None;
    if pid > 1 {
        let process = Command::new("ps")
            .args(["-p", &pid.to_string(), "-o", "comm="])
            .output()?;
        ensure!(
            String::from_utf8(process.stdout)?
                .trim()
                .ends_with("hey-proxy"),
            "Unexpected managed process"
        );
        ensure!(
            unsafe { libc::kill(pid, libc::SIGTERM) } == 0,
            "Cannot signal hey-proxy"
        );
        let (stop, done) = tokio::sync::oneshot::channel();
        while unsafe { libc::kill(pid, 0) } == 0 {
            match TcpListener::bind(addr).await {
                Ok(listener) => {
                    eprintln!("Serving {addr} while PID {pid} drains");
                    serving = Some(tokio::spawn(async move {
                        axum::serve(listener, router)
                            .with_graceful_shutdown(async {
                                let _ = done.await;
                            })
                            .await
                    }));
                    while unsafe { libc::kill(pid, 0) } == 0 {
                        sleep(Duration::from_millis(5)).await;
                    }
                    break;
                }
                Err(e) if e.kind() == std::io::ErrorKind::AddrInUse => {
                    sleep(Duration::from_millis(1)).await
                }
                Err(e) => return Err(e.into()),
            }
        }
        let _ = stop.send(());
    }
    // launchd KeepAlive starts the replacement automatically. systemd uses Restart=on-failure.
    #[cfg(not(target_os = "macos"))]
    ensure!(
        tokio::process::Command::new("systemctl")
            .args(["--user", "start", "hey-proxy.service"])
            .status()
            .await?
            .success(),
        "Cannot start hey-proxy"
    );
    if let Some(task) = serving {
        task.await??;
    }
    Ok(())
}
