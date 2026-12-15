use super::*;
use crate::tests::{setup, sync};
use p256::ecdsa::{VerifyingKey, signature::Verifier};

fn register(store: &mut Store) -> Value {
    execute(
        store,
        Request::Register {
            site: "example.com".into(),
            username: "alice".into(),
            display_name: "Alice".into(),
            user_handle: B64.encode(b"user-id"),
            client_data_hash: B64.encode([1; 32]),
            algorithms: vec![-7],
            verified: true,
            verification_required: true,
            exclude: vec![],
        },
    )
    .unwrap()
}
fn assertion(id: &str, site: &str, verified: bool) -> Request {
    Request::Assert {
        id: id.into(),
        site: site.into(),
        client_data_hash: B64.encode([2; 32]),
        verified,
        verification_required: true,
        allowed: vec![],
    }
}
fn field<'a>(value: &'a Cbor, key: &Cbor) -> &'a Cbor {
    &value
        .as_map()
        .unwrap()
        .iter()
        .find(|(k, _)| k == key)
        .unwrap()
        .1
}
#[test]
fn registration_is_valid_cbor_and_assertion_verifies_with_registered_public_key() {
    let (_dir, mut store) = setup("mac");
    let registration = register(&mut store);
    let encoded = decode(registration["attestation_object"].as_str().unwrap()).unwrap();
    let attestation: Cbor = ciborium::de::from_reader(&encoded[..]).unwrap();
    assert_eq!(
        field(&attestation, &Cbor::Text("fmt".into())).as_text(),
        Some("none")
    );
    let data = field(&attestation, &Cbor::Text("authData".into()))
        .as_bytes()
        .unwrap();
    assert_eq!(&data[..32], &Sha256::digest(b"example.com")[..]);
    assert_eq!(data[32], 0x4d); // UP, UV, BE, AT; backup completion is not claimed.
    assert_eq!(&data[33..53], &[0; 20]); // Counter + anonymous AAGUID.
    assert_eq!(u16::from_be_bytes(data[53..55].try_into().unwrap()), 32);
    assert_eq!(
        B64.encode(&data[55..87]),
        registration["account"]["credential_id"]
    );
    let cose: Cbor = ciborium::de::from_reader(&data[87..]).unwrap();
    assert_eq!(field(&cose, &integer(3)), &integer(-7));
    let mut point = vec![4];
    point.extend_from_slice(field(&cose, &integer(-2)).as_bytes().unwrap());
    point.extend_from_slice(field(&cose, &integer(-3)).as_bytes().unwrap());
    let public = VerifyingKey::from_sec1_bytes(&point).unwrap();
    let id = registration["account"]["id"].as_str().unwrap();
    let exported = get(&mut store, id).unwrap();
    assert_eq!(exported.expose(), store.get(id).unwrap().expose());
    let credential: Passkey = serde_json::from_slice(exported.expose()).unwrap();
    assert_eq!(credential.site, "example.com");
    assert_eq!(credential.username, "alice");
    assert_eq!(credential.user_handle, B64.encode(b"user-id"));
    assert_eq!(
        credential.credential_id,
        registration["account"]["credential_id"]
    );
    let key = SigningKey::from_slice(&decode(&credential.private_key).unwrap()).unwrap();
    assert_eq!(key.verifying_key(), &public);
    let response = execute(&mut store, assertion(id, "example.com", true)).unwrap();
    let mut message = decode(response["authenticator_data"].as_str().unwrap()).unwrap();
    assert_eq!(message[32], 0x0d);
    assert_eq!(&message[33..], &[0; 4]);
    message.extend_from_slice(&[2; 32]);
    let signature =
        Signature::from_der(&decode(response["signature"].as_str().unwrap()).unwrap()).unwrap();
    public.verify(&message, &signature).unwrap();
    message[40] ^= 1;
    assert!(public.verify(&message, &signature).is_err());
    assert!(!response.to_string().contains("private_key"));
    assert!(!registration.to_string().contains("private_key"));
}
#[test]
fn sync_works_without_originating_machine_and_deletion_revokes_local_use() {
    let (_a, mut a) = setup("mac");
    let (_b, mut b) = setup("laptop");
    a.trust(&b.enrollment().unwrap()).unwrap();
    b.trust(&a.enrollment().unwrap()).unwrap();
    let registration = register(&mut a);
    let id = registration["account"]["id"].as_str().unwrap();
    sync(&a, &mut b);
    drop(a);
    assert_eq!(list(&mut b).unwrap()[0].id, id);
    assert!(get(&mut b, id).is_ok());
    execute(&mut b, assertion(id, "example.com", true)).unwrap();
    execute(&mut b, Request::Delete { id: id.into() }).unwrap();
    assert!(list(&mut b).unwrap().is_empty());
    assert_eq!(get(&mut b, id).unwrap_err(), Error::NotFound);
    assert_eq!(
        execute(&mut b, assertion(id, "example.com", true)).unwrap_err(),
        Error::NotFound
    );
}
#[test]
fn domain_allowed_credentials_verification_and_exclusions_are_enforced() {
    let (_dir, mut store) = setup("mac");
    let registration = register(&mut store);
    let id = registration["account"]["id"].as_str().unwrap();
    assert_eq!(
        execute(&mut store, assertion(id, "attacker.example", true)).unwrap_err(),
        Error::NotFound
    );
    assert_eq!(
        execute(&mut store, assertion(id, "example.com", false)).unwrap_err(),
        Error::VerificationRequired
    );
    let mut request = assertion(id, "example.com", true);
    if let Request::Assert { allowed, .. } = &mut request {
        *allowed = vec![B64.encode(b"other")];
    }
    assert_eq!(execute(&mut store, request).unwrap_err(), Error::NotFound);
    let request = json!({"op":"register","site":"example.com","username":"alice","display_name":"Alice",
        "user_handle":B64.encode(b"user-id"),"client_data_hash":B64.encode([0;32]),"algorithms":[-7],
        "verified":true,"verification_required":true,"exclude":[registration["account"]["credential_id"]]});
    assert_eq!(
        execute(&mut store, serde_json::from_value(request).unwrap()).unwrap_err(),
        Error::Conflict
    );
    assert_eq!(list(&mut store).unwrap().len(), 1);
}
#[test]
fn malformed_requests_and_unrelated_secrets_do_not_leak() {
    let (_dir, mut store) = setup("mac");
    let record = store.put("other", b"not-a-passkey", "value", None).unwrap();
    assert_eq!(
        get(&mut store, &record.id).unwrap_err(),
        Error::InvalidInput
    );
    assert_eq!(get(&mut store, "missing").unwrap_err(), Error::NotFound);
    assert_eq!(
        execute(&mut store, assertion(&record.id, "example.com", true)).unwrap_err(),
        Error::InvalidInput
    );
    for domain in [
        "https://example.com",
        "example.com/path",
        "*.example.com",
        "127.0.0.1",
        "",
    ] {
        assert!(site(domain).is_err(), "{domain}");
    }
    let response = serve(
        &mut store,
        br#"{"op":"register","private_key":"never-log-this"}"#,
    );
    assert_eq!(
        std::str::from_utf8(response.expose()).unwrap(),
        r#"{"error":"invalid_input","ok":false}"#
    );
    assert!(list(&mut store).unwrap().is_empty());
}

#[test]
fn account_index_only_returns_changes_and_tracks_deletions() {
    let (_dir, mut store) = setup("mac");
    let first = execute(&mut store, Request::List { since: None }).unwrap();
    let revision = first["revision"].as_str().unwrap().to_owned();
    assert_eq!(first["accounts"].as_array().unwrap().len(), 0);
    let unchanged = execute(
        &mut store,
        Request::List {
            since: Some(revision.clone()),
        },
    )
    .unwrap();
    assert!(unchanged.get("accounts").is_none());
    let registered = register(&mut store);
    let changed = execute(
        &mut store,
        Request::List {
            since: Some(revision),
        },
    )
    .unwrap();
    assert_eq!(changed["accounts"].as_array().unwrap().len(), 1);
    execute(
        &mut store,
        Request::Delete {
            id: registered["account"]["id"].as_str().unwrap().into(),
        },
    )
    .unwrap();
    let deleted = execute(
        &mut store,
        Request::List {
            since: Some(changed["revision"].as_str().unwrap().into()),
        },
    )
    .unwrap();
    assert_eq!(deleted["accounts"].as_array().unwrap().len(), 0);
}
