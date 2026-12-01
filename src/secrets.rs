//! Local encrypted store integration; deliberately independent of the database service.
use hey_boss_secrets::{Error, Result, Store, backend};
use std::path::{Path, PathBuf};
pub fn home() -> Result<PathBuf> {
    std::env::var_os("HOME")
        .map(PathBuf::from)
        .filter(|p| p.is_absolute())
        .ok_or(Error::StoreUnavailable)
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
