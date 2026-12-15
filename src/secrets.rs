//! Local encrypted store integration; deliberately independent of the database service.
use hey_boss_secrets::{backend, Error, Result, Store};
use std::path::{Path, PathBuf};
pub fn home() -> Result<PathBuf> {
    std::env::var_os("HOME")
        .map(PathBuf::from)
        .filter(|p| p.is_absolute())
        .ok_or(Error::StoreUnavailable)
}

pub fn passkey_auto_approve() -> Result<bool> {
    passkey_auto_approve_at(&home()?.join(".hey-boss"))
}

fn passkey_auto_approve_at(directory: &Path) -> Result<bool> {
    let path = crate::machine_config::path(directory).map_err(|_| Error::StorageFailure)?;
    let config = crate::machine_config::read(&path).map_err(|_| Error::InvalidInput)?;
    match config.get("passkeys").and_then(|p| p.get("auto_approve")) {
        None => Ok(false),
        Some(value) => value.as_bool().ok_or(Error::InvalidInput),
    }
}

#[cfg(test)]
mod passkey_policy_tests {
    use super::*;
    #[test]
    fn auto_approval_is_explicit_and_reloads_config_changes() {
        let dir = tempfile::tempdir_in(std::env::current_dir().unwrap()).unwrap();
        let file = dir.path().join("config.yaml");
        assert!(!passkey_auto_approve_at(dir.path()).unwrap());
        for (yaml, expected) in [
            ("passkeys:\n  auto_approve: true\n", Ok(true)),
            ("passkeys:\n  auto_approve: false\n", Ok(false)),
            (
                "passkeys:\n  auto_approve: 'true'\n",
                Err(Error::InvalidInput),
            ),
            ("[broken", Err(Error::InvalidInput)),
        ] {
            std::fs::write(&file, yaml).unwrap();
            assert_eq!(passkey_auto_approve_at(dir.path()), expected);
        }
    }
}
pub fn open() -> Result<Store> {
    let db = crate::issues::database_path().map_err(|_| Error::StorageFailure)?;
    open_at(&db)
}
pub fn open_at(db: &Path) -> Result<Store> {
    let root = db.parent().ok_or(Error::StorageFailure)?.join("secrets");
    Store::open(
        &root,
        &db.with_extension("sync.db"),
        backend::native(&home()?),
    )
}

/// Cards arrive through the fleet's authenticated SSH connection.
pub fn sync_machines(db: &Path, machines: &[hey_boss_secrets::Enrollment]) -> Result<()> {
    let mut store = open_at(db)?;
    for machine in machines {
        store.trust(machine)?;
    }
    store.reconcile()
}

/// Installer entry point for the machine identity used by encrypted fleet sync.
pub fn install() -> Result<()> {
    let home = home()?;
    backend::prepare_native(&home)?;
    let mut label = [0u8; 256];
    let label = if unsafe { libc::gethostname(label.as_mut_ptr().cast(), label.len()) } == 0 {
        String::from_utf8_lossy(&label[..label.iter().position(|b| *b == 0).unwrap_or(label.len())])
            .into_owned()
    } else {
        "local".into()
    };
    let initialized = open()?.initialize(&label);
    #[cfg(target_os = "macos")]
    let initialized = match initialized {
        Err(Error::StoreUnavailable) => {
            install_session::initialize(
                &std::env::current_exe().map_err(|_| Error::StorageFailure)?,
                &label,
            )?;
            open()?.enrollment()
        }
        result => result,
    };
    initialized.map(|_| ())
}

#[cfg(target_os = "macos")]
#[path = "secrets_install_session.rs"]
mod install_session;
