//! Fleet integration for the independent Browser Lab executable.
pub use browser_lab::Options;
use serde_json::Value;
use std::{
    io,
    path::{Path, PathBuf},
    process::Command,
};
fn root(state: &Path) -> io::Result<PathBuf> {
    let home = std::env::var_os("HOME").ok_or_else(|| io::Error::other("HOME is missing"))?;
    Ok(browser_lab::directory_for(Path::new(&home), state))
}
pub(crate) fn request(state: &Path, message: &Value) -> io::Result<Value> {
    browser_lab::request(&root(state)?, message)
}
pub(crate) fn configure(home: &Path, state: &Path, binary: &Path, enabled: bool) -> io::Result<()> {
    browser_lab::configure(
        home,
        &browser_lab::directory_for(home, state),
        &binary.with_file_name("browser-lab"),
        enabled,
    )
}
/// Old installed updaters still call this hidden command during migration.
pub fn run(_: &Options) -> io::Result<()> {
    let status = Command::new(std::env::current_exe()?.with_file_name("browser-lab"))
        .args(std::env::args_os().skip(2))
        .status()?;
    if status.success() {
        Ok(())
    } else {
        Err(io::Error::other("browser-lab failed"))
    }
}
