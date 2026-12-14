use crate::{
    Enrollment, Error, KIND, MAX_SECRET, Result, Secret,
    backend::{self, Backend},
    crypto::{self, Identity},
};
use rusqlite::{Connection, OptionalExtension, params};
use serde::{Deserialize, Serialize};
use std::{
    collections::BTreeMap,
    path::{Path, PathBuf},
    time::{SystemTime, UNIX_EPOCH},
};

#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub(super) struct Body {
    pub record: String,
    pub name: String,
    pub owner: Enrollment,
    pub writer: Enrollment,
    pub sender: Enrollment,
    pub recipients: Vec<Enrollment>,
    pub modified_ms: u64,
    pub logical: u64,
    pub kind: String,
    pub deleted: bool,
    pub ciphertext: String,
}
#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct SignedRevision {
    body: Body,
    signature: String,
}
#[derive(Clone, Debug, Serialize, Deserialize)]
pub(super) struct Revision {
    pub body: Body,
    pub id: String,
    pub legacy_order: Option<(u64, u64, String)>,
}
#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct Wire {
    protocol: u32,
    kind: String,
    revision: SignedRevision,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct Record {
    pub id: String,
    pub name: String,
    pub kind: String,
    pub owner: String,
    pub owner_label: String,
    pub writer: String,
    pub writer_label: String,
    pub revision: String,
    pub recipients: Vec<String>,
    pub updated_ms: u64,
    pub deleted: bool,
    pub status: String,
}
#[derive(Serialize)]
pub struct Inventory {
    pub machine: Option<Enrollment>,
    pub backend: String,
    pub records: Vec<Record>,
    pub machines: Vec<Enrollment>,
}

pub struct Store {
    root: PathBuf,
    journal: PathBuf,
    db: Connection,
    backend: Box<dyn Backend>,
}
fn storage<T>(r: std::result::Result<T, impl std::fmt::Display>) -> Result<T> {
    r.map_err(|_| Error::StorageFailure)
}
fn now() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_millis()
        .min(u64::MAX as u128) as u64
}
pub(super) fn valid_name(name: &str) -> bool {
    !name.is_empty()
        && name.len() <= 120
        && name
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b"-_./".contains(&b))
        && name
            .split('/')
            .all(|s| !s.is_empty() && s != "." && s != "..")
}
impl SignedRevision {
    fn validate(&self) -> Result<()> {
        let b = &self.body;
        b.owner.validate()?;
        b.writer.validate()?;
        b.sender.validate()?;
        if !valid_name(&b.name)
            || b.record
                != hey_boss_sync::digest(format!("{}:{}", b.owner.machine.id, b.name).as_bytes())
            || !matches!(b.kind.as_str(), "value" | "bundle" | "blob" | "cookies")
            || b.ciphertext.len() > 2 * MAX_SECRET
            || b.deleted != b.ciphertext.is_empty()
            || b.recipients.is_empty()
        {
            return Err(Error::InvalidRecord);
        }
        let mut ids = std::collections::BTreeSet::new();
        for recipient in &b.recipients {
            recipient.validate()?;
            if !ids.insert(&recipient.machine.id) {
                return Err(Error::InvalidRecord);
            }
        }
        crypto::verify(&b.sender.machine.signing_key, b, &self.signature)
    }
}
impl Revision {
    fn order(&self) -> (bool, u64, u64, &str, u64, u64, &str, usize, &str) {
        let (version, updated, policy) = self
            .legacy_order
            .as_ref()
            .map(|(version, updated, policy)| (*version, *updated, policy.as_str()))
            .unwrap_or_default();
        (
            self.legacy_order.is_none(),
            version,
            updated,
            policy,
            self.body.modified_ms,
            self.body.logical,
            &self.body.writer.machine.id,
            self.body.recipients.len(),
            &self.id,
        )
    }
}
impl Store {
    pub fn open(root: &Path, journal: &Path, backend: Box<dyn Backend>) -> Result<Self> {
        backend::private_dir(root)?;
        let path = root.join("shared-index.db");
        backend::private_file(&path)?;
        let db = storage(Connection::open(path))?;
        storage(db.busy_timeout(std::time::Duration::from_secs(10)))?;
        storage(db.execute_batch("PRAGMA journal_mode=WAL; PRAGMA synchronous=FULL;
            CREATE TABLE IF NOT EXISTS revisions(id TEXT PRIMARY KEY,record TEXT NOT NULL,name TEXT NOT NULL,payload TEXT NOT NULL);
            CREATE INDEX IF NOT EXISTS revision_record ON revisions(record);
            CREATE INDEX IF NOT EXISTS revision_name ON revisions(name);
            CREATE TABLE IF NOT EXISTS trusted(id TEXT PRIMARY KEY,enrollment TEXT NOT NULL);
            CREATE TABLE IF NOT EXISTS cursor(id INTEGER PRIMARY KEY CHECK(id=1),position INTEGER NOT NULL);
            INSERT OR IGNORE INTO cursor VALUES(1,0);"))?;
        let old = root.join("index.db");
        let migrated: i64 = storage(db.query_row("PRAGMA user_version", [], |r| r.get(0)))?;
        if migrated == 0 && old.exists() {
            let old = storage(Connection::open_with_flags(
                old,
                rusqlite::OpenFlags::SQLITE_OPEN_READ_ONLY,
            ))?;
            let mut pins = storage(old.prepare("SELECT id,enrollment FROM trusted"))?;
            for pin in storage(pins.query_map([], |row| {
                Ok((row.get::<_, String>(0)?, row.get::<_, String>(1)?))
            }))? {
                let (id, enrollment) = storage(pin)?;
                storage(db.execute(
                    "INSERT OR IGNORE INTO trusted VALUES(?1,?2)",
                    params![id, enrollment],
                ))?;
            }
        }
        storage(db.execute_batch("PRAGMA user_version=1"))?;
        Ok(Self {
            root: root.into(),
            journal: journal.into(),
            db,
            backend,
        })
    }
    pub fn journal_path(&self) -> &Path {
        &self.journal
    }
    fn lock(&self) -> Result<std::fs::File> {
        let f = backend::private_file(&self.root.join("write.lock"))?;
        storage(f.lock())?;
        Ok(f)
    }
    pub fn enrollment(&self) -> Result<Enrollment> {
        let bytes =
            std::fs::read(self.root.join("machine.json")).map_err(|_| Error::NotInitialized)?;
        let e: Enrollment = serde_json::from_slice(&bytes).map_err(|_| Error::InvalidRecord)?;
        e.validate()?;
        Ok(e)
    }
    pub fn initialize(&mut self, label: &str) -> Result<Enrollment> {
        let _lock = self.lock()?;
        if self
            .root
            .join("machine.json")
            .try_exists()
            .map_err(|_| Error::StorageFailure)?
        {
            let e = self.enrollment()?;
            self.identity()?;
            drop(_lock);
            self.trust(&e)?;
            return Ok(e);
        }
        // A failed public-file publication must not replace an existing identity.
        let identity = match self.backend.get("identity")? {
            Some(bytes) => {
                serde_json::from_slice(bytes.expose()).map_err(|_| Error::InvalidRecord)?
            }
            None => {
                let id = Identity::generate();
                let bytes = Secret::new(crypto::encode(&id)?);
                self.backend.create("identity", bytes.expose())?;
                id
            }
        };
        let enrollment = identity.enrollment(label)?;
        let path = self.root.join("machine.json");
        backend::write_private(&path, &crypto::encode(&enrollment)?)?;
        drop(_lock);
        self.trust(&enrollment)?;
        Ok(enrollment)
    }
    fn identity(&self) -> Result<Identity> {
        let e = self.enrollment()?;
        let raw = self.backend.get("identity")?.ok_or(Error::NotInitialized)?;
        let id: Identity =
            serde_json::from_slice(raw.expose()).map_err(|_| Error::InvalidRecord)?;
        if id.enrollment(&e.machine.label)? != e {
            return Err(Error::InvalidRecord);
        }
        Ok(id)
    }
    pub fn trust(&mut self, enrollment: &Enrollment) -> Result<()> {
        let _lock = self.lock()?;
        enrollment.validate()?;
        let old: Option<String> = storage(
            self.db
                .query_row(
                    "SELECT enrollment FROM trusted WHERE id=?1",
                    [&enrollment.machine.id],
                    |r| r.get(0),
                )
                .optional(),
        )?;
        let encoded =
            String::from_utf8(crypto::encode(enrollment)?).map_err(|_| Error::InvalidRecord)?;
        if old.as_ref().is_some_and(|o| o != &encoded) {
            return Err(Error::Conflict);
        }
        let tx = storage(self.db.transaction())?;
        let inserted = storage(tx.execute(
            "INSERT OR IGNORE INTO trusted VALUES(?1,?2)",
            params![enrollment.machine.id, encoded],
        ))?;
        if inserted != 0 {
            // Revisit signed revisions received before their writer was enrolled.
            storage(tx.execute("UPDATE cursor SET position=0", []))?;
        }
        storage(tx.commit())?;
        Ok(())
    }
    fn trusted(&self, e: &Enrollment) -> Result<bool> {
        let encoded = String::from_utf8(crypto::encode(e)?).map_err(|_| Error::InvalidRecord)?;
        storage(self.db.query_row(
            "SELECT EXISTS(SELECT 1 FROM trusted WHERE id=?1 AND enrollment=?2)",
            params![e.machine.id, encoded],
            |r| r.get(0),
        ))
    }
    pub fn synchronize(&mut self) -> Result<()> {
        let _lock = self.lock()?;
        self.project()
    }
    fn project(&mut self) -> Result<()> {
        let journal = storage(hey_boss_sync::Engine::open(&self.journal))?;
        loop {
            let after: i64 = storage(
                self.db
                    .query_row("SELECT position FROM cursor", [], |r| r.get(0)),
            )?;
            let (through, entries) = storage(
                journal.pending_prefix(after, r#"{"protocol":2,"kind":"secret_revision_v"#),
            )?;
            if through <= after {
                break;
            }
            let revisions = entries
                .iter()
                .map(|(_, _, payload)| self.decode(payload))
                .collect::<Vec<_>>();
            let tx = storage(self.db.transaction())?;
            for ((position, _, _), revision) in entries.iter().zip(revisions) {
                if let Ok(rev) = revision {
                    let p = &rev.body;
                    let previous: Option<String> = storage(
                        tx.query_row(
                            "SELECT payload FROM revisions WHERE record=?1",
                            [&p.record],
                            |r| r.get(0),
                        )
                        .optional(),
                    )?;
                    let previous: Option<Revision> = previous
                        .map(|s| serde_json::from_str(&s).map_err(|_| Error::InvalidRecord))
                        .transpose()?;
                    if previous
                        .as_ref()
                        .is_some_and(|old| rev.order() <= old.order())
                    {
                        storage(
                            tx.execute("UPDATE cursor SET position=max(position,?1)", [position]),
                        )?;
                        continue;
                    }
                    // History remains immutable in the shared journal. The
                    // local index retains only the winning ciphertext.
                    storage(tx.execute("DELETE FROM revisions WHERE record=?1", [&p.record]))?;
                    storage(tx.execute(
                        "INSERT OR IGNORE INTO revisions VALUES(?1,?2,?3,?4)",
                        params![
                            rev.id.clone(),
                            p.record,
                            p.name,
                            serde_json::to_string(&rev).map_err(|_| Error::InvalidRecord)?
                        ],
                    ))?;
                }
                storage(tx.execute("UPDATE cursor SET position=max(position,?1)", [position]))?;
            }
            storage(tx.execute("UPDATE cursor SET position=max(position,?1)", [through]))?;
            storage(tx.commit())?;
        }
        Ok(())
    }
    fn latest(&self, name: &str) -> Result<Option<Revision>> {
        let mut statement = storage(
            self.db
                .prepare("SELECT payload FROM revisions WHERE name=?1 OR record=?1"),
        )?;
        let rows = storage(statement.query_map([name], |r| r.get::<_, String>(0)))?;
        let mut records = BTreeMap::<String, Revision>::new();
        for row in rows {
            let rev: Revision =
                serde_json::from_str(&storage(row)?).map_err(|_| Error::InvalidRecord)?;
            let key = rev.body.record.clone();
            if records
                .get(&key)
                .is_none_or(|old| rev.order() > old.order())
            {
                records.insert(key, rev);
            }
        }
        if records.len() > 1 {
            let mut trusted = Vec::new();
            for r in records.values() {
                if self.trusted(&r.body.sender)? {
                    trusted.push(r.clone());
                }
            }
            return match trusted.len() {
                0 => Err(Error::UntrustedWriter),
                1 => Ok(trusted.pop()),
                _ => Err(Error::Conflict),
            };
        }
        Ok(records.into_values().next())
    }
    fn authorize(&self, rev: &Revision) -> Result<()> {
        if !self.trusted(&rev.body.sender)? {
            return Err(Error::UntrustedWriter);
        }
        if rev.body.deleted {
            return Err(Error::NotFound);
        }
        let me = self.enrollment()?;
        if !rev.body.recipients.contains(&me) {
            return Err(Error::PendingHistory);
        }
        Ok(())
    }
    fn clear(&self, rev: &Revision) -> Result<Secret> {
        self.authorize(rev)?;
        self.identity()?.decrypt(&rev.body.ciphertext)
    }
    pub fn get(&mut self, name: &str) -> Result<Secret> {
        self.read(name).map(|(_, secret)| secret)
    }
    pub fn read(&mut self, name: &str) -> Result<(Record, Secret)> {
        self.reconcile()?;
        let rev = self.latest(name)?.ok_or(Error::NotFound)?;
        let secret = self.clear(&rev)?;
        Ok((self.describe(&rev)?, secret))
    }
    /// Read a collection with one Keychain/pass lookup, retaining normal authorization.
    pub(crate) fn read_prefix(&mut self, prefix: &str) -> Result<Vec<(Record, Secret)>> {
        self.reconcile()?;
        let records = self.inventory()?.records;
        let mut identity = None;
        let mut output = Vec::new();
        for record in records
            .into_iter()
            .filter(|r| r.status == "available" && r.name.starts_with(prefix))
        {
            let revision = self.latest(&record.id)?.ok_or(Error::NotFound)?;
            self.authorize(&revision)?;
            if identity.is_none() {
                identity = Some(self.identity()?);
            }
            output.push((
                record,
                identity
                    .as_ref()
                    .unwrap()
                    .decrypt(&revision.body.ciphertext)?,
            ));
        }
        Ok(output)
    }
    pub fn put(
        &mut self,
        name: &str,
        bytes: &[u8],
        kind: &str,
        expected: Option<&str>,
    ) -> Result<Record> {
        if !valid_name(name) || !matches!(kind, "value" | "bundle" | "blob" | "cookies") {
            return Err(Error::InvalidInput);
        }
        if bytes.len() > MAX_SECRET {
            return Err(Error::TooLarge);
        }
        let _lock = self.lock()?;
        self.project()?;
        let me = self.enrollment()?;
        let old = self.latest(name)?;
        if let Some(expected) = expected
            && old.as_ref().map(|r| r.id.as_str()) != Some(expected)
        {
            return Err(Error::StaleRevision);
        }
        if let Some(r) = &old {
            self.authorize(r)?;
        }
        let mut body = old.map(|r| r.body).unwrap_or_else(|| Body {
            record: hey_boss_sync::digest(format!("{}:{name}", me.machine.id).as_bytes()),
            name: name.into(),
            owner: me.clone(),
            writer: me.clone(),
            sender: me,
            recipients: vec![],
            modified_ms: 0,
            logical: 0,
            kind: kind.into(),
            deleted: false,
            ciphertext: String::new(),
        });
        body.kind = kind.into();
        self.advance(&mut body)?;
        self.publish(body, Some(bytes))
    }
    fn advance(&self, body: &mut Body) -> Result<()> {
        let modified_ms = now().max(body.modified_ms);
        body.logical = if modified_ms == body.modified_ms {
            body.logical.checked_add(1).ok_or(Error::InvalidRecord)?
        } else {
            0
        };
        body.modified_ms = modified_ms;
        body.writer = self.enrollment()?;
        Ok(())
    }
    fn publish(&mut self, mut body: Body, bytes: Option<&[u8]>) -> Result<Record> {
        let id = self.identity()?;
        for recipient in self.machines()? {
            if !body.recipients.contains(&recipient) {
                body.recipients.push(recipient);
            }
        }
        body.recipients
            .sort_by(|a, b| a.machine.id.cmp(&b.machine.id));
        body.ciphertext = bytes
            .map(|b| crypto::encrypt(b, &body.recipients))
            .transpose()?
            .unwrap_or_default();
        body.deleted = bytes.is_none();
        body.sender = self.enrollment()?;
        let signature = id.sign(&body)?;
        let revision = SignedRevision { body, signature };
        revision.validate()?;
        let wire = Wire {
            protocol: 2,
            kind: KIND.into(),
            revision,
        };
        let payload = serde_json::to_string(&wire).map_err(|_| Error::InvalidRecord)?;
        let revision = self.decode(&payload)?;
        let mut engine = storage(hey_boss_sync::Engine::open(&self.journal))?;
        storage(engine.put(&payload))?;
        self.project()?;
        self.describe(&revision)
    }
    fn decode(&self, payload: &str) -> Result<Revision> {
        if payload.starts_with(r#"{"protocol":2,"kind":"secret_revision_v1","#) {
            return crate::legacy::decode(payload);
        }
        let wire: Wire = serde_json::from_str(payload).map_err(|_| Error::InvalidRecord)?;
        if wire.protocol != 2 || wire.kind != KIND {
            return Err(Error::InvalidRecord);
        }
        wire.revision.validate()?;
        if !self.trusted(&wire.revision.body.sender)? {
            return Err(Error::UntrustedWriter);
        }
        Ok(Revision {
            id: hey_boss_sync::digest(&crypto::encode(&wire.revision)?),
            body: wire.revision.body,
            legacy_order: None,
        })
    }
    /// Re-encrypt existing records when machine enrollment expands, including legacy records.
    pub fn reconcile(&mut self) -> Result<()> {
        let _lock = self.lock()?;
        self.project()?;
        let machines = self.machines()?;
        let records = self.records()?;
        for record in records {
            let old = self.latest(&record.id)?.ok_or(Error::NotFound)?;
            if record.status != "available" && record.status != "deleted" {
                continue;
            }
            if old.legacy_order.is_none()
                && (record.deleted || machines.iter().all(|m| old.body.recipients.contains(m)))
            {
                continue;
            }
            let bytes = if record.deleted {
                None
            } else {
                Some(self.clear(&old)?)
            };
            // Enrollment changes encryption only; concurrent value edits keep their order.
            self.publish(old.body, bytes.as_ref().map(Secret::expose))?;
        }
        Ok(())
    }
    pub fn machines(&self) -> Result<Vec<Enrollment>> {
        let mut statement = storage(
            self.db
                .prepare("SELECT enrollment FROM trusted ORDER BY id"),
        )?;
        storage(statement.query_map([], |r| r.get::<_, String>(0)))?
            .map(|r| serde_json::from_str(&storage(r)?).map_err(|_| Error::InvalidRecord))
            .collect()
    }
    pub fn delete(&mut self, name: &str) -> Result<Record> {
        let _lock = self.lock()?;
        self.project()?;
        let old = self.latest(name)?.ok_or(Error::NotFound)?;
        self.authorize(&old)?;
        let mut body = old.body;
        self.advance(&mut body)?;
        self.publish(body, None)
    }
    fn describe(&self, rev: &Revision) -> Result<Record> {
        let p = &rev.body;
        let b = &rev.body;
        let status = match self.authorize(rev) {
            Ok(()) => "available".into(),
            Err(Error::NotFound) => "deleted".into(),
            Err(e) => e.to_string(),
        };
        Ok(Record {
            id: p.record.clone(),
            name: p.name.clone(),
            kind: b.kind.clone(),
            owner: p.owner.machine.id.clone(),
            owner_label: p.owner.machine.label.clone(),
            writer: b.writer.machine.id.clone(),
            writer_label: b.writer.machine.label.clone(),
            revision: rev.id.clone(),
            recipients: p.recipients.iter().map(|m| m.machine.id.clone()).collect(),
            updated_ms: b.modified_ms,
            deleted: b.deleted,
            status,
        })
    }
    fn records(&self) -> Result<Vec<Record>> {
        let mut statement = storage(
            self.db
                .prepare("SELECT DISTINCT record FROM revisions ORDER BY name,record"),
        )?;
        let ids = storage(statement.query_map([], |r| r.get::<_, String>(0)))?
            .collect::<std::result::Result<Vec<_>, _>>()
            .map_err(|_| Error::StorageFailure)?;
        ids.iter()
            .map(|id| self.describe(&self.latest(id)?.ok_or(Error::NotFound)?))
            .collect()
    }
    pub fn inventory(&mut self) -> Result<Inventory> {
        self.synchronize()?;
        let records = self.records()?;
        let machines = self.machines()?;
        Ok(Inventory {
            machine: self.enrollment().ok(),
            backend: self.backend.name().into(),
            records,
            machines,
        })
    }
}

#[cfg(test)]
mod migration_tests {
    use super::*;
    use crate::tests::{setup, sync};

    #[test]
    fn existing_encrypted_records_are_shared_by_a_surviving_machine() {
        let (_da, a) = setup("creator");
        let (_db, mut b) = setup("survivor");
        let (_dc, mut c) = setup("new-machine");
        let owner = a.enrollment().unwrap();
        let payload = crate::legacy::fixture(
            &a.identity().unwrap(),
            owner.clone(),
            vec![owner.clone(), b.enrollment().unwrap()],
            Some(b"legacy-secret"),
        );
        hey_boss_sync::Engine::open(a.journal_path())
            .unwrap()
            .put(&payload)
            .unwrap();
        b.trust(&owner).unwrap();
        b.trust(&c.enrollment().unwrap()).unwrap();
        c.trust(&b.enrollment().unwrap()).unwrap();
        sync(&a, &mut b);
        drop(a);
        b.reconcile().unwrap();
        sync(&b, &mut c);
        assert_eq!(c.get("legacy").unwrap().expose(), b"legacy-secret");
        assert_eq!(b.inventory().unwrap().records[0].owner, owner.machine.id);
        assert!(b.latest("legacy").unwrap().unwrap().legacy_order.is_none());
        c.delete("legacy").unwrap();
        sync(&c, &mut b);
        assert_eq!(b.get("legacy").unwrap_err(), Error::NotFound);
    }

    #[test]
    fn legacy_deletions_stay_deleted() {
        let (_da, mut a) = setup("creator");
        let owner = a.enrollment().unwrap();
        let mut journal = hey_boss_sync::Engine::open(a.journal_path()).unwrap();
        journal
            .put(&crate::legacy::fixture(
                &a.identity().unwrap(),
                owner.clone(),
                vec![owner.clone()],
                None,
            ))
            .unwrap();
        a.reconcile().unwrap();
        assert_eq!(a.get("legacy").unwrap_err(), Error::NotFound);
    }
}
