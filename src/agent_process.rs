//! Bounded JSONL transport for a process group owned by this client.
use serde_json::Value;
use std::{
    io::{self, BufRead, BufReader, Read, Write},
    os::{fd::AsRawFd, unix::process::CommandExt},
    process::{Child, ChildStdin, Command, Stdio},
    sync::{Arc, Mutex, mpsc},
    thread,
    time::{Duration, Instant},
};

const RECORD_BYTES: usize = 8 * 1024 * 1024;
const STDERR_BYTES: usize = 4096;

pub(crate) fn exited(pid: u32) -> io::Result<bool> {
    let mut status: libc::siginfo_t = unsafe { std::mem::zeroed() };
    let result = unsafe {
        libc::waitid(
            libc::P_PID,
            pid,
            &mut status,
            libc::WEXITED | libc::WNOHANG | libc::WNOWAIT,
        )
    };
    if result != 0 {
        return Err(io::Error::last_os_error());
    }
    Ok(status.si_signo == libc::SIGCHLD)
}

pub(crate) struct Process {
    child: Option<Child>,
    input: Option<ChildStdin>,
    inbox: Option<mpsc::Receiver<io::Result<Value>>>,
    stopped: bool,
    stderr: Arc<Mutex<Vec<u8>>>,
    stderr_reader: thread::JoinHandle<()>,
    #[cfg(test)]
    reader: thread::JoinHandle<()>,
}
impl Process {
    /// The child cannot start its harness until custody is durable. Closing the
    /// parent's pipe before release exits the gate without executing anything.
    /// `exec` preserves the PID/process-group identity recorded by the caller.
    pub(crate) fn spawn_recorded(
        command: &mut Command,
        record: impl FnOnce(u32) -> io::Result<()>,
    ) -> io::Result<Self> {
        let mut gate = Command::new("/bin/sh");
        gate.args([
            "-c",
            "IFS= read -r gate || exit 1; exec \"$@\"",
            "hey-boss-job-gate",
        ])
        .arg(command.get_program())
        .args(command.get_args());
        if let Some(cwd) = command.get_current_dir() {
            gate.current_dir(cwd);
        }
        for (name, value) in command.get_envs() {
            if let Some(value) = value {
                gate.env(name, value);
            } else {
                gate.env_remove(name);
            }
        }
        let mut process = Self::spawn(&mut gate)?;
        record(process.pid())?;
        process.send(&serde_json::json!({"launch":true}))?;
        Ok(process)
    }
    pub(crate) fn spawn(command: &mut Command) -> io::Result<Self> {
        command
            .process_group(0)
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped());
        let mut child = command.spawn()?;
        let input = child.stdin.take().expect("piped stdin");
        let output = child.stdout.take().expect("piped stdout");
        let fd = input.as_raw_fd();
        let flags = unsafe { libc::fcntl(fd, libc::F_GETFL) };
        if flags < 0 || unsafe { libc::fcntl(fd, libc::F_SETFL, flags | libc::O_NONBLOCK) } < 0 {
            let error = io::Error::last_os_error();
            let _ = child.kill();
            let _ = child.wait();
            return Err(error);
        }
        let (send, inbox) = mpsc::sync_channel(16);
        let stderr = Arc::new(Mutex::new(Vec::new()));
        let captured = stderr.clone();
        let mut errors = child.stderr.take().expect("piped stderr");
        let stderr_reader = thread::spawn(move || {
            let mut chunk = [0; STDERR_BYTES];
            loop {
                match errors.read(&mut chunk) {
                    Ok(0) => break,
                    Ok(n) => {
                        let mut tail = captured.lock().unwrap();
                        let discard = (tail.len() + n).saturating_sub(STDERR_BYTES);
                        tail.drain(..discard);
                        tail.extend_from_slice(&chunk[..n]);
                    }
                    Err(error) if error.kind() == io::ErrorKind::Interrupted => continue,
                    Err(_) => break,
                }
            }
        });
        let _reader = thread::spawn(move || {
            let mut reader = BufReader::new(output);
            loop {
                let mut line = Vec::new();
                let result = match Read::take(&mut reader, RECORD_BYTES as u64 + 1)
                    .read_until(b'\n', &mut line)
                {
                    Ok(0) => break,
                    Ok(_) if line.len() > RECORD_BYTES => {
                        Err(io::Error::other("Agent event exceeded 8 MiB"))
                    }
                    Ok(_) if line.last() != Some(&b'\n') => Err(io::Error::other(
                        "Agent disconnected with an incomplete JSONL record",
                    )),
                    Ok(_) => serde_json::from_slice(&line).map_err(io::Error::from),
                    Err(error) => Err(error),
                };
                let bad = result.is_err();
                if send.send(result).is_err() || bad {
                    break;
                }
            }
        });
        Ok(Self {
            child: Some(child),
            input: Some(input),
            inbox: Some(inbox),
            stopped: false,
            stderr,
            stderr_reader,
            #[cfg(test)]
            reader: _reader,
        })
    }
    pub(crate) fn pid(&self) -> u32 {
        self.child.as_ref().expect("owned process").id()
    }
    pub(crate) fn send(&mut self, value: &Value) -> io::Result<()> {
        self.send_checked(value, None)
    }
    pub(crate) fn close_input(&mut self) {
        self.input.take();
    }
    pub(crate) fn send_cancellable(
        &mut self,
        value: &Value,
        deadline: Instant,
        cancelled: &std::sync::atomic::AtomicBool,
    ) -> io::Result<()> {
        self.send_checked(value, Some((deadline, cancelled)))
    }
    fn send_checked(
        &mut self,
        value: &Value,
        discovery: Option<(Instant, &std::sync::atomic::AtomicBool)>,
    ) -> io::Result<()> {
        if self.stopped {
            return Err(io::Error::other("Agent is stopped"));
        }
        let mut bytes = serde_json::to_vec(value)?;
        if bytes.len() >= RECORD_BYTES {
            return Err(io::Error::new(
                io::ErrorKind::InvalidInput,
                "Agent request exceeded 8 MiB including its newline",
            ));
        }
        bytes.push(b'\n');
        let deadline = Instant::now() + Duration::from_secs(8);
        let mut offset = 0;
        while offset < bytes.len() {
            if let Some((deadline, cancelled)) = discovery {
                if cancelled.load(std::sync::atomic::Ordering::Acquire) {
                    return Err(io::Error::other("Model discovery cancelled"));
                }
                if Instant::now() >= deadline {
                    return Err(io::Error::other("Model discovery exceeded its deadline"));
                }
            }
            match self
                .input
                .as_mut()
                .expect("running process input")
                .write(&bytes[offset..])
            {
                Ok(0) => return Err(io::Error::other("Agent input disconnected")),
                Ok(size) => offset += size,
                Err(error) if error.kind() == io::ErrorKind::Interrupted => continue,
                Err(error)
                    if error.kind() == io::ErrorKind::WouldBlock && Instant::now() < deadline =>
                {
                    thread::sleep(Duration::from_millis(5))
                }
                Err(error) => {
                    return Err(self.failure(&format!(
                        "Agent write failed: {error}. Inspect state before retrying."
                    )));
                }
            }
        }
        Ok(())
    }
    pub(crate) fn receive(&mut self, timeout: Duration) -> io::Result<Option<Value>> {
        let inbox = self
            .inbox
            .as_ref()
            .ok_or_else(|| io::Error::other("Agent is stopped"))?;
        match inbox.recv_timeout(timeout) {
            Ok(value) => value.map(Some),
            Err(mpsc::RecvTimeoutError::Timeout) => {
                // A tool can inherit stdout after the agent itself has crashed.
                // Observe exit without reaping: stop() still owns this exact
                // process group and must not signal a reused PID.
                if exited(self.pid())? {
                    return Err(self.failure("Agent exited before reporting completion"));
                }
                Ok(None)
            }
            Err(mpsc::RecvTimeoutError::Disconnected) => {
                Err(self.failure("Agent disconnected before reporting completion"))
            }
        }
    }
    fn failure(&self, message: &str) -> io::Error {
        // Either pipe can close just before the stderr reader gets its final
        // chunk. Bound this wait even if a descendant keeps stderr open.
        let deadline = Instant::now() + Duration::from_millis(100);
        while !self.stderr_reader.is_finished() && Instant::now() < deadline {
            thread::sleep(Duration::from_millis(5));
        }
        let bytes = self.stderr.lock().unwrap();
        let detail = String::from_utf8_lossy(&bytes);
        let detail = detail.trim();
        io::Error::other(if detail.is_empty() {
            message.to_owned()
        } else {
            format!("{message}: {detail}")
        })
    }
    pub(crate) fn stop(&mut self) -> io::Result<()> {
        if self.stopped {
            return Ok(());
        }
        // The parent has not been reaped, so its PID cannot be reused. Signal the
        // group even when the parent exited: its tools may still be running.
        let group = -(self.pid() as i32);
        let signal = |signal| -> io::Result<()> {
            if unsafe { libc::kill(group, signal) } == 0 {
                return Ok(());
            }
            let error = io::Error::last_os_error();
            if error.raw_os_error() == Some(libc::ESRCH)
                || (error.raw_os_error() == Some(libc::EPERM) && group_has_no_live_processes(group))
            {
                Ok(())
            } else {
                Err(error)
            }
        };
        signal(libc::SIGTERM)?;
        thread::sleep(Duration::from_millis(100));
        signal(libc::SIGKILL)?;
        self.child.as_mut().expect("owned process").wait()?;
        self.stopped = true;
        self.input.take();
        // A full bounded channel otherwise keeps the reader and stdout alive
        // for as long as the caller retains the stopped process's state.
        self.inbox.take();
        Ok(())
    }

    /// Keep the owned group and pipes intact while a durable task hold exists.
    /// The unreaped parent pins its process-group identity until reconciliation.
    pub(crate) fn preserve_until(&mut self, mut protected: impl FnMut() -> bool + Send + 'static) {
        if self.stopped {
            return;
        }
        let mut child = self.child.take().expect("owned process");
        let input = self.input.take();
        let inbox = self.inbox.take();
        self.stopped = true;
        thread::spawn(move || {
            while protected() {
                if let Some(inbox) = &inbox {
                    for _ in 0..100 {
                        if inbox.try_recv().is_err() {
                            break;
                        }
                    }
                }
                thread::sleep(Duration::from_millis(500));
            }
            let group = -(child.id() as i32);
            unsafe {
                libc::kill(group, libc::SIGTERM);
            }
            thread::sleep(Duration::from_millis(100));
            unsafe {
                libc::kill(group, libc::SIGKILL);
            }
            let _ = child.wait();
            drop(input);
            drop(inbox);
        });
    }
}
impl Drop for Process {
    fn drop(&mut self) {
        let _ = self.stop();
    }
}

fn group_has_no_live_processes(group: i32) -> bool {
    // macOS can return EPERM when a group contains only the unreaped zombie.
    // Verify that condition rather than suppressing a real permission failure.
    let Ok(output) = Command::new("ps").args(["-axo", "pgid=,stat="]).output() else {
        return false;
    };
    output.status.success()
        && !String::from_utf8_lossy(&output.stdout).lines().any(|line| {
            let mut fields = line.split_whitespace();
            fields.next().and_then(|v| v.parse::<i32>().ok()) == Some(-group)
                && fields.next().is_none_or(|state| !state.starts_with('Z'))
        })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn protected_group_is_not_signalled_when_its_handle_is_dropped() {
        use std::sync::atomic::{AtomicBool, Ordering};
        let hold = Arc::new(AtomicBool::new(true));
        let mut command = Command::new("/bin/sh");
        command.args(["-c", "read value"]);
        let mut process = Process::spawn(&mut command).unwrap();
        let pid = process.pid();
        let identity = crate::agents::process_identity(pid).unwrap();
        let gate = hold.clone();
        process.preserve_until(move || gate.load(Ordering::SeqCst));
        drop(process);
        thread::sleep(Duration::from_millis(150));
        assert_eq!(
            crate::agents::process_identity(pid).as_deref(),
            Some(identity.as_str())
        );
        assert!(!exited(pid).unwrap());
        hold.store(false, Ordering::SeqCst);
        let deadline = Instant::now() + Duration::from_secs(3);
        while crate::agents::process_identity(pid).as_deref() == Some(identity.as_str())
            && Instant::now() < deadline
        {
            thread::sleep(Duration::from_millis(25));
        }
        assert_ne!(
            crate::agents::process_identity(pid).as_deref(),
            Some(identity.as_str())
        );
    }

    #[test]
    fn dead_parent_with_descendant_holding_stdout_is_a_failure() {
        let mut command = Command::new("/bin/sh");
        command.args(["-c", "sleep 20 & exit 7"]);
        let mut process = Process::spawn(&mut command).unwrap();
        let deadline = Instant::now() + Duration::from_secs(2);
        loop {
            match process.receive(Duration::from_millis(25)) {
                Err(error) => {
                    assert!(error.to_string().contains("exited"), "{error}");
                    break;
                }
                Ok(_) => assert!(
                    Instant::now() < deadline,
                    "A dead process must not wait for its descendant's stdout"
                ),
            }
        }
        process.stop().unwrap();
    }

    #[test]
    fn launch_gate_does_not_execute_before_custody_is_committed() {
        let root = std::env::temp_dir().join(format!(
            "hb-gate-{}",
            crate::issues::worker::random_id().unwrap()
        ));
        std::fs::create_dir(&root).unwrap();
        let marker = root.join("executed");
        let mut command = Command::new("/bin/sh");
        command
            .args([
                "-c",
                "touch \"$1\"; printf '{}\\n'; sleep 30",
                "gate-fixture",
            ])
            .arg(&marker);
        let rejected = Process::spawn_recorded(&mut command, |_| {
            std::thread::sleep(Duration::from_millis(100));
            assert!(!marker.exists());
            Err(io::Error::other("custody could not be committed"))
        });
        assert!(rejected.is_err());
        assert!(!marker.exists());
        let mut process = Process::spawn_recorded(&mut command, |_| {
            assert!(!marker.exists());
            Ok(())
        })
        .unwrap();
        process.receive(Duration::from_secs(3)).unwrap().unwrap();
        assert!(marker.is_file());
        process.stop().unwrap();
        std::fs::remove_dir_all(root).unwrap();
    }

    #[test]
    fn disconnected_process_reports_bounded_stderr() {
        let mut command = Command::new("/bin/sh");
        command.args([
            "-c",
            "printf 'failed to initialize sqlite state runtime: database is locked\\n' >&2; exit 1",
        ]);
        let mut process = Process::spawn(&mut command).unwrap();
        let error = process.receive(Duration::from_secs(3)).unwrap_err();
        assert!(error.to_string().contains("database is locked"), "{error}");
    }

    #[test]
    fn startup_exit_before_first_request_retains_stderr() {
        let mut command = Command::new("/bin/sh");
        command.args([
            "-c",
            "exec 0<&-; printf 'failed to initialize sqlite state runtime: database is locked\\n' >&2; exit 1",
        ]);
        let mut process = Process::spawn(&mut command).unwrap();
        // The fixture closes stdin explicitly; stdout EOF alone does not
        // guarantee that all of the exiting child's other FDs have closed.
        process.receive(Duration::from_secs(3)).unwrap_err();
        let error = process
            .send(&serde_json::json!({"id":1,"method":"initialize"}))
            .unwrap_err();
        assert!(error.to_string().contains("database is locked"), "{error}");
    }

    #[test]
    fn stderr_flood_is_drained_and_only_the_tail_is_retained() {
        let mut command = Command::new("/bin/sh");
        command.args(["-c", "dd if=/dev/zero bs=65536 count=4 2>/dev/null | cat >&2; printf 'startup failure marker' >&2; exit 1"]);
        let mut process = Process::spawn(&mut command).unwrap();
        let error = process
            .receive(Duration::from_secs(3))
            .unwrap_err()
            .to_string();
        assert!(error.ends_with("startup failure marker"), "{error}");
        assert!(
            error.len() <= 4200,
            "Unbounded stderr: {} bytes",
            error.len()
        );
    }

    fn descriptor_identity(fd: i32) -> Option<(libc::dev_t, libc::ino_t)> {
        let mut stat = std::mem::MaybeUninit::<libc::stat>::uninit();
        if unsafe { libc::fstat(fd, stat.as_mut_ptr()) } != 0 {
            return None;
        }
        let stat = unsafe { stat.assume_init() };
        Some((stat.st_dev, stat.st_ino))
    }

    #[test]
    fn stopping_closes_the_owned_input_descriptor() {
        let mut command = Command::new("/bin/sh");
        command.args(["-c", "sleep 30"]);
        let mut process = Process::spawn(&mut command).unwrap();
        let input_fd = process.input.as_ref().unwrap().as_raw_fd();
        let identity = descriptor_identity(input_fd).unwrap();
        process.stop().unwrap();
        // Other parallel tests may reuse the numeric descriptor after close.
        assert_ne!(descriptor_identity(input_fd), Some(identity));
    }

    #[test]
    fn jsonl_record_limit_includes_the_newline_in_both_directions() {
        let mut command = Command::new("/bin/cat");
        let mut process = Process::spawn(&mut command).unwrap();
        let maximum = Value::String("x".repeat(RECORD_BYTES - 3));
        process.send(&maximum).unwrap();
        assert_eq!(
            process.receive(Duration::from_secs(3)).unwrap(),
            Some(maximum)
        );
        let oversized = Value::String("x".repeat(RECORD_BYTES - 2));
        assert!(
            process.send(&oversized).is_err(),
            "Request exceeded the round-trip record limit"
        );
        assert!(
            process
                .receive(Duration::from_millis(20))
                .unwrap()
                .is_none(),
            "Rejected request was delivered"
        );
    }

    #[test]
    fn stopping_releases_a_reader_blocked_by_backpressure() {
        let mut command = Command::new("/bin/sh");
        command.args([
            "-c",
            "i=0; while [ $i -lt 100 ]; do printf '{}\\n'; i=$((i+1)); done; sleep 30",
        ]);
        let mut process = Process::spawn(&mut command).unwrap();
        // More than the channel's capacity fits in the output pipe. The reader
        // cannot drain it while the stopped session retains its receiver.
        thread::sleep(Duration::from_millis(100));
        process.stop().unwrap();
        let deadline = Instant::now() + Duration::from_secs(1);
        while !process.reader.is_finished() && Instant::now() < deadline {
            thread::sleep(Duration::from_millis(5));
        }
        assert!(
            process.reader.is_finished(),
            "Stopped process retained its output reader"
        );
        assert!(
            process.receive(Duration::ZERO).is_err(),
            "Stopped transport returned stale output"
        );
    }

    #[test]
    #[ignore = "manual transport endurance check; launches 1000 owned process groups"]
    fn retained_stopped_sessions_keep_resource_usage_bounded() {
        let descriptors = || std::fs::read_dir("/dev/fd").unwrap().count();
        let baseline = descriptors();
        let started = Instant::now();
        let mut retained = Vec::new();
        for n in 0..1000 {
            let mut command = Command::new("/bin/sh");
            command.args([
                "-c",
                "i=0; while [ $i -lt 100 ]; do printf '{}\\n'; i=$((i+1)); done; sleep 30",
            ]);
            let mut process = Process::spawn(&mut command).unwrap();
            // Wait for real output, then retain the stopped transport rather
            // than relying on Drop to free its pipes and blocked reader.
            process.receive(Duration::from_secs(2)).unwrap().unwrap();
            process.stop().unwrap();
            retained.push(process);
            if (n + 1) % 100 == 0 {
                eprintln!(
                    "Retained {} stopped sessions; open descriptors {}",
                    n + 1,
                    descriptors()
                );
            }
        }
        let deadline = Instant::now() + Duration::from_secs(2);
        while retained.iter().any(|process| !process.reader.is_finished())
            && Instant::now() < deadline
        {
            thread::sleep(Duration::from_millis(5));
        }
        assert!(retained.iter().all(|process| process.reader.is_finished()));
        let final_count = descriptors();
        assert!(
            final_count <= baseline + 2,
            "Descriptors grew from {baseline} to {final_count}"
        );
        eprintln!(
            "PASS 1000 retained sessions in {:?}; descriptors {baseline} -> {final_count}",
            started.elapsed()
        );
    }
}
