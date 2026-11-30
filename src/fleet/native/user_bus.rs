//! Prepare service commands without requiring an interactive login.
use std::{ffi::OsStr, process::Command};
#[cfg(any(target_os = "linux", test))]
use std::{os::unix::fs::FileTypeExt, path::Path};

pub(crate) fn command(program: impl AsRef<OsStr>) -> Command {
    #[allow(unused_mut)]
    let mut command = Command::new(program);
    #[cfg(target_os = "linux")]
    {
        let runtime = std::env::var_os("XDG_RUNTIME_DIR")
            .filter(|value| !value.is_empty())
            .map(std::path::PathBuf::from)
            .unwrap_or_else(|| format!("/run/user/{}", unsafe { libc::getuid() }).into());
        let address = std::env::var_os("DBUS_SESSION_BUS_ADDRESS");
        environment(&mut command, &runtime, address.as_deref());
    }
    command
}

#[cfg(any(target_os = "linux", test))]
fn environment(command: &mut Command, runtime: &Path, address: Option<&OsStr>) {
    let address = address.filter(|address| !address.is_empty());
    if let Some(address) = address {
        command.env("DBUS_SESSION_BUS_ADDRESS", address);
    }
    let bus = runtime.join("bus");
    if std::fs::metadata(&bus).is_ok_and(|metadata| metadata.file_type().is_socket()) {
        command.env("XDG_RUNTIME_DIR", runtime);
        if address.is_none() {
            let mut address = std::ffi::OsString::from("unix:path=");
            address.push(bus);
            command.env("DBUS_SESSION_BUS_ADDRESS", address);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::fs;
    fn with_bus(program: &str, runtime: &Path, address: Option<&OsStr>) -> Command {
        let mut command = command(program);
        command.env_clear();
        environment(&mut command, runtime, address);
        command
    }
    fn test_root() -> std::path::PathBuf {
        Path::new(env!("CARGO_MANIFEST_DIR")).join(format!(
            ".build/hb-bus-{}-{:x}",
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ))
    }
    #[test]
    fn linux_systemctl_reuses_existing_user_bus_without_login_environment() {
        let root = test_root();
        fs::create_dir_all(&root).unwrap();
        let listener = std::os::unix::net::UnixListener::bind(root.join("bus")).unwrap();
        let command = with_bus("systemctl", &root, None);
        let environment = command
            .get_envs()
            .map(|(key, value)| (key.to_owned(), value.map(|value| value.to_owned())))
            .collect::<std::collections::HashMap<_, _>>();
        drop(listener);
        fs::remove_dir_all(&root).unwrap();
        assert_eq!(
            environment.get(std::ffi::OsStr::new("XDG_RUNTIME_DIR")),
            Some(&Some(root.as_os_str().to_owned()))
        );
        assert_eq!(
            environment.get(std::ffi::OsStr::new("DBUS_SESSION_BUS_ADDRESS")),
            Some(&Some(format!("unix:path={}/bus", root.display()).into()))
        );
    }
    #[test]
    fn linux_systemctl_preserves_explicit_bus_and_falls_back_for_empty_address() {
        let root = test_root();
        fs::create_dir_all(&root).unwrap();
        let listener = std::os::unix::net::UnixListener::bind(root.join("bus")).unwrap();
        let addresses = ["unix:path=/explicit/session/bus", ""];
        let actual = addresses.map(|address| {
            with_bus("systemctl", &root, Some(std::ffi::OsStr::new(address)))
                .get_envs()
                .find(|(key, _)| *key == "DBUS_SESSION_BUS_ADDRESS")
                .and_then(|(_, value)| value.map(|value| value.to_owned()))
        });
        drop(listener);
        fs::remove_dir_all(&root).unwrap();
        assert_eq!(actual[0], Some(addresses[0].into()));
        assert_eq!(
            actual[1],
            Some(format!("unix:path={}/bus", root.display()).into())
        );
    }
    #[test]
    fn linux_systemctl_does_not_invent_a_user_bus() {
        let root = test_root();
        fs::create_dir_all(&root).unwrap();
        let missing = with_bus("systemctl", &root, None).get_envs().count();
        fs::write(root.join("bus"), "not a socket").unwrap();
        let regular_file = with_bus("systemctl", &root, None).get_envs().count();
        fs::remove_dir_all(root).unwrap();
        assert_eq!(missing, 0);
        assert_eq!(regular_file, 0);
    }

    #[test]
    fn child_service_commands_inherit_resolved_bus_without_login_environment() {
        let root = test_root();
        fs::create_dir_all(&root).unwrap();
        let listener = std::os::unix::net::UnixListener::bind(root.join("bus")).unwrap();
        for address in [None, Some(OsStr::new("unix:path=/explicit/session/bus"))] {
            let output = with_bus("/bin/sh", &root, address)
                .args(["-c", "exec /bin/sh -c 'test \"$XDG_RUNTIME_DIR\" = \"$1\" && test \"$DBUS_SESSION_BUS_ADDRESS\" = \"$2\"' service \"$1\" \"$2\"", "service"])
                .arg(&root)
                .arg(address.map(|a| a.to_owned()).unwrap_or_else(|| format!("unix:path={}/bus", root.display()).into()))
                .output()
                .unwrap();
            assert!(
                output.status.success(),
                "{}",
                String::from_utf8_lossy(&output.stderr)
            );
        }
        drop(listener);
        fs::remove_dir_all(root).unwrap();
    }
}
