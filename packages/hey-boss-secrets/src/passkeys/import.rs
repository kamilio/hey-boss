use super::*;
use p256::pkcs8::DecodePrivateKey;
use zeroize::Zeroizing;

#[derive(Deserialize, Zeroize, ZeroizeOnDrop)]
struct Jwk {
    kty: String,
    crv: String,
    alg: Option<String>,
    x: String,
    y: String,
    d: String,
}

fn string(value: &Value) -> Result<&str> {
    value.as_str().ok_or(Error::InvalidInput)
}

fn binary(value: &str) -> Result<Vec<u8>> {
    B64.decode(value)
        .or_else(|_| base64::engine::general_purpose::URL_SAFE.decode(value))
        .map_err(|_| Error::InvalidInput)
}

fn signing_key(value: &Value) -> Result<SigningKey> {
    let bytes = Zeroizing::new(binary(string(value)?)?);
    if bytes.first() != Some(&b'{') {
        return SigningKey::from_pkcs8_der(&bytes).map_err(|_| Error::InvalidInput);
    }
    let jwk: Jwk = serde_json::from_slice(&bytes).map_err(|_| Error::InvalidInput)?;
    if jwk.kty != "EC" || jwk.crv != "P-256" || jwk.alg.as_deref().is_some_and(|a| a != "ES256") {
        return Err(Error::UnsupportedAlgorithm);
    }
    let scalar = Zeroizing::new(binary(&jwk.d)?);
    if scalar.len() != 32 {
        return Err(Error::InvalidInput);
    }
    let key = SigningKey::from_slice(&scalar).map_err(|_| Error::InvalidInput)?;
    let public = key.verifying_key().to_encoded_point(false);
    if public.x().unwrap().as_slice() != binary(&jwk.x)?
        || public.y().unwrap().as_slice() != binary(&jwk.y)?
    {
        return Err(Error::InvalidInput);
    }
    Ok(key)
}

fn credential(item: &Value) -> Result<Option<Passkey>> {
    let overview = item
        .get("overview")
        .filter(|v| v.is_object())
        .ok_or(Error::InvalidInput)?;
    let details = item
        .get("details")
        .filter(|v| v.is_object())
        .ok_or(Error::InvalidInput)?;
    let public = &overview["passkey"];
    let private = &details["passkey"];
    if public.is_null() && private.is_null() {
        return Ok(None);
    }
    if string(&private["type"])? != "webauthn" || string(&private["alg"])? != "ES256" {
        return Err(Error::UnsupportedAlgorithm);
    }
    let site = site(string(&public["rpId"])?)?;
    let id = binary(string(&public["credentialId"])?)?;
    if id.is_empty() || id.len() > 1023 {
        return Err(Error::InvalidInput);
    }
    let handle = binary(string(&public["userHandle"])?)?;
    if handle.is_empty() || handle.len() > 64 || binary(string(&private["userHandle"])?)? != handle
    {
        return Err(Error::InvalidInput);
    }
    let username = details["fields"]
        .as_array()
        .and_then(|fields| {
            fields
                .iter()
                .find(|f| f["designation"] == "username")
                .and_then(|f| f["value"].as_str())
        })
        .or_else(|| overview["ainfo"].as_str())
        .unwrap_or("");
    let display_name = overview["title"].as_str().unwrap_or(username);
    text(username)?;
    text(display_name)?;
    let key = signing_key(&private["privateKey"])?;
    Ok(Some(Passkey {
        site,
        username: username.into(),
        display_name: display_name.into(),
        user_handle: B64.encode(handle),
        credential_id: B64.encode(id),
        private_key: B64.encode(key.to_bytes()),
    }))
}

/// Preserve one complete exported item and make its ES256 passkey available to the provider.
/// Input and conversion errors never include submitted values. Output is metadata only.
pub fn import_item(store: &mut Store, name: &str, bytes: &[u8]) -> Result<Value> {
    if bytes.len() > MAX_SECRET {
        return Err(Error::TooLarge);
    }
    if !crate::store::valid_name(name) || name.starts_with(PREFIX) {
        return Err(Error::InvalidInput);
    }
    let item: Value = serde_json::from_slice(bytes).map_err(|_| Error::InvalidInput)?;
    let credential = credential(&item)?;
    let native = if let Some(credential) = credential.as_ref() {
        // Stable identity makes a repeated import update one passkey instead of duplicating it.
        let digest =
            Sha256::digest(format!("{}\0{}", credential.site, credential.credential_id).as_bytes());
        let name = format!("{PREFIX}imported-{}", B64.encode(digest));
        match read(store, &name) {
            Ok((_, existing)) => {
                if existing.site != credential.site
                    || existing.credential_id != credential.credential_id
                    || existing.user_handle != credential.user_handle
                    || existing.private_key != credential.private_key
                {
                    return Err(Error::Conflict);
                }
            }
            Err(Error::NotFound) => {}
            Err(error) => return Err(error),
        }
        Some((
            name,
            Secret::new(serde_json::to_vec(credential).map_err(|_| Error::InvalidInput)?),
        ))
    } else {
        None
    };
    // Validate all key material before writing. Keep the original bytes, including unknown fields.
    // If the second write fails, the original remains recoverable and retry uses the same native name.
    let record = store.put(name, bytes, "bundle", None)?;
    let passkey = native
        .map(|(name, bytes)| store.put(&name, bytes.expose(), "bundle", None))
        .transpose()?;
    Ok(json!({"item":record, "passkey":passkey}))
}

#[cfg(test)]
mod tests;
