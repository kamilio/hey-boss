//! CLI-first import; this process never launches a provider or modifies source logs.
use hey_code_core::Store;
use serde_json::json;
use std::path::Path;

type Result<T> = std::result::Result<T, Box<dyn std::error::Error>>;
#[derive(Default)]
struct Counts {
    files: u64,
    records: u64,
    messages: u64,
    bytes: u64,
    errors: u64,
}
fn import(store: &mut Store, provider: &str, path: &Path, counts: &mut Counts) -> Result<()> {
    if path.is_dir() {
        for entry in std::fs::read_dir(path)? {
            let entry = entry?;
            let kind = entry.file_type()?;
            if (kind.is_dir()
                || (kind.is_file() && entry.path().extension().is_some_and(|s| s == "jsonl")))
                && let Err(error) = import(store, provider, &entry.path(), counts)
            {
                eprintln!("{}: {error}", entry.path().display());
                counts.errors += 1;
            }
        }
    } else {
        loop {
            let result = store.call(&json!({"op":"import","provider":provider,"path":path}))?;
            counts.records += result["records"].as_u64().unwrap_or(0);
            counts.messages += result["messages"].as_u64().unwrap_or(0);
            counts.bytes += result["bytesRead"].as_u64().unwrap_or(0);
            if result["hasMore"] != true {
                break;
            }
        }
        counts.files += 1;
    }
    Ok(())
}
fn run() -> Result<()> {
    let args: Vec<_> = std::env::args().skip(1).collect();
    if args.len() == 1 && args[0] == "--help" {
        println!(
            "hey-code-import DATABASE codex|claude FILE_OR_DIRECTORY...\nIndexes append-only JSONL logs in bounded batches. Repeat to import only new records.\nSource files are read-only. Importing history does not authorize provider execution."
        );
        return Ok(());
    }
    if args.len() < 3 || !["codex", "claude"].contains(&args[1].as_str()) {
        return Err("Use hey-code-import DATABASE codex|claude FILE_OR_DIRECTORY...".into());
    }
    let mut store = Store::open(Path::new(&args[0]))?;
    let mut counts = Counts::default();
    for path in &args[2..] {
        if let Err(error) = import(&mut store, &args[1], Path::new(path), &mut counts) {
            eprintln!("{path}: {error}");
            counts.errors += 1;
        }
    }
    println!(
        "{}",
        json!({"files":counts.files,"records":counts.records,"messages":counts.messages,"bytesRead":counts.bytes,"errors":counts.errors})
    );
    if counts.errors > 0 {
        return Err("Some sources could not be imported; see errors above".into());
    }
    Ok(())
}
fn main() {
    if let Err(error) = run() {
        eprintln!("hey-code-import: {error}");
        std::process::exit(1);
    }
}
