//! CLI-first import; this process never launches a provider or modifies source logs.
use base64::{Engine, engine::general_purpose::STANDARD};
use hey_code_core::Store;
use serde_json::{Value, json};
use std::{
    path::Path,
    process::{Command, Stdio},
};

type Result<T> = std::result::Result<T, Box<dyn std::error::Error>>;
#[derive(Default)]
struct Counts {
    files: u64,
    records: u64,
    messages: u64,
    bytes: u64,
    errors: u64,
}
fn import(
    store: &mut Store,
    provider: &str,
    path: &Path,
    counts: &mut Counts,
    owner: Option<&str>,
) -> Result<()> {
    if path.is_dir() {
        for entry in std::fs::read_dir(path)? {
            let entry = entry?;
            let kind = entry.file_type()?;
            if (kind.is_dir()
                || (kind.is_file() && entry.path().extension().is_some_and(|s| s == "jsonl")))
                && let Err(error) = import(store, provider, &entry.path(), counts, owner)
            {
                eprintln!("{}: {error}", entry.path().display());
                counts.errors += 1;
            }
        }
    } else {
        loop {
            let mut request = json!({"op":"import","provider":provider,"path":path});
            if let Some(owner) = owner {
                request["ownerNodeId"] = json!(owner);
            }
            let result = store.call(&request)?;
            counts.records += result["records"].as_u64().unwrap_or(0);
            counts.messages += result["messages"].as_u64().unwrap_or(0);
            counts.bytes += result["bytesRead"].as_u64().unwrap_or(0);
            if result["hasMore"] != true {
                if let Some(id) = result["threadId"].as_str() {
                    store.call(&json!({"op":"openThread","id":id}))?;
                }
                break;
            }
        }
        counts.files += 1;
    }
    Ok(())
}

fn owner(host: &str, action: &str, input: &Value) -> Result<Value> {
    let mut child = Command::new("hey-boss")
        .args(["agent", "history", "--host", host, action])
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()?;
    serde_json::to_writer(child.stdin.take().ok_or("Missing owner input")?, input)?;
    let output = child.wait_with_output()?;
    if !output.status.success() {
        return Err(String::from_utf8_lossy(&output.stderr)
            .trim()
            .to_owned()
            .into());
    }
    let result: Value = serde_json::from_slice(&output.stdout)?;
    if result["ok"] != true {
        return Err(result["error"]
            .as_str()
            .unwrap_or("History owner request failed")
            .into());
    }
    Ok(result)
}

fn remote_source(store: &mut Store, host: &str, source: &Value, counts: &mut Counts) -> Result<()> {
    const RECORD_LIMIT: usize = 16 * 1024 * 1024;
    let length = source["length"].as_u64().ok_or("Missing source length")?;
    let mut buffer = Vec::new();
    let mut read_offset = None;
    let mut read_anchor = Vec::new();
    loop {
        let mut prepare = source.clone();
        prepare["op"] = json!("prepareImport");
        let cursor = store.call(&prepare)?;
        if cursor["unchanged"] == true || cursor["stopped"] == true {
            break;
        }
        let offset = cursor["offset"].as_u64().ok_or("Missing import cursor")?;
        if read_offset.is_none() {
            read_offset = Some(offset);
            read_anchor =
                STANDARD.decode(cursor["anchor"].as_str().ok_or("Missing import anchor")?)?;
            if offset == length && !read_anchor.is_empty() {
                let response = owner(
                    host,
                    "read",
                    &json!({"provider":source["provider"],"path":source["path"],"device":source["device"],"inode":source["inode"],"minimum_length":length,"offset":offset,"length":0,"anchor":STANDARD.encode(&read_anchor)}),
                )?;
                if response["node_id"] != source["nodeId"]
                    || response["offset"].as_u64() != Some(offset)
                    || response["next_offset"].as_u64() != Some(offset)
                {
                    return Err("Invalid owner history cursor verification".into());
                }
            }
        }
        // Assemble a complete record outside the store transaction. Other readers stay responsive.
        while !buffer.contains(&b'\n') && read_offset.unwrap() < length {
            let bytes = (1024 * 1024)
                .min(RECORD_LIMIT + 1 - buffer.len())
                .min((length - read_offset.unwrap()) as usize);
            let response = owner(
                host,
                "read",
                &json!({"provider":source["provider"],"path":source["path"],"device":source["device"],"inode":source["inode"],"minimum_length":length,"offset":read_offset.unwrap(),"length":bytes,"anchor":STANDARD.encode(&read_anchor)}),
            )?;
            if response["node_id"] != source["nodeId"] {
                return Err("History source owner changed".into());
            }
            let chunk = STANDARD.decode(response["data"].as_str().ok_or("Missing source data")?)?;
            if chunk.is_empty()
                || chunk.len() > bytes
                || response["offset"].as_u64() != read_offset
                || response["next_offset"].as_u64()
                    != Some(read_offset.unwrap() + chunk.len() as u64)
            {
                return Err("Invalid owner history page".into());
            }
            read_offset = response["next_offset"].as_u64();
            counts.bytes += chunk.len() as u64;
            read_anchor.extend_from_slice(&chunk);
            if read_anchor.len() > 128 {
                read_anchor.drain(..read_anchor.len() - 128);
            }
            buffer.extend_from_slice(&chunk);
            if buffer
                .iter()
                .position(|b| *b == b'\n')
                .unwrap_or(buffer.len())
                >= RECORD_LIMIT
            {
                return Err("Provider record exceeds 16 MiB".into());
            }
        }
        let mut end = 0;
        for (record, position) in buffer
            .iter()
            .enumerate()
            .filter_map(|(i, b)| (*b == b'\n').then_some(i + 1))
            .enumerate()
        {
            if record == 128 || (end > 0 && position > 8 * 1024 * 1024) {
                break;
            }
            end = position;
        }
        let observed = if read_offset == Some(length) && !buffer[end..].contains(&b'\n') {
            length
        } else {
            offset + end as u64
        };
        let mut apply = source.clone();
        apply["op"] = json!("applyImport");
        apply["offset"] = json!(offset);
        apply["anchor"] = cursor["anchor"].clone();
        apply["data"] = json!(STANDARD.encode(&buffer[..end]));
        apply["observedLength"] = json!(observed);
        let result = store.call(&apply)?;
        if result["stopped"] == true {
            break;
        }
        if result["offset"].as_u64() != Some(offset + end as u64) {
            return Err("Unexpected import cursor".into());
        }
        counts.records += result["records"].as_u64().unwrap_or(0);
        counts.messages += result["messages"].as_u64().unwrap_or(0);
        buffer.drain(..end);
        if result["hasMore"] != true {
            break;
        }
    }
    let mut request = source.clone();
    request["op"] = json!("prepareImport");
    let result = store.call(&request)?;
    if let Some(id) = result["threadId"].as_str() {
        store.call(&json!({"op":"openThread","id":id}))?;
    }
    counts.files += 1;
    Ok(())
}

fn inventory(store: &mut Store, host: &str, provider: &str, counts: &mut Counts) -> Result<()> {
    let mut cursor = Value::Null;
    loop {
        let page = owner(host, "list", &json!({"provider":provider,"cursor":cursor}))?;
        for source in page["sources"]
            .as_array()
            .ok_or("Missing history sources")?
        {
            let mut source = source.clone();
            source["nodeId"] = page["node_id"].clone();
            let result = if host == "local" {
                import(
                    store,
                    provider,
                    Path::new(source["path"].as_str().ok_or("Missing source path")?),
                    counts,
                    Some(
                        page["node_id"]
                            .as_str()
                            .filter(|node| !node.is_empty())
                            .ok_or("Missing local owner identity")?,
                    ),
                )
            } else {
                remote_source(store, host, &source, counts)
            };
            if let Err(error) = result {
                eprintln!(
                    "{}: {error}",
                    source["path"].as_str().unwrap_or("History source")
                );
                counts.errors += 1;
            }
        }
        if page["has_more"] != true {
            break;
        }
        let next = page["cursor"].clone();
        if next.is_null() || next == cursor {
            return Err("History inventory did not advance".into());
        }
        cursor = next;
    }
    Ok(())
}
fn run() -> Result<()> {
    let args: Vec<_> = std::env::args().skip(1).collect();
    if args.len() == 1 && args[0] == "--help" {
        println!(
            "hey-code-import DATABASE codex|claude FILE_OR_DIRECTORY...\nhey-code-import DATABASE codex|claude --host NODE [FILE...]\nIndexes append-only JSONL logs in bounded batches. Repeat to import only new records.\nWith --host and no files, discovers the owner's provider history. Source files are read-only.\nImporting history does not authorize provider execution."
        );
        println!(
            "hey-code-import DATABASE t3 THREAD_ID_OR_LINK\nImports a snapshot from T3 on this Mac; repeat to finish an interrupted import."
        );
        return Ok(());
    }
    if args.len() == 3 && args[1] == "t3" {
        let mut store = Store::open(Path::new(&args[0]))?;
        loop {
            let progress = store.call(&json!({"op":"importT3Thread","threadId":args[2]}))?;
            if progress["hasMore"] != true {
                if let Some(id) = progress["threadId"].as_str() {
                    store.call(&json!({"op":"openThread","id":id}))?;
                }
                println!("{progress}");
                return Ok(());
            }
        }
    }
    if args.len() < 3 || !["codex", "claude"].contains(&args[1].as_str()) {
        return Err("Use hey-code-import DATABASE codex|claude FILE_OR_DIRECTORY...".into());
    }
    let mut store = Store::open(Path::new(&args[0]))?;
    let mut counts = Counts::default();
    let (host, paths) = if args[2] == "--host" {
        (
            Some(args.get(3).ok_or("Missing history host")?.as_str()),
            &args[4..],
        )
    } else {
        (None, &args[2..])
    };
    if let Some(host) = host.filter(|_| paths.is_empty()) {
        inventory(&mut store, host, &args[1], &mut counts)?;
    }
    for path in paths {
        let result = if let Some(host) = host.filter(|host| *host != "local") {
            (|| {
                let response = owner(
                    host,
                    "read",
                    &json!({"provider":args[1],"path":path,"offset":0,"length":0}),
                )?;
                let mut source = response["source"].clone();
                source["nodeId"] = response["node_id"].clone();
                remote_source(&mut store, host, &source, &mut counts)
            })()
        } else {
            import(&mut store, &args[1], Path::new(path), &mut counts, None)
        };
        if let Err(error) = result {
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
