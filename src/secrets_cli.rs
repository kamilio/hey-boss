use clap::{Args, Subcommand};
use hey_boss_secrets::{Error, MAX_SECRET, Result, Secret, backend};
use std::{
    io::{IsTerminal, Read, Write},
    path::PathBuf,
};

#[derive(Args)]
pub struct Options {
    #[command(subcommand)]
    action: Action,
}
#[derive(Subcommand)]
enum Action {
    /// Initialize local secret storage and this machine’s identity.
    Install,
    /// Create this machine's local identity. Linux creates a GPG key if needed.
    Init {
        #[arg(long)]
        label: Option<String>,
    },
    /// Print only this machine's signed public enrollment card.
    Identity,
    /// Exchange public enrollment cards over an already trusted SSH connection.
    Enroll { host: String },
    /// Pin a public enrollment card, after verifying its source (for example SSH).
    Trust {
        #[arg(long)]
        file: Option<PathBuf>,
    },
    /// Metadata only; never decrypts secret values.
    List,
    /// Native macOS passkeys backed by the encrypted secrets store.
    Passkeys {
        #[command(subcommand)]
        action: PasskeyAction,
    },
    /// Read bytes from stdin or a file; print only resulting metadata.
    Put {
        name: String,
        #[arg(long)]
        file: Option<PathBuf>,
        #[arg(long,default_value="value",value_parser=["value","bundle","blob","cookies"])]
        kind: String,
        #[arg(long)]
        expected: Option<String>,
    },
    /// Export to a private file, or explicitly to a pipe with --stdout.
    Get {
        name: String,
        #[arg(long, required_unless_present = "stdout", conflicts_with = "stdout")]
        file: Option<PathBuf>,
        #[arg(long)]
        stdout: bool,
    },
    /// Publish a signed deletion. Offline peers learn it when they reconnect.
    Delete { name: String },
    /// Import one export-pass JSON item from stdin or a file, including its native passkey.
    /// With --reference, import a single field from the Agents vault instead.
    Import {
        name: String,
        #[arg(long, conflicts_with = "file")]
        reference: Option<String>,
        #[arg(long)]
        file: Option<PathBuf>,
        #[arg(long, requires = "reference", value_parser=["value","bundle","blob","cookies"])]
        kind: Option<String>,
        #[arg(long, requires_all = ["reference", "keychain_account"])]
        keychain_service: Option<String>,
        #[arg(long, requires = "keychain_service")]
        keychain_account: Option<String>,
    },
    /// Version-one private SDK protocol. Never connect stdout to a log.
    #[command(hide = true)]
    Rpc,
}
#[derive(Subcommand)]
enum PasskeyAction {
    #[command(hide = true)]
    Policy,
    /// List accounts without exporting private keys.
    List,
    /// Export the full passkey JSON, including its private key, to a private file or pipe.
    Get {
        id: String,
        #[arg(long, required_unless_present = "stdout", conflicts_with = "stdout")]
        file: Option<PathBuf>,
        #[arg(long)]
        stdout: bool,
    },
    /// Remove a passkey from every enrolled machine through encrypted sync.
    Delete { id: String },
    /// Private native-provider protocol. Never connect stdout to a log.
    #[command(hide = true)]
    Rpc,
}
fn input(file: Option<&PathBuf>, limit: usize) -> Result<Secret> {
    let reader: Box<dyn Read> = match file {
        Some(path) => Box::new(std::fs::File::open(path).map_err(|_| Error::StorageFailure)?),
        None => {
            if std::io::stdin().is_terminal() {
                return Err(Error::InvalidInput);
            }
            Box::new(std::io::stdin())
        }
    };
    let mut bytes = Vec::new();
    reader
        .take(limit as u64 + 1)
        .read_to_end(&mut bytes)
        .map_err(|_| Error::StorageFailure)?;
    let secret = Secret::new(bytes);
    if secret.expose().len() > limit {
        return Err(Error::TooLarge);
    }
    Ok(secret)
}
fn json(value: impl serde::Serialize) -> Result<()> {
    serde_json::to_writer(std::io::stdout().lock(), &value).map_err(|_| Error::StorageFailure)?;
    println!();
    Ok(())
}
fn execute(options: &Options) -> Result<()> {
    let mut store = hey_boss::secrets::open()?;
    match &options.action {
        Action::Install => {
            hey_boss::secrets::install()?;
            json(serde_json::json!({"installed":true}))
        }
        Action::Init { label } => {
            backend::prepare_native(&hey_boss::secrets::home()?)?;
            let label = label
                .clone()
                .unwrap_or_else(|| std::env::var("HOSTNAME").unwrap_or_else(|_| "local".into()));
            json(store.initialize(&label)?)
        }
        Action::Identity => json(store.enrollment()?),
        Action::Trust { file } => {
            let bytes = input(file.as_ref(), 16384)?;
            let card = serde_json::from_slice(bytes.expose()).map_err(|_| Error::InvalidInput)?;
            store.trust(&card)?;
            store.reconcile()?;
            json(serde_json::json!({"trusted":true}))
        }
        Action::List => json(store.inventory()?),
        Action::Passkeys { action } => match action {
            PasskeyAction::Policy => json(
                serde_json::json!({"ok":true,"result":{"auto_approve":hey_boss::secrets::passkey_auto_approve()?}}),
            ),
            PasskeyAction::List => json(hey_boss_secrets::passkeys::list(&mut store)?),
            PasskeyAction::Get { id, file, stdout } => {
                if *stdout && std::io::stdout().is_terminal() {
                    return Err(Error::InvalidInput);
                }
                let bytes = hey_boss_secrets::passkeys::get(&mut store, id)?;
                if let Some(file) = file {
                    backend::write_private(file, bytes.expose())
                } else {
                    std::io::stdout()
                        .lock()
                        .write_all(bytes.expose())
                        .map_err(|_| Error::StorageFailure)
                }
            }
            PasskeyAction::Delete { id } => json(hey_boss_secrets::passkeys::execute(
                &mut store,
                hey_boss_secrets::passkeys::Request::Delete { id: id.clone() },
            )?),
            PasskeyAction::Rpc => {
                if std::io::stdout().is_terminal() {
                    return Err(Error::InvalidInput);
                }
                let bytes = input(None, MAX_SECRET)?;
                let response = hey_boss_secrets::passkeys::serve(&mut store, bytes.expose());
                std::io::stdout()
                    .lock()
                    .write_all(response.expose())
                    .map_err(|_| Error::StorageFailure)
            }
        },
        Action::Enroll { host } => {
            if host.is_empty()
                || host.starts_with('-')
                || !host
                    .bytes()
                    .all(|b| b.is_ascii_alphanumeric() || b"._-@".contains(&b))
            {
                return Err(Error::InvalidInput);
            }
            let local = store.enrollment()?;
            let ssh = |command: String| {
                let mut cmd = std::process::Command::new("ssh");
                cmd.args([
                    "-o",
                    "BatchMode=yes",
                    "-o",
                    "StrictHostKeyChecking=yes",
                    "-o",
                    "ConnectTimeout=10",
                    host,
                    &command,
                ]);
                cmd
            };
            backend::command(ssh("~/.local/bin/hey-boss secrets install".into()), &[])?;
            let output =
                backend::command(ssh("~/.local/bin/hey-boss secrets identity".into()), &[])?;
            let remote =
                serde_json::from_slice(output.expose()).map_err(|_| Error::InvalidRecord)?;
            store.trust(&remote)?;
            let card = serde_json::to_vec(&local).map_err(|_| Error::InvalidRecord)?;
            backend::command(ssh("~/.local/bin/hey-boss secrets trust".into()), &card)?;
            store.reconcile()?;
            json(remote)
        }
        Action::Put {
            name,
            file,
            kind,
            expected,
        } => {
            let bytes = input(file.as_ref(), MAX_SECRET)?;
            json(store.put(name, bytes.expose(), kind, expected.as_deref())?)
        }
        Action::Get { name, file, stdout } => {
            if *stdout && std::io::stdout().is_terminal() {
                return Err(Error::InvalidInput);
            }
            let bytes = store.get(name)?;
            if let Some(file) = file {
                backend::write_private(file, bytes.expose())
            } else {
                std::io::stdout()
                    .lock()
                    .write_all(bytes.expose())
                    .map_err(|_| Error::StorageFailure)
            }
        }
        Action::Delete { name } => json(store.delete(name)?),
        Action::Import {
            name,
            reference,
            file,
            kind,
            keychain_service,
            keychain_account,
        } => {
            if let Some(reference) = reference {
                let bytes = hey_boss_secrets::provision::read(
                    &hey_boss::secrets::home()?,
                    reference,
                    keychain_service.as_deref().zip(keychain_account.as_deref()),
                )?;
                json(store.put(
                    name,
                    bytes.expose(),
                    kind.as_deref().unwrap_or("value"),
                    None,
                )?)
            } else {
                let bytes = input(file.as_ref(), MAX_SECRET)?;
                json(hey_boss_secrets::passkeys::import_item(
                    &mut store,
                    name,
                    bytes.expose(),
                )?)
            }
        }
        Action::Rpc => {
            if std::io::stdout().is_terminal() {
                return Err(Error::InvalidInput);
            }
            let bytes = input(None, 2 * MAX_SECRET)?;
            let reply = hey_boss_secrets::client::serve(&mut store, bytes.expose());
            std::io::stdout()
                .lock()
                .write_all(reply.expose())
                .map_err(|_| Error::StorageFailure)
        }
    }
}
pub fn run(options: &Options) -> std::io::Result<()> {
    execute(options).inspect_err(|_err| {
        #[cfg(target_os = "macos")]
        if *_err == Error::StoreUnavailable && matches!(options.action, Action::Install | Action::Init { .. }) {
            eprintln!("Unlock the login Keychain and retry. For a pre-Rust enrollment, see packages/hey-boss-secrets/README.md#older-macs.");
        }
    }).map_err(std::io::Error::other)
}

#[cfg(test)]
mod tests {
    use super::*;
    use clap::Parser;

    #[derive(Parser)]
    struct Cli {
        #[command(flatten)]
        options: Options,
    }

    #[test]
    fn import_accepts_stdin_or_file_and_preserves_reference_imports() {
        let cli = Cli::try_parse_from(["secrets", "import", "example/alice"]).unwrap();
        assert!(matches!(
            cli.options.action,
            Action::Import {
                reference: None,
                file: None,
                kind: None,
                ..
            }
        ));
        let cli =
            Cli::try_parse_from(["secrets", "import", "example/alice", "--file", "item.json"])
                .unwrap();
        assert!(matches!(
            cli.options.action,
            Action::Import {
                reference: None,
                file: Some(_),
                ..
            }
        ));
        let cli = Cli::try_parse_from([
            "secrets",
            "import",
            "example/alice",
            "--reference",
            "op://Agents/Test/password",
        ])
        .unwrap();
        assert!(matches!(
            cli.options.action,
            Action::Import {
                reference: Some(_),
                file: None,
                kind: None,
                ..
            }
        ));
        for args in [
            vec![
                "--reference",
                "op://Agents/Test/password",
                "--file",
                "item.json",
            ],
            vec!["--kind", "bundle"],
            vec![
                "--keychain-service",
                "service",
                "--keychain-account",
                "account",
            ],
        ] {
            assert!(
                Cli::try_parse_from(
                    ["secrets", "import", "example/alice"]
                        .into_iter()
                        .chain(args)
                )
                .is_err()
            );
        }
    }
}
