//! Read-only compatibility with the original encrypted journal format.
use super::store::{Body as SharedBody, Revision as SharedRevision, valid_name};
#[cfg(test)]
use crate::crypto::Identity;
use crate::{Enrollment, Error, MAX_SECRET, Result, crypto};
use serde::{Deserialize, Serialize};
#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct Policy {
    record: String,
    name: String,
    owner: Enrollment,
    version: u64,
    updated_ms: u64,
    members: Vec<Enrollment>,
}
#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct SignedPolicy {
    policy: Policy,
    signature: String,
}
#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct Body {
    access: SignedPolicy,
    writer: Enrollment,
    modified_ms: u64,
    logical: u64,
    kind: String,
    deleted: bool,
    ciphertext: String,
}
#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct Revision {
    body: Body,
    signature: String,
}
#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct Wire {
    protocol: u32,
    kind: String,
    revision: Revision,
}

impl Revision {
    fn id(&self) -> Result<String> {
        Ok(hey_boss_sync::digest(&crypto::encode(self)?))
    }
    fn validate(&self) -> Result<()> {
        let b = &self.body;
        let p = &b.access.policy;
        p.owner.validate()?;
        b.writer.validate()?;
        if !valid_name(&p.name)
            || p.version == 0
            || p.members.is_empty()
            || p.members.len() > 64
            || p.record
                != hey_boss_sync::digest(format!("{}:{}", p.owner.machine.id, p.name).as_bytes())
            || !matches!(b.kind.as_str(), "value" | "bundle" | "blob" | "cookies")
            || b.ciphertext.len() > 2 * MAX_SECRET
            || b.deleted != b.ciphertext.is_empty()
            || b.modified_ms < p.updated_ms
        {
            return Err(Error::InvalidRecord);
        }
        let mut ids = std::collections::BTreeSet::new();
        for m in &p.members {
            m.validate()?;
            if !ids.insert(&m.machine.id) {
                return Err(Error::InvalidRecord);
            }
        }
        if !p.members.contains(&p.owner) || !p.members.contains(&b.writer) {
            return Err(Error::InvalidRecord);
        }
        crypto::verify(&p.owner.machine.signing_key, p, &b.access.signature)?;
        crypto::verify(&b.writer.machine.signing_key, b, &self.signature)
    }
    /// Access changes dominate data written under an obsolete access policy.
    /// Within that policy the hybrid clock and stable identity resolve ties.
    fn order(&self) -> Result<(u64, u64, String, u64, u64, String, String)> {
        let p = &self.body.access.policy;
        Ok((
            p.version,
            p.updated_ms,
            hey_boss_sync::digest(&crypto::encode(&self.body.access)?),
            self.body.modified_ms,
            self.body.logical,
            self.body.writer.machine.id.clone(),
            self.id()?,
        ))
    }
}

pub(super) fn decode(payload: &str) -> Result<SharedRevision> {
    let wire: Wire = serde_json::from_str(payload).map_err(|_| Error::InvalidRecord)?;
    if wire.protocol != 2 || wire.kind != crate::LEGACY_KIND {
        return Err(Error::InvalidRecord);
    }
    let revision = wire.revision;
    revision.validate()?;
    let order = revision.order()?;
    let id = revision.id()?;
    let body = revision.body;
    let policy = body.access.policy;
    Ok(SharedRevision {
        id,
        legacy_order: Some((order.0, order.1, order.2)),
        body: SharedBody {
            record: policy.record,
            name: policy.name,
            owner: policy.owner,
            sender: body.writer.clone(),
            writer: body.writer,
            recipients: policy.members,
            modified_ms: body.modified_ms,
            logical: body.logical,
            kind: body.kind,
            deleted: body.deleted,
            ciphertext: body.ciphertext,
        },
    })
}

#[cfg(test)]
pub(super) fn fixture(
    identity: &Identity,
    owner: Enrollment,
    members: Vec<Enrollment>,
    bytes: Option<&[u8]>,
) -> String {
    let policy = Policy {
        record: hey_boss_sync::digest(format!("{}:legacy", owner.machine.id).as_bytes()),
        name: "legacy".into(),
        owner: owner.clone(),
        version: 3,
        updated_ms: 1,
        members,
    };
    let access = SignedPolicy {
        signature: identity.sign(&policy).unwrap(),
        policy,
    };
    let body = Body {
        ciphertext: bytes
            .map(|b| crypto::encrypt(b, &access.policy.members).unwrap())
            .unwrap_or_default(),
        access,
        writer: owner,
        modified_ms: 2,
        logical: 0,
        kind: "bundle".into(),
        deleted: bytes.is_none(),
    };
    let revision = Revision {
        signature: identity.sign(&body).unwrap(),
        body,
    };
    serde_json::to_string(&Wire {
        protocol: 2,
        kind: crate::LEGACY_KIND.into(),
        revision,
    })
    .unwrap()
}
