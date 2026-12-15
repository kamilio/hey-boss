use super::*;
use crate::tests::{setup, sync};
use p256::{ecdsa::signature::Verifier, pkcs8::EncodePrivateKey};

fn fixture() -> (Value, SigningKey) {
    let key = SigningKey::random(&mut OsRng);
    let public = key.verifying_key().to_encoded_point(false);
    let jwk = json!({"kty":"EC", "crv":"P-256", "alg":"ES256",
        "x":B64.encode(public.x().unwrap()), "y":B64.encode(public.y().unwrap()),
        "d":B64.encode(key.to_bytes())});
    (
        json!({
            "overview":{"title":"Synthetic login", "ainfo":"alice", "url":"https://example.com",
            "passkey":{"credentialId":B64.encode(b"synthetic-credential"), "rpId":"example.com", "userHandle":B64.encode(b"user-id")}},
            "details":{"fields":[{"designation":"username", "value":"alice"},
                                    {"designation":"password", "value":"synthetic-password"}],
                "notesPlain":"synthetic notes", "futureField":{"nested":[1,2,3]},
                "sections":[{"fields":[{"k":"totp", "v":"synthetic-totp"}]}],
            "passkey":{"type":"webauthn", "alg":"ES256", "userHandle":B64.encode(b"user-id"),
                    "privateKey":B64.encode(serde_json::to_vec(&jwk).unwrap()), "prf":{"secret":"synthetic-prf"}}},
            "uuid":"synthetic-item", "createdAt":"2026-01-01T00:00:00Z"
        }),
        key,
    )
}

fn verify(store: &mut Store, id: &str, key: &SigningKey) {
    let result = execute(
        store,
        Request::Assert {
            id: id.into(),
            site: "example.com".into(),
            client_data_hash: B64.encode([42; 32]),
            verified: true,
            verification_required: true,
            allowed: vec![B64.encode(b"synthetic-credential")],
        },
    )
    .unwrap();
    let mut signed = decode(result["authenticator_data"].as_str().unwrap()).unwrap();
    signed.extend_from_slice(&[42; 32]);
    let signature =
        Signature::from_der(&decode(result["signature"].as_str().unwrap()).unwrap()).unwrap();
    key.verifying_key().verify(&signed, &signature).unwrap();
    assert_eq!(
        decode(result["account"]["user_handle"].as_str().unwrap()).unwrap(),
        b"user-id"
    );
}

#[test]
fn preserves_the_entire_item_and_imported_key_signs_after_sync() {
    let (dir, mut a) = setup("mac");
    let (_other, mut b) = setup("laptop");
    a.trust(&b.enrollment().unwrap()).unwrap();
    b.trust(&a.enrollment().unwrap()).unwrap();
    let (item, key) = fixture();
    let bytes = serde_json::to_vec_pretty(&item).unwrap();
    let result = import_item(&mut a, "example/alice", &bytes).unwrap();
    let id = result["passkey"]["id"].as_str().unwrap();
    assert_eq!(a.get("example/alice").unwrap().expose(), bytes);
    assert_eq!(list(&mut a).unwrap().len(), 1);
    verify(&mut a, id, &key);
    let repeated = import_item(&mut a, "example/alice", &bytes).unwrap();
    assert_eq!(result["passkey"]["id"], repeated["passkey"]["id"]);
    assert_eq!(a.inventory().unwrap().records.len(), 2);
    sync(&a, &mut b);
    drop(a);
    assert_eq!(b.get("example/alice").unwrap().expose(), bytes);
    verify(&mut b, id, &key);
    let output = serde_json::to_string(&result).unwrap();
    for secret in [
        "synthetic-password",
        "synthetic-totp",
        "synthetic-prf",
        item["details"]["passkey"]["privateKey"].as_str().unwrap(),
    ] {
        assert!(!output.contains(secret));
        for entry in std::fs::read_dir(dir.path()).unwrap() {
            let path = entry.unwrap().path();
            if path.is_file() {
                assert!(
                    !std::fs::read(path)
                        .unwrap()
                        .windows(secret.len())
                        .any(|b| b == secret.as_bytes())
                );
            }
        }
    }
}

#[test]
fn supports_pkcs8_and_password_only_items() {
    let (_dir, mut store) = setup("mac");
    let (mut item, key) = fixture();
    item["details"]["passkey"]["privateKey"] =
        json!(B64.encode(key.to_pkcs8_der().unwrap().as_bytes()));
    let imported = import_item(&mut store, "der", &serde_json::to_vec(&item).unwrap()).unwrap();
    verify(
        &mut store,
        imported["passkey"]["id"].as_str().unwrap(),
        &key,
    );
    item["overview"].as_object_mut().unwrap().remove("passkey");
    item["details"].as_object_mut().unwrap().remove("passkey");
    let bytes = serde_json::to_vec(&item).unwrap();
    let imported = import_item(&mut store, "password-only", &bytes).unwrap();
    assert!(imported["passkey"].is_null());
    assert_eq!(store.get("password-only").unwrap().expose(), bytes);
    assert_eq!(list(&mut store).unwrap().len(), 1);
}

#[test]
fn malformed_items_and_keys_never_write_or_reveal_input() {
    let (_dir, mut store) = setup("mac");
    let (item, _) = fixture();
    let mut cases = vec![json!({}), json!([]), json!({"vaults":[item.clone()]})];
    for (pointer, value) in [
        ("/details", Value::Null),
        ("/details/passkey", Value::Null),
        ("/overview/passkey", Value::Null),
        ("/details/passkey/alg", json!("RS256")),
        ("/overview/passkey/rpId", json!("https://example.com")),
        ("/overview/passkey/credentialId", json!("not base64")),
        ("/overview/passkey/userHandle", json!("different")),
        (
            "/details/passkey/privateKey",
            json!("synthetic-invalid-secret"),
        ),
    ] {
        let mut invalid = item.clone();
        *invalid.pointer_mut(pointer).unwrap() = value;
        cases.push(invalid);
    }
    let encoded = item["details"]["passkey"]["privateKey"].as_str().unwrap();
    let original: Value = serde_json::from_slice(&binary(encoded).unwrap()).unwrap();
    for (field, value) in [
        ("x", json!(B64.encode([0; 32]))),
        ("d", json!(B64.encode([0; 32]))),
        ("crv", json!("P-384")),
        ("alg", json!("RS256")),
    ] {
        let mut jwk = original.clone();
        jwk[field] = value;
        let mut invalid = item.clone();
        invalid["details"]["passkey"]["privateKey"] =
            json!(B64.encode(serde_json::to_vec(&jwk).unwrap()));
        cases.push(invalid);
    }
    for invalid in cases {
        let error = import_item(
            &mut store,
            "invalid",
            &serde_json::to_vec(&invalid).unwrap(),
        )
        .unwrap_err();
        assert!(matches!(
            error,
            Error::InvalidInput | Error::UnsupportedAlgorithm
        ));
        assert!(!error.to_string().contains("synthetic"));
        assert!(store.inventory().unwrap().records.is_empty());
    }
    for bytes in [&b""[..], &b"{\"password\":\"synthetic-secret"[..]] {
        assert_eq!(
            import_item(&mut store, "invalid", bytes).unwrap_err(),
            Error::InvalidInput
        );
    }
    for name in ["../unsafe", "passkeys/reserved"] {
        assert_eq!(
            import_item(&mut store, name, &serde_json::to_vec(&item).unwrap()).unwrap_err(),
            Error::InvalidInput
        );
    }
    assert_eq!(
        import_item(&mut store, "invalid", &vec![0; MAX_SECRET + 1]).unwrap_err(),
        Error::TooLarge
    );
    assert!(store.inventory().unwrap().records.is_empty());
}

#[test]
fn repeated_credential_with_a_different_key_is_rejected_before_overwrite() {
    let (_dir, mut store) = setup("mac");
    let (item, key) = fixture();
    let bytes = serde_json::to_vec(&item).unwrap();
    let result = import_item(&mut store, "example/alice", &bytes).unwrap();
    let (other, _) = fixture();
    assert_eq!(
        import_item(
            &mut store,
            "example/alice",
            &serde_json::to_vec(&other).unwrap()
        )
        .unwrap_err(),
        Error::Conflict
    );
    assert_eq!(store.get("example/alice").unwrap().expose(), bytes);
    verify(&mut store, result["passkey"]["id"].as_str().unwrap(), &key);
}
