//! Read-only provider history on its owning machine. Discovery spools filenames,
//! never transcript bodies; each directory is enumerated once per discovery pass.
use base64::{Engine, engine::general_purpose::STANDARD};
use rusqlite::{Connection, OptionalExtension, params};
use serde_json::{Value, json};
use std::{
    fs::{self, DirBuilder, File, OpenOptions},
    io::{self, Read, Seek, SeekFrom},
    os::unix::fs::{DirBuilderExt, MetadataExt, OpenOptionsExt},
    path::{Component, Path, PathBuf},
    time::{Duration, SystemTime, UNIX_EPOCH},
};

const CHUNK: usize = 1024 * 1024;
const SCAN_IDLE_SECONDS: i64 = 600;
type Result<T> = std::result::Result<T, Box<dyn std::error::Error + Send + Sync>>;
fn invalid(message: &str) -> io::Error {
    io::Error::other(message)
}
fn field<'a>(value: &'a Value, name: &str) -> Result<&'a str> {
    value[name]
        .as_str()
        .filter(|s| !s.is_empty())
        .ok_or_else(|| invalid(&format!("Missing history {name}")).into())
}
fn roots(home: &Path, provider: &str) -> Result<Vec<PathBuf>> {
    let paths = match provider {
        "codex" => {
            let base = std::env::var_os("CODEX_HOME")
                .map(PathBuf::from)
                .unwrap_or_else(|| home.join(".codex"));
            vec![base.join("sessions"), base.join("archived_sessions")]
        }
        "claude" => vec![
            std::env::var_os("CLAUDE_CONFIG_DIR")
                .map(PathBuf::from)
                .unwrap_or_else(|| home.join(".claude"))
                .join("projects"),
        ],
        _ => return Err(invalid("History provider must be codex or claude").into()),
    };
    let mut roots = vec![];
    for path in paths {
        match path.canonicalize() {
            Ok(path) if path.is_dir() => roots.push(path),
            Ok(_) => return Err(invalid("Provider history root is not a directory").into()),
            Err(error) if error.kind() == io::ErrorKind::NotFound => {}
            Err(error) => return Err(error.into()),
        }
    }
    Ok(roots)
}

pub fn request(home: &Path, state: &Path, node: &str, value: &Value) -> io::Result<Value> {
    let run = || -> Result<Value> {
        let provider = field(value, "provider")?;
        let roots = roots(home, provider)?;
        match value["action"].as_str() {
            Some("history_list") => list(state, node, provider, &roots, value),
            Some("history_read") => read(node, provider, &roots, value),
            _ => Err(invalid("Unknown provider history action").into()),
        }
    };
    run().map_err(io::Error::other)
}

fn spool(state: &Path) -> Result<Connection> {
    let directory = state.join("agent-history");
    DirBuilder::new()
        .recursive(true)
        .mode(0o700)
        .create(&directory)?;
    let path = directory.join("discovery.db");
    OpenOptions::new()
        .create(true)
        .append(true)
        .mode(0o600)
        .custom_flags(libc::O_NOFOLLOW)
        .open(&path)?;
    let db = Connection::open(path)?;
    db.busy_timeout(Duration::from_secs(5))?;
    db.execute_batch("PRAGMA foreign_keys=ON; PRAGMA journal_mode=WAL;
        CREATE TABLE IF NOT EXISTS scans(id TEXT PRIMARY KEY,provider TEXT NOT NULL,roots TEXT NOT NULL,touched INTEGER NOT NULL);
        CREATE TABLE IF NOT EXISTS entries(sequence INTEGER PRIMARY KEY AUTOINCREMENT,scan TEXT NOT NULL REFERENCES scans(id) ON DELETE CASCADE,path TEXT NOT NULL,directory INTEGER NOT NULL,expanded INTEGER NOT NULL DEFAULT 0);
        CREATE INDEX IF NOT EXISTS history_entries ON entries(scan,sequence);
        CREATE INDEX IF NOT EXISTS history_files ON entries(scan,sequence) WHERE directory=0;
        CREATE INDEX IF NOT EXISTS history_directories ON entries(scan,sequence) WHERE directory=1 AND expanded=0;")?;
    Ok(db)
}
fn source(provider: &str, path: &Path, meta: &fs::Metadata) -> Value {
    json!({"provider":provider,"path":path,"device":meta.dev(),"inode":meta.ino(),"length":meta.len(),"modified":meta.mtime(),"nanos":meta.mtime_nsec()})
}
fn list(
    state: &Path,
    node: &str,
    provider: &str,
    roots: &[PathBuf],
    value: &Value,
) -> Result<Value> {
    let mut db = spool(state)?;
    let tx = db.transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;
    let now = SystemTime::now().duration_since(UNIX_EPOCH)?.as_secs() as i64;
    let roots_json = serde_json::to_string(roots)?;
    let (scan, mut after) = if value["cursor"].is_null() {
        tx.execute(
            "DELETE FROM scans WHERE touched<?1",
            [now - SCAN_IDLE_SECONDS],
        )?;
        let scan: String = tx.query_row("SELECT lower(hex(randomblob(16)))", [], |r| r.get(0))?;
        tx.execute(
            "INSERT INTO scans(id,provider,roots,touched) VALUES(?1,?2,?3,?4)",
            params![scan, provider, roots_json, now],
        )?;
        for root in roots.iter().rev() {
            tx.execute(
                "INSERT INTO entries(scan,path,directory) VALUES(?1,?2,1)",
                params![
                    scan,
                    root.to_str()
                        .ok_or_else(|| invalid("History source path is not UTF-8"))?
                ],
            )?;
        }
        (scan, 0)
    } else {
        let scan = field(&value["cursor"], "scan")?;
        let after = value["cursor"]["after"]
            .as_i64()
            .filter(|n| *n >= 0)
            .ok_or_else(|| invalid("Invalid history discovery cursor"))?;
        let saved: Option<(String, String)> = tx
            .query_row(
                "SELECT provider,roots FROM scans WHERE id=?1 AND touched>=?2",
                params![scan, now - SCAN_IDLE_SECONDS],
                |r| Ok((r.get(0)?, r.get(1)?)),
            )
            .optional()?;
        if saved != Some((provider.to_owned(), roots_json)) {
            return Err(invalid(
                "History discovery expired or provider roots changed; restart discovery",
            )
            .into());
        }
        tx.execute(
            "UPDATE scans SET touched=?2 WHERE id=?1",
            params![scan, now],
        )?;
        (scan.to_owned(), after)
    };
    let mut sources = vec![];
    let mut progress = None;
    for _ in 0..128 {
        let next: Option<(i64,String)> = tx.query_row("SELECT sequence,path FROM entries WHERE scan=?1 AND directory=0 AND sequence>?2 ORDER BY sequence LIMIT 1",params![scan,after],|r| Ok((r.get(0)?,r.get(1)?))).optional()?;
        if let Some((sequence, path)) = next {
            let path = Path::new(&path);
            match safe_open(roots, path, false) {
                Ok(file) => sources.push(source(provider, path, &file.metadata()?)),
                Err(error) if error.kind() == io::ErrorKind::NotFound => {}
                Err(error) => return Err(error.into()),
            }
            after = sequence;
            if sources.len() == 64 {
                break;
            }
            continue;
        }
        if progress.is_some() || !sources.is_empty() {
            break;
        }
        // Descend into the newest child before its siblings. Files append after
        // the saved numeric cursor even when their directory precedes it.
        let directory: Option<(i64,String)> = tx.query_row("SELECT sequence,path FROM entries WHERE scan=?1 AND directory=1 AND expanded=0 ORDER BY sequence DESC LIMIT 1",[&scan],|r| Ok((r.get(0)?,r.get(1)?))).optional()?;
        let Some((sequence, path)) = directory else {
            break;
        };
        let path = Path::new(&path);
        // Each directory is streamed into SQLite once; later requests page its index.
        match safe_open(roots, path, true) {
            Ok(_) => {
                let mut insert =
                    tx.prepare_cached("INSERT INTO entries(scan,path,directory) VALUES(?1,?2,?3)")?;
                for entry in fs::read_dir(path)? {
                    let entry = entry?;
                    let kind = entry.file_type()?;
                    if kind.is_dir()
                        || kind.is_file() && entry.path().extension().is_some_and(|s| s == "jsonl")
                    {
                        let path = entry.path();
                        if let Some(path) = path.to_str() {
                            insert.execute(params![scan, path, kind.is_dir()])?;
                        }
                    }
                }
            }
            Err(error) if error.kind() == io::ErrorKind::NotFound => {}
            Err(error) => return Err(error.into()),
        }
        tx.execute(
            "UPDATE entries SET expanded=1 WHERE sequence=?1",
            [sequence],
        )?;
        // Empty descents still advance the opaque cursor. This field is not
        // required on input: retries can explore further without skipping files.
        progress = Some(sequence);
    }
    let more: bool = tx.query_row(
        "SELECT EXISTS(SELECT 1 FROM entries WHERE scan=?1 AND directory=0 AND sequence>?2) OR EXISTS(SELECT 1 FROM entries WHERE scan=?1 AND directory=1 AND expanded=0)",
        params![scan, after],
        |r| r.get(0),
    )?;
    tx.commit()?;
    Ok(
        json!({"ok":true,"node_id":node,"sources":sources,"cursor":{"scan":scan,"after":after,"progress":progress},"has_more":more}),
    )
}

// Open each component without following links. A renamed parent cannot turn a
// previously validated source into a read outside the provider's log directory.
fn safe_open(roots: &[PathBuf], path: &Path, directory: bool) -> io::Result<File> {
    use std::{
        ffi::CString,
        os::{
            fd::{AsRawFd, FromRawFd},
            unix::ffi::OsStrExt,
        },
    };
    let root = roots
        .iter()
        .find(|root| path.starts_with(root))
        .ok_or_else(|| invalid("History source is outside provider log storage"))?;
    let relative = path
        .strip_prefix(root)
        .map_err(|_| invalid("Invalid history source path"))?;
    let components = relative
        .components()
        .map(|part| match part {
            Component::Normal(name) => Ok(name),
            _ => Err(invalid("Invalid history source path")),
        })
        .collect::<io::Result<Vec<_>>>()?;
    if !directory && path.extension().is_none_or(|s| s != "jsonl") {
        return Err(invalid("History source must be a JSONL file"));
    }
    let mut file = OpenOptions::new()
        .read(true)
        .custom_flags(libc::O_DIRECTORY | libc::O_NOFOLLOW | libc::O_CLOEXEC)
        .open(root)?;
    for (index, name) in components.iter().enumerate() {
        let name =
            CString::new(name.as_bytes()).map_err(|_| invalid("Invalid history source path"))?;
        let flags = libc::O_RDONLY
            | libc::O_NOFOLLOW
            | libc::O_CLOEXEC
            | libc::O_NONBLOCK
            | if directory || index + 1 < components.len() {
                libc::O_DIRECTORY
            } else {
                0
            };
        let fd = unsafe { libc::openat(file.as_raw_fd(), name.as_ptr(), flags) };
        if fd < 0 {
            return Err(io::Error::last_os_error());
        }
        file = unsafe { File::from_raw_fd(fd) };
    }
    let metadata = file.metadata()?;
    if if directory {
        !metadata.is_dir()
    } else {
        !metadata.is_file()
    } {
        return Err(invalid("History source must be a regular file"));
    }
    Ok(file)
}
fn read(node: &str, provider: &str, roots: &[PathBuf], value: &Value) -> Result<Value> {
    let path = Path::new(field(value, "path")?);
    if !path.is_absolute() {
        return Err(invalid("History path must be absolute on its owner").into());
    }
    let path = path.canonicalize()?;
    let mut file = safe_open(roots, &path, false)?;
    let meta = file.metadata()?;
    let offset = value
        .get("offset")
        .map(|v| v.as_u64().ok_or_else(|| invalid("Invalid history offset")))
        .transpose()?
        .unwrap_or(0);
    if offset > 0 && (value.get("minimum_length").is_none() || value.get("anchor").is_none()) {
        return Err(invalid("Continued history reads require minimum_length and anchor").into());
    }
    match (value.get("device"), value.get("inode")) {
        (None, None) if offset == 0 => {}
        (Some(device), Some(inode))
            if device.as_u64() == Some(meta.dev()) && inode.as_u64() == Some(meta.ino()) => {}
        _ => {
            return Err(
                invalid("History source identity changed; existing history was preserved").into(),
            );
        }
    }
    let minimum = value
        .get("minimum_length")
        .map(|v| {
            v.as_u64()
                .ok_or_else(|| invalid("Invalid history minimum length"))
        })
        .transpose()?
        .unwrap_or(offset);
    if offset > meta.len() || minimum > meta.len() {
        return Err(invalid("History source was truncated; existing history was preserved").into());
    }
    if let Some(anchor) = value.get("anchor") {
        let encoded = anchor
            .as_str()
            .filter(|s| s.len() <= 172)
            .ok_or_else(|| invalid("Invalid history anchor"))?;
        let anchor = STANDARD.decode(encoded)?;
        if anchor.len() > 128 || anchor.len() as u64 > offset {
            return Err(invalid("Invalid history anchor").into());
        }
        file.seek(SeekFrom::Start(offset - anchor.len() as u64))?;
        let mut actual = vec![0; anchor.len()];
        file.read_exact(&mut actual)?;
        if actual != anchor {
            return Err(invalid(
                "History source changed before its saved cursor; existing history was preserved",
            )
            .into());
        }
    }
    file.seek(SeekFrom::Start(offset))?;
    let length = value
        .get("length")
        .map(|v| {
            v.as_u64()
                .filter(|n| *n <= CHUNK as u64)
                .ok_or_else(|| invalid("History read length must be at most 1 MiB"))
        })
        .transpose()?
        .unwrap_or(CHUNK as u64);
    let mut bytes = vec![0; length.min(meta.len() - offset) as usize];
    file.read_exact(&mut bytes)?;
    let next = offset + bytes.len() as u64;
    Ok(
        json!({"ok":true,"node_id":node,"source":source(provider,&path,&meta),"offset":offset,"next_offset":next,"data":STANDARD.encode(bytes),"has_more":next<meta.len()}),
    )
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::{io::Write, os::unix::fs::symlink, time::Instant};
    struct Fixture {
        temp: tempfile::TempDir,
        roots: Vec<PathBuf>,
        state: PathBuf,
    }
    impl Fixture {
        fn new() -> Self {
            let temp = tempfile::Builder::new()
                .prefix(".history-reader-")
                .tempdir_in(env!("CARGO_MANIFEST_DIR"))
                .unwrap();
            let root = temp.path().join("logs");
            fs::create_dir(&root).unwrap();
            Self {
                state: temp.path().join("state"),
                roots: vec![root],
                temp,
            }
        }
        fn list(&self, cursor: Value) -> Value {
            list(
                &self.state,
                "owner-node",
                "claude",
                &self.roots,
                &json!({"cursor":cursor}),
            )
            .unwrap()
        }
        fn read(&self, value: Value) -> Result<Value> {
            read("owner-node", "claude", &self.roots, &value)
        }
    }
    #[test]
    fn history_chunk_reads_preserve_identity_partial_lines_and_reject_changed_sources() {
        let f = Fixture::new();
        let path = f.roots[0].join("session.jsonl");
        let bytes = vec![b'x'; CHUNK * 2 + 17];
        fs::write(&path, &bytes).unwrap();
        let first = f.read(json!({"path":path,"offset":0})).unwrap();
        let metadata = f.read(json!({"path":path,"length":0})).unwrap();
        assert_eq!(metadata["source"], first["source"]);
        assert_eq!(metadata["offset"], 0);
        assert_eq!(metadata["next_offset"], 0);
        assert_eq!(metadata["data"], "");
        assert_eq!(metadata["has_more"], true);
        let source = &first["source"];
        assert_eq!(first["node_id"], "owner-node");
        assert_eq!(first["next_offset"], CHUNK);
        assert_eq!(
            STANDARD.decode(first["data"].as_str().unwrap()).unwrap(),
            bytes[..CHUNK]
        );
        let mut next = json!({"path":path,"device":source["device"],"inode":source["inode"],"offset":CHUNK,"minimum_length":bytes.len(),"anchor":STANDARD.encode(&bytes[CHUNK-128..CHUNK])});
        let second = f.read(next.clone()).unwrap();
        assert_eq!(second["has_more"], true);
        next["offset"] = json!(CHUNK * 2);
        let last = f.read(next.clone()).unwrap();
        assert_eq!(last["has_more"], false);
        assert_eq!(
            STANDARD.decode(last["data"].as_str().unwrap()).unwrap(),
            vec![b'x'; 17]
        );
        OpenOptions::new()
            .append(true)
            .open(&path)
            .unwrap()
            .write_all(b"\nappended\n")
            .unwrap();
        next["offset"] = json!(bytes.len());
        let appended = f.read(next.clone()).unwrap();
        assert_eq!(
            STANDARD.decode(appended["data"].as_str().unwrap()).unwrap(),
            b"\nappended\n"
        );
        next["anchor"] = json!(STANDARD.encode(b"wrong"));
        assert!(
            f.read(next.clone())
                .unwrap_err()
                .to_string()
                .contains("saved cursor")
        );
        next["anchor"] = json!("");
        next["offset"] = json!(0);
        fs::write(&path, b"short\n").unwrap();
        assert!(
            f.read(next.clone())
                .unwrap_err()
                .to_string()
                .contains("truncated")
        );
        next["minimum_length"] = json!(0);
        fs::rename(&path, path.with_extension("old")).unwrap();
        fs::write(&path, b"replacement\n").unwrap();
        assert!(
            f.read(next)
                .unwrap_err()
                .to_string()
                .contains("identity changed")
        );
    }
    #[test]
    fn history_inventory_includes_children_but_never_credential_paths_or_symlinks() {
        let f = Fixture::new();
        let child = f.roots[0].join("project/session/subagents");
        fs::create_dir_all(&child).unwrap();
        fs::write(f.roots[0].join("parent.jsonl"), b"{}\n").unwrap();
        fs::write(child.join("agent-child.jsonl"), b"{}\n").unwrap();
        let outside = f.temp.path().join("credentials.jsonl");
        fs::write(&outside, b"secret").unwrap();
        symlink(&outside, f.roots[0].join("linked.jsonl")).unwrap();
        symlink(f.temp.path(), f.roots[0].join("escape")).unwrap();
        fs::write(f.roots[0].join("credentials.json"), b"secret").unwrap();
        let mut cursor = Value::Null;
        let mut paths = vec![];
        loop {
            let page = f.list(cursor.clone());
            paths.extend(
                page["sources"]
                    .as_array()
                    .unwrap()
                    .iter()
                    .map(|s| s["path"].as_str().unwrap().to_owned()),
            );
            cursor = page["cursor"].clone();
            if page["has_more"] == false {
                break;
            }
        }
        assert_eq!(paths.len(), 2);
        assert!(paths.iter().any(|p| p.ends_with("agent-child.jsonl")));
        for path in [
            outside,
            f.roots[0].join("linked.jsonl"),
            f.roots[0].join("escape/credentials.jsonl"),
            f.roots[0].join("credentials.json"),
        ] {
            assert!(f.read(json!({"path":path})).is_err(), "{}", path.display());
        }
        assert!(!f.state.join("agent-sessions").exists());
    }
    #[test]
    fn history_large_directory_is_spooled_once_and_later_pages_are_indexed() {
        let f = Fixture::new();
        for n in 0..4096 {
            fs::write(f.roots[0].join(format!("session-{n}.jsonl")), b"{}\n").unwrap();
        }
        let started = Instant::now();
        let first = f.list(Value::Null);
        let initial = started.elapsed();
        assert!(first["sources"].as_array().unwrap().len() <= 64);
        fs::write(f.roots[0].join("added-after-snapshot.jsonl"), b"{}\n").unwrap();
        let mut count = first["sources"].as_array().unwrap().len();
        let mut cursor = first["cursor"].clone();
        let mut durations = vec![];
        loop {
            let start = Instant::now();
            let page = f.list(cursor);
            durations.push(start.elapsed());
            let sources = page["sources"].as_array().unwrap();
            assert!(sources.len() <= 64);
            assert!(sources.iter().all(|s| {
                !s["path"]
                    .as_str()
                    .unwrap()
                    .ends_with("added-after-snapshot.jsonl")
            }));
            count += sources.len();
            cursor = page["cursor"].clone();
            if page["has_more"] == false {
                break;
            }
        }
        assert_eq!(count, 4096);
        let db = spool(&f.state).unwrap();
        assert_eq!(
            db.query_row(
                "SELECT count(*) FROM entries WHERE scan=?1",
                [cursor["scan"].as_str().unwrap()],
                |r| r.get::<_, i64>(0)
            )
            .unwrap(),
            4097
        );
        let plan:String=db.query_row("EXPLAIN QUERY PLAN SELECT sequence,path FROM entries WHERE scan=?1 AND directory=0 AND sequence>?2 ORDER BY sequence LIMIT 1",params![cursor["scan"].as_str().unwrap(),0],|r|r.get(3)).unwrap();
        assert!(plan.contains("history_files"), "{plan}");
        let plan:String=db.query_row("EXPLAIN QUERY PLAN SELECT sequence,path FROM entries WHERE scan=?1 AND directory=1 AND expanded=0 ORDER BY sequence DESC LIMIT 1",[cursor["scan"].as_str().unwrap()],|r|r.get(3)).unwrap();
        assert!(plan.contains("history_directories"), "{plan}");
        durations.sort();
        eprintln!(
            "HISTORY_DISCOVERY files=4096 first_ms={:.2} page_p95_ms={:.2} pages={}",
            initial.as_secs_f64() * 1000.0,
            durations[durations.len() * 95 / 100].as_secs_f64() * 1000.0,
            durations.len() + 1
        );
        let terminal = f.list(cursor);
        assert_eq!(terminal["sources"], json!([]));
        assert_eq!(terminal["has_more"], false);
    }
    #[test]
    fn history_nested_sibling_directories_reach_sources_in_three_pages_and_preserve_retries() {
        let f = Fixture::new();
        for n in 0..1024 {
            let directory = f.roots[0].join(format!("project-{n}/session"));
            fs::create_dir_all(&directory).unwrap();
            fs::write(directory.join("session.jsonl"), b"{}\n").unwrap();
        }
        for retry_empty_pages in [false, true] {
            let mut cursor = Value::Null;
            let mut previous_response_cursor = Value::Null;
            let mut paths = std::collections::HashSet::new();
            let mut pages = 0;
            let mut first_source = None;
            loop {
                let page = f.list(cursor.clone());
                pages += 1;
                let sources = page["sources"].as_array().unwrap();
                assert!(sources.len() <= 64);
                if !sources.is_empty() {
                    first_source.get_or_insert(pages);
                }
                for source in sources {
                    assert!(paths.insert(source["path"].as_str().unwrap().to_owned()));
                }
                if retry_empty_pages {
                    // A legacy cursor omits progress. Ignore the retry reply to
                    // simulate a lost response: its files must still be reachable.
                    let retry_cursor = if cursor.is_null() {
                        json!({"scan":page["cursor"]["scan"],"after":0})
                    } else {
                        cursor.clone()
                    };
                    let retry = f.list(retry_cursor);
                    if !sources.is_empty() {
                        assert_eq!(retry["sources"], page["sources"]);
                        assert_eq!(retry["cursor"]["after"], page["cursor"]["after"]);
                    }
                }
                assert_ne!(page["cursor"], previous_response_cursor);
                previous_response_cursor = page["cursor"].clone();
                if page["has_more"] == false {
                    break;
                }
                // The client may reconstruct only the original two fields.
                cursor = json!({"scan":page["cursor"]["scan"],"after":page["cursor"]["after"]});
            }
            assert_eq!(paths.len(), 1024);
            assert!(first_source.unwrap() <= 3, "{first_source:?}");
            let db = spool(&f.state).unwrap();
            let counts: (i64, i64) = db
                .query_row(
                    "SELECT count(*),sum(directory=1 AND expanded=1) FROM entries WHERE scan=?1",
                    [cursor["scan"].as_str().unwrap()],
                    |r| Ok((r.get(0)?, r.get(1)?)),
                )
                .unwrap();
            assert_eq!(counts, (3073, 2049));
        }
    }
    #[test]
    fn history_discovery_visits_preferred_root_before_archives() {
        let mut f = Fixture::new();
        let archive = f.temp.path().join("archives");
        fs::create_dir(&archive).unwrap();
        fs::write(f.roots[0].join("active.jsonl"), b"{}\n").unwrap();
        fs::write(archive.join("archived.jsonl"), b"{}\n").unwrap();
        f.roots.push(archive);
        let first = f.list(Value::Null);
        assert!(
            first["sources"][0]["path"]
                .as_str()
                .unwrap()
                .ends_with("active.jsonl")
        );
        assert_eq!(first["has_more"], true);
        let next = f.list(json!({"scan":first["cursor"]["scan"],"after":first["cursor"]["after"]}));
        assert!(
            next["sources"][0]["path"]
                .as_str()
                .unwrap()
                .ends_with("archived.jsonl")
        );
        assert_eq!(next["has_more"], false);
    }
    #[test]
    fn history_spool_keeps_retry_cursors_and_removes_idle_passes() {
        let f = Fixture::new();
        fs::write(f.roots[0].join("session.jsonl"), b"{}\n").unwrap();
        let mut expired = Value::Null;
        for _ in 0..8 {
            let page = f.list(Value::Null);
            assert_eq!(page["has_more"], false);
            let cursor = page["cursor"].clone();
            let retry = f.list(cursor.clone());
            assert_eq!(retry["has_more"], false);
            assert_eq!(retry["sources"], json!([]));
            let db = spool(&f.state).unwrap();
            assert_eq!(
                db.query_row("SELECT count(*) FROM scans", [], |r| r.get::<_, i64>(0))
                    .unwrap(),
                1
            );
            assert_eq!(
                db.query_row("SELECT count(*) FROM entries", [], |r| r.get::<_, i64>(0))
                    .unwrap(),
                2
            );
            if !expired.is_null() {
                assert!(
                    list(
                        &f.state,
                        "owner-node",
                        "claude",
                        &f.roots,
                        &json!({"cursor":expired})
                    )
                    .is_err()
                );
            }
            let now = SystemTime::now()
                .duration_since(UNIX_EPOCH)
                .unwrap()
                .as_secs() as i64;
            db.execute("UPDATE scans SET touched=?1", [now - SCAN_IDLE_SECONDS - 1])
                .unwrap();
            expired = cursor;
        }
    }
}
