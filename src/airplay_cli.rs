use std::{ffi::OsString, io, os::unix::process::CommandExt, process::Command};

pub fn run(args: impl Iterator<Item = OsString>) -> io::Result<()> {
    let sibling = std::env::current_exe()?
        .canonicalize()?
        .with_file_name("hey-airplay");
    let executable = if sibling.exists() {
        sibling
    } else {
        "hey-airplay".into()
    };
    let error = Command::new(executable).args(args).exec();
    Err(io::Error::new(
        error.kind(),
        format!("Cannot execute hey-airplay: {error}. Install packages/hey-airplay first."),
    ))
}
