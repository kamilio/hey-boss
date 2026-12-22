//! Run the skills transport on the fixture's second machine, without a network connection.
use std::{
    env,
    os::unix::{fs::symlink, process::CommandExt},
    process::{Command, ExitCode},
};

fn main() -> ExitCode {
    let args: Vec<_> = env::args().skip_while(|s| s != "--").skip(1).collect();
    let [host, remote] = args.as_slice() else {
        panic!("unexpected ssh call: {args:?}")
    };
    let studio = std::path::PathBuf::from(env::var_os("SKILL_TEST_STUDIO").unwrap());
    if host == "offline" || (host == "studio" && studio.join(".offline").exists()) {
        eprintln!("Offline test machine");
        return ExitCode::from(255);
    }
    assert_eq!(host, "studio");
    let bin = studio.join(".local/bin");
    std::fs::create_dir_all(&bin).unwrap();
    if let Err(error) = symlink(env::var_os("SKILL_TEST_CLI").unwrap(), bin.join("hey-boss")) {
        assert_eq!(error.kind(), std::io::ErrorKind::AlreadyExists);
    }
    // Execute the actual remote command. Starting a login/interactive shell must fail.
    panic!(
        "{}",
        Command::new("/bin/sh")
            .args(["-c", remote])
            .env("HOME", studio)
            .env("SHELL", "/usr/bin/false")
            .exec()
    );
}
