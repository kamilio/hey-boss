//! Synchronized ES256 passkeys for the native macOS credential provider.
//! Only encrypted bundles enter the journal. Provider responses never contain private keys.
use crate::{Error, MAX_SECRET, Record, Result, Secret, Store};
use base64::{Engine, engine::general_purpose::URL_SAFE_NO_PAD as B64};
use ciborium::value::Value as Cbor;
use p256::ecdsa::{Signature, SigningKey, signature::Signer};
use rand::{RngCore, rngs::OsRng};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use sha2::{Digest, Sha256};
use zeroize::{Zeroize, ZeroizeOnDrop};

const PREFIX: &str = "passkeys/";
mod import;
pub use import::import_item;
#[derive(Serialize, Deserialize, Zeroize, ZeroizeOnDrop)]
#[serde(deny_unknown_fields)]
struct Passkey {
    site: String,
    username: String,
    display_name: String,
    user_handle: String,
    credential_id: String,
    private_key: String,
}
#[derive(Serialize, Deserialize)]
pub struct Account {
    pub id: String,
    pub site: String,
    pub username: String,
    pub display_name: String,
    pub credential_id: String,
    pub user_handle: String,
}
impl Passkey {
    fn account(&self, record: &Record) -> Account {
        Account {
            id: record.id.clone(),
            site: self.site.clone(),
            username: self.username.clone(),
            display_name: self.display_name.clone(),
            credential_id: self.credential_id.clone(),
            user_handle: self.user_handle.clone(),
        }
    }
}
#[derive(Deserialize)]
#[serde(tag = "op", rename_all = "snake_case", deny_unknown_fields)]
pub enum Request {
    List {
        since: Option<String>,
    },
    Register {
        site: String,
        username: String,
        display_name: String,
        user_handle: String,
        client_data_hash: String,
        algorithms: Vec<i32>,
        verified: bool,
        verification_required: bool,
        #[serde(default)]
        exclude: Vec<String>,
    },
    Assert {
        id: String,
        site: String,
        client_data_hash: String,
        verified: bool,
        verification_required: bool,
        #[serde(default)]
        allowed: Vec<String>,
    },
    Delete {
        id: String,
    },
}
pub fn site(input: &str) -> Result<String> {
    match url::Host::parse(input).map_err(|_| Error::InvalidInput)? {
        url::Host::Domain(domain)
            if !domain.is_empty()
                && !domain.ends_with('.')
                && !domain.contains(['/', ':', '*']) =>
        {
            Ok(domain)
        }
        _ => Err(Error::InvalidInput),
    }
}
fn decode(input: &str) -> Result<Vec<u8>> {
    B64.decode(input).map_err(|_| Error::InvalidInput)
}
fn hash(input: &str) -> Result<Vec<u8>> {
    let data = decode(input)?;
    if data.len() != 32 {
        return Err(Error::InvalidInput);
    }
    Ok(data)
}
fn text(input: &str) -> Result<()> {
    if input.len() > 1024 || input.contains('\0') {
        Err(Error::InvalidInput)
    } else {
        Ok(())
    }
}
fn read(store: &mut Store, id: &str) -> Result<(Record, Passkey)> {
    let (record, bytes) = store.read(id)?;
    if !record.name.starts_with(PREFIX) || record.kind != "bundle" {
        return Err(Error::InvalidInput);
    }
    let credential = serde_json::from_slice(bytes.expose()).map_err(|_| Error::InvalidRecord)?;
    Ok((record, credential))
}
/// Explicit CLI export of the full credential bundle, including the private key.
pub fn get(store: &mut Store, id: &str) -> Result<Secret> {
    let (_, credential) = read(store, id)?;
    Ok(Secret::new(
        serde_json::to_vec(&credential).map_err(|_| Error::InvalidRecord)?,
    ))
}
pub fn list(store: &mut Store) -> Result<Vec<Account>> {
    store
        .read_prefix(PREFIX)?
        .into_iter()
        .map(|(record, bytes)| {
            let credential: Passkey =
                serde_json::from_slice(bytes.expose()).map_err(|_| Error::InvalidRecord)?;
            Ok(credential.account(&record))
        })
        .collect()
}
fn save(store: &mut Store, credential: &Passkey) -> Result<Account> {
    let name = format!("{PREFIX}{:032x}", rand::random::<u128>());
    let data = Secret::new(serde_json::to_vec(credential).map_err(|_| Error::InvalidInput)?);
    let record = store.put(&name, data.expose(), "bundle", None)?;
    Ok(credential.account(&record))
}
fn cbor(value: Cbor) -> Result<Vec<u8>> {
    let mut output = Vec::new();
    ciborium::ser::into_writer(&value, &mut output).map_err(|_| Error::CryptoFailure)?;
    Ok(output)
}
fn integer(value: i64) -> Cbor {
    Cbor::Integer(value.into())
}
fn authenticator_data(site: &str, verified: bool, registration: bool) -> Vec<u8> {
    let mut data = Sha256::digest(site.as_bytes()).to_vec();
    // UP and BE. Replication is asynchronous, so do not claim a completed backup (BS).
    // A zero counter supports concurrent assertions on independently enrolled machines.
    data.push(0x09 | if verified { 0x04 } else { 0 } | if registration { 0x40 } else { 0 });
    data.extend_from_slice(&0u32.to_be_bytes());
    data
}
pub fn execute(store: &mut Store, request: Request) -> Result<Value> {
    match request {
        Request::List { since } => {
            let records = store
                .inventory()?
                .records
                .into_iter()
                .filter(|r| r.name.starts_with(PREFIX))
                .map(|r| (r.id, r.revision, r.status, r.deleted))
                .collect::<Vec<_>>();
            let revision = B64.encode(Sha256::digest(
                serde_json::to_vec(&records).map_err(|_| Error::InvalidRecord)?,
            ));
            if since.as_ref() == Some(&revision) {
                return Ok(json!({"revision":revision}));
            }
            Ok(json!({"accounts":list(store)?, "revision":revision}))
        }
        Request::Delete { id } => {
            read(store, &id)?;
            store.delete(&id)?;
            Ok(json!({"deleted":true}))
        }
        Request::Register {
            site: domain,
            username,
            display_name,
            user_handle,
            client_data_hash,
            algorithms,
            verified,
            verification_required,
            exclude,
        } => {
            let domain = site(&domain)?;
            text(&username)?;
            text(&display_name)?;
            let handle = decode(&user_handle)?;
            if handle.is_empty() || handle.len() > 64 {
                return Err(Error::InvalidInput);
            }
            hash(&client_data_hash)?;
            if verification_required && !verified {
                return Err(Error::VerificationRequired);
            }
            if !algorithms.contains(&-7) {
                return Err(Error::UnsupportedAlgorithm);
            }
            if list(store)?
                .iter()
                .any(|a| a.site == domain && exclude.contains(&a.credential_id))
            {
                return Err(Error::Conflict);
            }
            let key = SigningKey::random(&mut OsRng);
            let mut id = [0u8; 32];
            OsRng.fill_bytes(&mut id);
            let credential = Passkey {
                site: domain.clone(),
                username,
                display_name,
                user_handle,
                credential_id: B64.encode(id),
                private_key: B64.encode(key.to_bytes()),
            };
            let point = key.verifying_key().to_encoded_point(false);
            let public = cbor(Cbor::Map(vec![
                (integer(1), integer(2)),
                (integer(3), integer(-7)),
                (integer(-1), integer(1)),
                (integer(-2), Cbor::Bytes(point.x().unwrap().to_vec())),
                (integer(-3), Cbor::Bytes(point.y().unwrap().to_vec())),
            ]))?;
            let mut auth = authenticator_data(&domain, verified, true);
            auth.extend_from_slice(&[0u8; 16]); // Anonymous AAGUID; no hardware attestation claim.
            auth.extend_from_slice(&(id.len() as u16).to_be_bytes());
            auth.extend_from_slice(&id);
            auth.extend_from_slice(&public);
            let attestation = cbor(Cbor::Map(vec![
                (Cbor::Text("fmt".into()), Cbor::Text("none".into())),
                (Cbor::Text("authData".into()), Cbor::Bytes(auth)),
                (Cbor::Text("attStmt".into()), Cbor::Map(vec![])),
            ]))?;
            let account = save(store, &credential)?;
            Ok(json!({"account":account,"attestation_object":B64.encode(attestation)}))
        }
        Request::Assert {
            id,
            site: domain,
            client_data_hash,
            verified,
            verification_required,
            allowed,
        } => {
            if verification_required && !verified {
                return Err(Error::VerificationRequired);
            }
            let domain = site(&domain)?;
            let hash = hash(&client_data_hash)?;
            let (record, credential) = read(store, &id)?;
            if credential.site != domain
                || (!allowed.is_empty() && !allowed.contains(&credential.credential_id))
            {
                return Err(Error::NotFound);
            }
            let bytes = zeroize::Zeroizing::new(decode(&credential.private_key)?);
            let key = SigningKey::from_slice(&bytes).map_err(|_| Error::InvalidRecord)?;
            let auth = authenticator_data(&domain, verified, false);
            let mut message = auth.clone();
            message.extend_from_slice(&hash);
            let signature: Signature = key.sign(&message);
            Ok(
                json!({"account":credential.account(&record),"authenticator_data":B64.encode(auth),"signature":B64.encode(signature.to_der())}),
            )
        }
    }
}
/// A single request on a private pipe. Errors never contain submitted credentials.
pub fn serve(store: &mut Store, bytes: &[u8]) -> Secret {
    let result = if bytes.len() > MAX_SECRET {
        Err(Error::TooLarge)
    } else {
        serde_json::from_slice(bytes)
            .map_err(|_| Error::InvalidInput)
            .and_then(|req| execute(store, req))
    };
    let response = match result {
        Ok(value) => json!({"ok":true,"result":value}),
        Err(error) => json!({"ok":false,"error":error}),
    };
    Secret::new(serde_json::to_vec(&response).expect("fixed passkey response"))
}
#[cfg(test)]
mod tests;
