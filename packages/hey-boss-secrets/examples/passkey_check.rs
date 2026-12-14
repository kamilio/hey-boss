//! Public synthetic fixture for the native provider's independent CryptoKit check.
use base64::{Engine, engine::general_purpose::URL_SAFE_NO_PAD as B64};
use hey_boss_secrets::{Error, Result, Secret, Store, backend::Backend, passkeys};
use serde_json::json;
use std::{collections::BTreeMap, sync::Mutex};
struct Memory(Mutex<BTreeMap<String, Vec<u8>>>);
impl Backend for Memory {
    fn name(&self) -> &'static str {
        "synthetic"
    }
    fn get(&self, key: &str) -> Result<Option<Secret>> {
        Ok(self.0.lock().unwrap().get(key).cloned().map(Secret::new))
    }
    fn create(&self, key: &str, bytes: &[u8]) -> Result<()> {
        let mut entries = self.0.lock().unwrap();
        if entries.contains_key(key) {
            return Err(Error::Conflict);
        }
        entries.insert(key.into(), bytes.into());
        Ok(())
    }
}
fn main() -> std::result::Result<(), Box<dyn std::error::Error>> {
    let dir = tempfile::tempdir_in(std::env::current_dir()?)?;
    let mut store = Store::open(
        dir.path(),
        &dir.path().join("sync.db"),
        Box::new(Memory(Mutex::new(BTreeMap::new()))),
    )?;
    store.initialize("synthetic-provider-check")?;
    let registration = passkeys::execute(
        &mut store,
        serde_json::from_value(json!({"op":"register", "site":"example.com",
        "username":"alice@example.com", "display_name":"Alice", "user_handle":B64.encode(b"alice"),
        "client_data_hash":B64.encode([1;32]), "algorithms":[-7], "verified":true,"verification_required":true}))?,
    )?;
    let assertion = passkeys::execute(
        &mut store,
        serde_json::from_value(json!({"op":"assert", "id":registration["account"]["id"],
        "site":"example.com", "client_data_hash":B64.encode([2;32]), "verified":true,"verification_required":true}))?,
    )?;
    let attestation: ciborium::Value = ciborium::de::from_reader(
        &B64.decode(registration["attestation_object"].as_str().unwrap())?[..],
    )?;
    let auth = attestation
        .as_map()
        .unwrap()
        .iter()
        .find(|(k, _)| k.as_text() == Some("authData"))
        .unwrap()
        .1
        .as_bytes()
        .unwrap();
    let cose: ciborium::Value = ciborium::de::from_reader(&auth[87..])?;
    let mut point = vec![4];
    for coordinate in [-2, -3] {
        point.extend_from_slice(
            cose.as_map()
                .unwrap()
                .iter()
                .find(|(k, _)| k.as_integer() == Some(coordinate.into()))
                .unwrap()
                .1
                .as_bytes()
                .unwrap(),
        );
    }
    println!(
        "{}",
        json!({"registration":registration,"assertion":assertion,"public_key":B64.encode(point)})
    );
    Ok(())
}
