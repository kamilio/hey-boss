use super::*;
use std::{
    collections::BTreeMap,
    sync::{Arc, Mutex},
};

#[derive(Clone, Default)]
struct Memory(Arc<Mutex<BTreeMap<String, Vec<u8>>>>);
impl backend::Backend for Memory {
    fn name(&self) -> &'static str {
        "memory-test"
    }
    fn get(&self, key: &str) -> Result<Option<Secret>> {
        Ok(self.0.lock().unwrap().get(key).cloned().map(Secret::new))
    }
    fn create(&self, key: &str, value: &[u8]) -> Result<()> {
        let mut data = self.0.lock().unwrap();
        if data.contains_key(key) {
            return Err(Error::Conflict);
        }
        data.insert(key.into(), value.into());
        Ok(())
    }
}
pub(super) fn setup(label: &str) -> (tempfile::TempDir, Store) {
    let dir = tempfile::tempdir().unwrap();
    let mut store = Store::open(
        dir.path(),
        &dir.path().join("journal.db"),
        Box::new(Memory::default()),
    )
    .unwrap();
    store.initialize(label).unwrap();
    (dir, store)
}
pub(super) fn sync(a: &Store, b: &mut Store) {
    let source = hey_boss_sync::Engine::open(a.journal_path()).unwrap();
    let mut target = hey_boss_sync::Engine::open(b.journal_path()).unwrap();
    loop {
        let batch = source.batch(target.received(source.id()).unwrap()).unwrap();
        if batch.records.is_empty() {
            break;
        }
        target.ingest(&batch).unwrap();
    }
    b.synchronize().unwrap();
}

#[test]
fn local_roundtrip_redaction_and_stale_updates() {
    let (dir, mut s) = setup("writer");
    let r = s
        .put(
            "google-personal",
            b"synthetic-sensitive-token",
            "bundle",
            None,
        )
        .unwrap();
    assert_eq!(
        s.get("google-personal").unwrap().expose(),
        b"synthetic-sensitive-token"
    );
    assert_eq!(
        format!("{:?}", s.get("google-personal").unwrap()),
        "Secret([redacted])"
    );
    assert_eq!(
        s.put("google-personal", b"replacement", "bundle", Some("stale"))
            .unwrap_err(),
        Error::StaleRevision
    );
    s.put(
        "google-personal",
        b"replacement",
        "bundle",
        Some(&r.revision),
    )
    .unwrap();
    let inventory = serde_json::to_string(&s.inventory().unwrap()).unwrap();
    assert!(!inventory.contains("synthetic-sensitive-token"));
    assert!(!inventory.contains("ciphertext"));
    for entry in std::fs::read_dir(dir.path()).unwrap() {
        let p = entry.unwrap().path();
        if p.is_file() {
            assert!(
                !std::fs::read(p)
                    .unwrap()
                    .windows(b"synthetic-sensitive-token".len())
                    .any(|x| x == b"synthetic-sensitive-token")
            );
        }
    }
}

#[test]
fn replication_shares_with_enrolled_machines_and_survives_writer_offline() {
    let (_a, mut a) = setup("writer");
    let (_b, mut b) = setup("reader");
    let (_c, mut c) = setup("outsider");
    a.trust(&b.enrollment().unwrap()).unwrap();
    a.put("cookies", b"synthetic-cookie-jar", "blob", None)
        .unwrap();
    sync(&a, &mut b);
    assert_eq!(b.get("cookies").unwrap_err(), Error::NotFound);
    b.trust(&a.enrollment().unwrap()).unwrap();
    assert_eq!(b.get("cookies").unwrap().expose(), b"synthetic-cookie-jar");
    sync(&b, &mut c);
    c.trust(&a.enrollment().unwrap()).unwrap();
    assert_eq!(c.get("cookies").unwrap_err(), Error::PendingHistory);
    drop(a);
    assert_eq!(b.get("cookies").unwrap().expose(), b"synthetic-cookie-jar");
    let r = b.inventory().unwrap().records.remove(0);
    b.put(
        "cookies",
        b"updated-while-owner-offline",
        "blob",
        Some(&r.revision),
    )
    .unwrap();
    assert_eq!(
        b.get("cookies").unwrap().expose(),
        b"updated-while-owner-offline"
    );
}

#[test]
fn deletion_reaches_every_enrolled_machine() {
    let (_a, mut a) = setup("writer");
    let (_b, mut b) = setup("reader");
    a.trust(&b.enrollment().unwrap()).unwrap();
    b.trust(&a.enrollment().unwrap()).unwrap();
    a.put("key", b"synthetic", "value", None).unwrap();
    sync(&a, &mut b);
    b.get("key").unwrap();
    a.delete("key").unwrap();
    sync(&a, &mut b);
    assert_eq!(a.get("key").unwrap_err(), Error::NotFound);
    assert_eq!(b.get("key").unwrap_err(), Error::NotFound);
}

#[test]
fn oversized_and_unsafe_names_are_rejected_before_storage() {
    let (_d, mut s) = setup("writer");
    assert_eq!(
        s.put("../escape", b"x", "value", None).unwrap_err(),
        Error::InvalidInput
    );
    assert_eq!(
        s.put("safe", &vec![0; MAX_SECRET + 1], "blob", None)
            .unwrap_err(),
        Error::TooLarge
    );
}

#[test]
fn survivors_converge_without_owner_and_regardless_of_delivery_order() {
    let (_da, mut a) = setup("owner");
    let (_db, mut b) = setup("east");
    let (_dc, mut c) = setup("west");
    for peer in [&mut b, &mut c] {
        a.trust(&peer.enrollment().unwrap()).unwrap();
        peer.trust(&a.enrollment().unwrap()).unwrap();
    }
    a.put("shared", b"initial", "value", None).unwrap();
    b.trust(&c.enrollment().unwrap()).unwrap();
    c.trust(&b.enrollment().unwrap()).unwrap();
    sync(&a, &mut b);
    sync(&a, &mut c);
    drop(a);
    b.put("shared", b"east-offline", "value", None).unwrap();
    std::thread::sleep(std::time::Duration::from_millis(2));
    c.put("shared", b"west-latest", "value", None).unwrap();
    sync(&b, &mut c);
    sync(&c, &mut b);
    assert_eq!(b.get("shared").unwrap().expose(), b"west-latest");
    assert_eq!(c.get("shared").unwrap().expose(), b"west-latest");
    assert_eq!(
        b.inventory().unwrap().records[0].revision,
        c.inventory().unwrap().records[0].revision
    );
    b.put("shared", b"after-reconnect", "value", None).unwrap();
    sync(&b, &mut c);
    assert_eq!(c.get("shared").unwrap().expose(), b"after-reconnect");
}

#[test]
fn enrollment_shares_existing_records_without_the_original_machine() {
    let (_da, mut a) = setup("creator");
    let (_db, mut b) = setup("survivor");
    let (_dc, mut c) = setup("new-machine");
    a.put("shared", b"initial", "value", None).unwrap();
    a.trust(&b.enrollment().unwrap()).unwrap();
    b.trust(&a.enrollment().unwrap()).unwrap();
    a.reconcile().unwrap();
    sync(&a, &mut b);
    drop(a);
    b.trust(&c.enrollment().unwrap()).unwrap();
    c.trust(&b.enrollment().unwrap()).unwrap();
    b.reconcile().unwrap();
    let revision = b.inventory().unwrap().records[0].revision.clone();
    b.reconcile().unwrap();
    assert_eq!(b.inventory().unwrap().records[0].revision, revision);
    sync(&b, &mut c);
    assert_eq!(c.get("shared").unwrap().expose(), b"initial");
    c.put("shared", b"new-machine-update", "value", None)
        .unwrap();
    sync(&c, &mut b);
    assert_eq!(b.get("shared").unwrap().expose(), b"new-machine-update");
}

#[test]
fn tampered_ciphertext_and_policy_never_materialize() {
    let (_da, mut a) = setup("owner");
    let (_db, mut b) = setup("peer");
    b.trust(&a.enrollment().unwrap()).unwrap();
    a.put("valid", b"synthetic", "value", None).unwrap();
    let source = hey_boss_sync::Engine::open(a.journal_path()).unwrap();
    let payload = source.pending(0).unwrap().pop().unwrap().2;
    let mut wire: serde_json::Value = serde_json::from_str(&payload).unwrap();
    wire["revision"]["body"]["ciphertext"] = "forged".into();
    let mut target = hey_boss_sync::Engine::open(b.journal_path()).unwrap();
    target.put(&wire.to_string()).unwrap();
    let mut wire: serde_json::Value = serde_json::from_str(&payload).unwrap();
    wire["revision"]["body"]["name"] = "spoofed".into();
    target.put(&wire.to_string()).unwrap();
    assert!(b.inventory().unwrap().records.is_empty());
    sync(&a, &mut b);
    assert_eq!(b.inventory().unwrap().records.len(), 1);
}

#[test]
fn binary_max_size_and_restart() {
    let dir = tempfile::tempdir().unwrap();
    let memory = Memory::default();
    let open = || {
        Store::open(
            dir.path(),
            &dir.path().join("journal.db"),
            Box::new(memory.clone()),
        )
        .unwrap()
    };
    let mut a = open();
    a.initialize("test").unwrap();
    let bytes: Vec<u8> = (0..MAX_SECRET).map(|i| (i % 256) as u8).collect();
    let record = a.put("binary", &bytes, "cookies", None).unwrap();
    assert_eq!(a.get("binary").unwrap().expose(), bytes);
    assert_eq!(
        memory.0.lock().unwrap().len(),
        1,
        "only the machine identity belongs in platform storage"
    );
    // An old local cache is not the signed, encrypted revision.
    memory.0.lock().unwrap().insert(
        format!("records/{}", record.revision),
        b"stale cache".to_vec(),
    );
    drop(a);
    let mut b = open();
    assert_eq!(b.get("binary").unwrap().expose(), bytes);
}

#[test]
fn sdk_protocol_preserves_bytes_and_returns_fixed_errors() {
    use base64::Engine;
    let (_dir, mut store) = setup("sdk");
    let request = serde_json::json!({"op":"put","name":"sdk-key","kind":"blob","expected":null,"data":base64::engine::general_purpose::STANDARD.encode(b"synthetic\0binary\n")});
    let reply = client::serve(&mut store, request.to_string().as_bytes());
    let reply: serde_json::Value = serde_json::from_slice(reply.expose()).unwrap();
    assert_eq!(reply["ok"], true);
    assert!(reply.get("data").is_none());
    let reply = client::serve(&mut store, br#"{"op":"get","name":"sdk-key"}"#);
    let reply: serde_json::Value = serde_json::from_slice(reply.expose()).unwrap();
    assert_eq!(
        base64::engine::general_purpose::STANDARD
            .decode(reply["data"].as_str().unwrap())
            .unwrap(),
        b"synthetic\0binary\n"
    );
    let reply = client::serve(&mut store, b"synthetic-secret-malformed-request");
    assert_eq!(reply.expose(), br#"{"ok":false,"error":"invalid_input"}"#);
}

#[test]
fn enrollment_does_not_overwrite_concurrent_value_changes_or_deletions() {
    let (_da, mut a) = setup("east");
    let (_db, mut b) = setup("west");
    let (_dc, c) = setup("new-machine");
    a.trust(&b.enrollment().unwrap()).unwrap();
    b.trust(&a.enrollment().unwrap()).unwrap();
    for name in ["changed", "deleted"] {
        a.put(name, b"initial", "value", None).unwrap();
    }
    sync(&a, &mut b);
    b.put("changed", b"new-value", "value", None).unwrap();
    b.delete("deleted").unwrap();
    a.trust(&c.enrollment().unwrap()).unwrap();
    a.reconcile().unwrap();
    sync(&a, &mut b);
    sync(&b, &mut a);
    assert_eq!(a.get("changed").unwrap().expose(), b"new-value");
    assert_eq!(b.get("changed").unwrap().expose(), b"new-value");
    assert_eq!(a.get("deleted").unwrap_err(), Error::NotFound);
    assert_eq!(b.get("deleted").unwrap_err(), Error::NotFound);
}
