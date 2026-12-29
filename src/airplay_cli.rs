use std::{
    ffi::OsString,
    io::{self, Read, Write},
    net::Shutdown,
    os::{
        fd::AsRawFd,
        unix::{net::UnixStream, process::CommandExt},
    },
    process::Command,
};

pub fn run(args: impl Iterator<Item = OsString>) -> io::Result<()> {
    let sibling = std::env::current_exe()?
        .canonicalize()?
        .with_file_name("hey-airplay");
    let executable = if sibling.exists() {
        sibling
    } else {
        "hey-airplay".into()
    };
    let args: Vec<_> = args.collect();
    let mut command = Command::new(executable);
    command.args(&args);
    if args.first().is_some_and(|arg| arg == "pair") {
        let (channel, child_channel) = UnixStream::pair()?;
        let fd = child_channel.as_raw_fd();
        command.env("HEY_AIRPLAY_PAIR_FD", fd.to_string());
        // Only this child inherits the private channel; no code enters argv or the environment.
        unsafe {
            command.pre_exec(move || {
                if libc::fcntl(fd, libc::F_SETFD, 0) == -1 {
                    return Err(io::Error::last_os_error());
                }
                Ok(())
            });
        }
        let mut child = command.spawn()?;
        drop(child_channel);
        if let Err(error) = pair_prompt(channel, super::secret_cli::airplay_pin) {
            let _ = child.kill();
            let _ = child.wait();
            return Err(error);
        }
        let status = child.wait()?;
        if !status.success() {
            std::process::exit(status.code().unwrap_or(1));
        }
        return Ok(());
    }
    let error = command.exec();
    Err(io::Error::new(
        error.kind(),
        format!("Cannot execute hey-airplay: {error}. Install packages/hey-airplay first."),
    ))
}

fn pair_prompt(
    mut channel: UnixStream,
    ask: impl FnOnce(&str, bool) -> io::Result<String>,
) -> io::Result<()> {
    #[derive(serde::Deserialize)]
    struct Prompt {
        target: String,
        password: bool,
    }
    let mut bytes = Vec::new();
    Read::by_ref(&mut channel)
        .take(4097)
        .read_to_end(&mut bytes)?;
    if bytes.is_empty() {
        return Ok(()); // Help, discovery failure, or a receiver that needs no code.
    }
    let invalid = || io::Error::other("Invalid AirPlay pairing request");
    if bytes.len() > 4096 {
        return Err(invalid());
    }
    let prompt: Prompt = serde_json::from_slice(&bytes).map_err(|_| invalid())?;
    if prompt.target.is_empty() || prompt.target.len() > 256 {
        return Err(invalid());
    }
    let pin = ask(&prompt.target, prompt.password)?;
    serde_json::to_writer(&mut channel, &pin)?;
    channel.flush()?;
    channel.shutdown(Shutdown::Write)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn pairing_channel_preserves_codes_and_passwords_without_terminal_io() {
        for (pin, password) in [("007042", false), ("  p'\"$word\\\n雪  ", true)] {
            let (channel, mut child) = UnixStream::pair().unwrap();
            let worker = std::thread::spawn(move || {
                pair_prompt(channel, |target, requested_password| {
                    assert_eq!(target, "Living Room (2)");
                    assert_eq!(requested_password, password);
                    Ok(pin.into())
                })
                .unwrap();
            });
            serde_json::to_writer(
                &mut child,
                &serde_json::json!({"target":"Living Room (2)","password":password}),
            )
            .unwrap();
            child.shutdown(Shutdown::Write).unwrap();
            let received: String = serde_json::from_reader(&mut child).unwrap();
            assert_eq!(received, pin);
            worker.join().unwrap();
        }
    }

    #[test]
    fn cancelled_or_invalid_pairing_never_delivers_a_code_or_retries() {
        for request in [
            b"".as_slice(),
            b"{broken",
            br#"{"target":"TV","password":false}"#,
        ] {
            let (channel, mut child) = UnixStream::pair().unwrap();
            child.write_all(request).unwrap();
            child.shutdown(Shutdown::Write).unwrap();
            let mut calls = 0;
            let result = pair_prompt(channel, |_, _| {
                calls += 1;
                Err(io::Error::other("cancelled"))
            });
            assert_eq!(calls, usize::from(request.starts_with(b"{\"target")));
            assert_eq!(result.is_ok(), request.is_empty());
            let mut bytes = Vec::new();
            child.read_to_end(&mut bytes).unwrap();
            assert!(bytes.is_empty());
        }
    }
}
