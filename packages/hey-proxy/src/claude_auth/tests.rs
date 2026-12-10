use super::*;
use axum::{Json, Router, extract::State, routing::post};
use std::sync::atomic::{AtomicUsize, Ordering};

pub(crate) fn fixture(path: &Path, expires_at: u64) {
    save(
        path,
        &Tokens {
            workspace_id: None,
            account_id: None,
            access_token: "sk-ant-oat01-synthetic-old".into(),
            refresh_token: "synthetic-refresh-old".into(),
            expires_at,
            refresh_expires_at: None,
            refresh_error: None,
        },
    )
    .unwrap();
}

pub(crate) fn console_fixture(path: &Path, workspace: &str, expires_at: u64) {
    save(
        path,
        &Tokens {
            workspace_id: Some(workspace.into()),
            account_id: Some("synthetic-org".into()),
            access_token: "sk-ant-oat01-synthetic-console".into(),
            refresh_token: "synthetic-console-refresh".into(),
            expires_at,
            refresh_expires_at: None,
            refresh_error: None,
        },
    )
    .unwrap();
}

#[test]
fn console_authorization_selects_workspace_without_requesting_api_keys() {
    let url = authorization_url("state", "verifier", Some("wrkspc_example")).unwrap();
    let params: std::collections::HashMap<_, _> = url.query_pairs().collect();
    assert_eq!(url.host_str(), Some("platform.claude.com"));
    assert_eq!(params["client_id"], CONSOLE_CLIENT_ID);
    assert_eq!(params["workspace_id"], "wrkspc_example");
    assert_eq!(
        params["scope"],
        "user:profile user:inference user:developer"
    );
    assert_eq!(params["code_challenge_method"], "S256");
    let old: Tokens = serde_json::from_value(
        json!({"access_token":"synthetic", "refresh_token":"synthetic", "expires_at":1}),
    )
    .unwrap();
    assert!(old.workspace_id.is_none());
}

#[tokio::test]
async fn console_login_and_refresh_use_correct_client_and_preserve_binding() {
    let app = Router::new().route("/token", post(|headers: axum::http::HeaderMap, body: axum::body::Bytes| async move {
        let body: Value = if headers["content-type"] == "application/x-www-form-urlencoded" {
            assert!(headers.get("anthropic-beta").is_none());
            let form: std::collections::BTreeMap<_, _> = url::form_urlencoded::parse(&body).into_owned().collect();
            assert_eq!(form["grant_type"], "authorization_code");
            assert_eq!(form["state"], "state");
            serde_json::to_value(form).unwrap()
        } else {
            assert_eq!(headers["anthropic-beta"], "oauth-2025-04-20");
            let body: Value = serde_json::from_slice(&body).unwrap();
            assert_eq!(body["grant_type"], "refresh_token");
            assert_eq!(body["refresh_token"], "synthetic-console-refresh");
            body
        };
        assert_eq!(body["client_id"], CONSOLE_CLIENT_ID);
        Json(json!({"access_token":"sk-ant-oat01-console-new","refresh_token":"synthetic-console-refresh",
            "expires_in":3600,"organization":{"uuid":"synthetic-org"},"workspace":{"id":"wrkspc_example"}}))
    }));
    let (url, server) = serve(app).await;
    let tokens = exchange(
        &client(),
        &url,
        json!({"grant_type":"authorization_code", "client_id":CONSOLE_CLIENT_ID,
        "code":"code", "state":"state", "code_verifier":"verifier", "redirect_uri":REDIRECT}),
        None,
    )
    .await
    .unwrap();
    assert_eq!(tokens.workspace_id.as_deref(), Some("wrkspc_example"));
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("workspace.json");
    console_fixture(&path, "wrkspc_example", 1);
    let token = TokenManager::default()
        .obtain(&path, &client(), None, Some(&url))
        .await
        .unwrap();
    assert_eq!(token, "sk-ant-oat01-console-new");
    assert_eq!(
        load(&path).unwrap().workspace_id.as_deref(),
        Some("wrkspc_example")
    );
    assert!(
        account_identity(&path, &client(), "http://unused", &token, None)
            .await
            .is_err()
    );
    assert!(
        account_identity(
            &path,
            &client(),
            "http://unused",
            &token,
            Some("wrkspc_other")
        )
        .await
        .is_err()
    );
    assert_eq!(
        account_identity(
            &path,
            &client(),
            "http://unused",
            &token,
            Some("wrkspc_example")
        )
        .await
        .unwrap(),
        "console:synthetic-org:wrkspc_example"
    );
    server.abort();
}

#[tokio::test]
async fn console_refresh_cannot_replace_workspace_or_organization() {
    for (org, workspace) in [
        ("other-org", "wrkspc_example"),
        ("synthetic-org", "wrkspc_other"),
    ] {
        let app = Router::new().route("/token", post(move || async move {
            Json(json!({"access_token":"sk-ant-oat01-wrong-binding","refresh_token":"rotated","expires_in":3600,
                "organization":{"uuid":org},"workspace":{"id":workspace}}))
        }));
        let (url, server) = serve(app).await;
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("workspace.json");
        console_fixture(&path, "wrkspc_example", 1);
        assert!(
            TokenManager::default()
                .obtain(&path, &client(), None, Some(&url))
                .await
                .is_err()
        );
        assert_eq!(
            load(&path).unwrap().access_token,
            "sk-ant-oat01-synthetic-console"
        );
        server.abort();
    }
}

#[test]
fn encrypted_store_is_private_authenticated_and_never_plaintext() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("claude.json");
    fixture(&path, now() + 3600);
    let content = fs::read_to_string(&path).unwrap();
    assert!(!content.contains("synthetic"));
    assert_eq!(load(&path).unwrap().refresh_token, "synthetic-refresh-old");
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        for path in [&path, &path.with_extension("key")] {
            assert_eq!(fs::metadata(path).unwrap().permissions().mode() & 0o077, 0);
        }
        let link = dir.path().join("link.json");
        std::os::unix::fs::symlink(&path, &link).unwrap();
        assert!(load(&link).is_err());
    }
    let mut value: Value = serde_json::from_str(&content).unwrap();
    let raw = value["encrypted"]
        .as_str()
        .unwrap()
        .strip_prefix("v1:")
        .unwrap();
    let mut bytes = STANDARD.decode(raw).unwrap();
    bytes[12] ^= 1;
    value["encrypted"] = json!(format!("v1:{}", STANDARD.encode(bytes)));
    atomic_write(&path, &serde_json::to_vec(&value).unwrap()).unwrap();
    assert!(load(&path).is_err());
}

#[test]
fn oauth_url_uses_pkce_profile_scope_and_random_state() {
    let url = authorization_url("expected-state", "test-verifier", None).unwrap();
    let params: std::collections::HashMap<_, _> = url.query_pairs().collect();
    assert_eq!(params["state"], "expected-state");
    assert_eq!(params["code_challenge_method"], "S256");
    assert_eq!(
        params["code_challenge"],
        URL_SAFE_NO_PAD.encode(Sha256::digest(b"test-verifier"))
    );
    assert!(
        params["scope"]
            .split_whitespace()
            .any(|s| s == "user:profile")
    );
    assert!(
        params["scope"]
            .split_whitespace()
            .any(|s| s == "user:inference")
    );
    assert!(!url.as_str().contains("test-verifier"));
}

#[tokio::test]
async fn oauth_callback_rejects_wrong_state_without_consuming_login() {
    let (sender, mut receiver) = tokio::sync::oneshot::channel();
    let state = Arc::new(CallbackState {
        state: "correct".into(),
        sender: Mutex::new(Some(sender)),
    });
    let (status, _) = callback(
        State(state.clone()),
        axum::extract::Query(Callback {
            state: Some("wrong".into()),
            code: Some("code".into()),
            error: None,
        }),
    )
    .await;
    assert_eq!(status, axum::http::StatusCode::BAD_REQUEST);
    assert!(receiver.try_recv().is_err());
    let (status, _) = callback(
        State(state),
        axum::extract::Query(Callback {
            state: Some("correct".into()),
            code: Some("code".into()),
            error: None,
        }),
    )
    .await;
    assert_eq!(status, axum::http::StatusCode::OK);
    assert_eq!(receiver.await.unwrap().unwrap(), "code");
}

async fn serve(app: Router) -> (String, tokio::task::JoinHandle<()>) {
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let url = format!("http://{}/token", listener.local_addr().unwrap());
    (
        url,
        tokio::spawn(async move { axum::serve(listener, app).await.unwrap() }),
    )
}
fn client() -> reqwest::Client {
    reqwest::Client::builder()
        .redirect(reqwest::redirect::Policy::none())
        .build()
        .unwrap()
}

#[tokio::test]
async fn concurrent_managers_rotate_once_and_persist_rotated_refresh_token() {
    let count = Arc::new(AtomicUsize::new(0));
    let app = Router::new().route("/token", post(|State(count): State<Arc<AtomicUsize>>, Json(body): Json<Value>| async move {
        count.fetch_add(1, Ordering::SeqCst);
        assert_eq!(body["refresh_token"], "synthetic-refresh-old");
        assert_eq!(body["grant_type"], "refresh_token");
        tokio::time::sleep(Duration::from_millis(50)).await;
        Json(json!({"access_token":"sk-ant-oat01-synthetic-new","refresh_token":"synthetic-refresh-new","expires_in":3600}))
    })).with_state(count.clone());
    let (url, server) = serve(app).await;
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("claude.json");
    fixture(&path, 1);
    let mut jobs = Vec::new();
    for _ in 0..8 {
        let (path, url) = (path.clone(), url.clone());
        // Independent managers must also synchronize via the file lock.
        jobs.push(tokio::spawn(async move {
            TokenManager::default()
                .obtain(&path, &client(), None, Some(&url))
                .await
                .unwrap()
        }));
    }
    for job in jobs {
        assert_eq!(job.await.unwrap(), "sk-ant-oat01-synthetic-new");
    }
    assert_eq!(count.load(Ordering::SeqCst), 1);
    assert_eq!(load(&path).unwrap().refresh_token, "synthetic-refresh-new");
    // Another process already refreshed the token rejected by an in-flight request.
    assert_eq!(
        TokenManager::default()
            .obtain(
                &path,
                &client(),
                Some("sk-ant-oat01-synthetic-old".into()),
                Some(&url)
            )
            .await
            .unwrap(),
        "sk-ant-oat01-synthetic-new"
    );
    assert_eq!(count.load(Ordering::SeqCst), 1);
    server.abort();
}

#[tokio::test]
async fn refresh_survives_caller_cancellation() {
    let called = Arc::new(tokio::sync::Notify::new());
    let release = Arc::new(tokio::sync::Notify::new());
    let pair = (called.clone(), release.clone());
    let app = Router::new().route("/token", post(move || {
        let (called, release) = pair.clone();
        async move { called.notify_one(); release.notified().await; Json(json!({"access_token":"sk-ant-oat01-synthetic-new","refresh_token":"rotated","expires_in":3600})) }
    }));
    let (url, server) = serve(app).await;
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("claude.json");
    fixture(&path, 1);
    let owned = path.clone();
    let job = tokio::spawn(async move {
        TokenManager::default()
            .obtain(&owned, &client(), None, Some(&url))
            .await
    });
    called.notified().await;
    job.abort();
    release.notify_one();
    tokio::time::timeout(Duration::from_secs(2), async {
        loop {
            if load(&path).unwrap().refresh_token == "rotated" {
                break;
            }
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
    })
    .await
    .unwrap();
    server.abort();
}

#[tokio::test]
async fn refresh_errors_are_redacted_and_backed_off_without_damaging_store() {
    let count = Arc::new(AtomicUsize::new(0));
    let app = Router::new()
        .route(
            "/token",
            post(|State(count): State<Arc<AtomicUsize>>| async move {
                count.fetch_add(1, Ordering::SeqCst);
                (
                    axum::http::StatusCode::BAD_REQUEST,
                    "synthetic-refresh-old private server error",
                )
            }),
        )
        .with_state(count.clone());
    let (url, server) = serve(app).await;
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("claude.json");
    fixture(&path, 1);
    let manager = TokenManager::default();
    for _ in 0..2 {
        let error = manager
            .obtain(&path, &client(), None, Some(&url))
            .await
            .unwrap_err()
            .to_string();
        assert!(!error.contains("synthetic-refresh-old"));
    }
    assert_eq!(count.load(Ordering::SeqCst), 1);
    assert_eq!(load(&path).unwrap().refresh_token, "synthetic-refresh-old");
    server.abort();
}

#[tokio::test]
async fn terminal_failures_survive_restart_and_login_clears_them() {
    for (body, expected) in [
        (
            json!({"error":"invalid_grant","error_description":"Refresh token expired"}),
            RefreshError::Expired,
        ),
        (
            json!({"error":"invalid_grant","error_description":"account_on_hold"}),
            RefreshError::AccountOnHold,
        ),
        (
            json!({"error":"invalid_grant","error_description":"synthetic-refresh-old"}),
            RefreshError::Invalid,
        ),
        (
            json!({"error":"synthetic-refresh-old"}),
            RefreshError::Rejected,
        ),
    ] {
        let count = Arc::new(AtomicUsize::new(0));
        let calls = count.clone();
        let app = Router::new().route(
            "/token",
            post(move || {
                calls.fetch_add(1, Ordering::SeqCst);
                let body = body.clone();
                async move { (axum::http::StatusCode::BAD_REQUEST, Json(body)) }
            }),
        );
        let (url, server) = serve(app).await;
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("claude.json");
        fixture(&path, 1);
        for _ in 0..3 {
            let error = TokenManager::default()
                .obtain(&path, &client(), None, Some(&url))
                .await
                .unwrap_err();
            assert_eq!(error.downcast_ref::<RefreshError>(), Some(&expected));
            assert!(!error.to_string().contains("synthetic-refresh-old"));
        }
        assert_eq!(count.load(Ordering::SeqCst), 1);
        assert_eq!(load(&path).unwrap().refresh_error, Some(expected));
        fixture(&path, now() + 3600);
        assert!(
            TokenManager::default()
                .token(&path, &client())
                .await
                .is_ok()
        );
        server.abort();
    }
}

#[tokio::test]
async fn retry_after_survives_other_accounts_and_restart_then_allows_recovery() {
    let count = Arc::new(AtomicUsize::new(0));
    let calls = count.clone();
    let app = Router::new().route("/token", post(move || {
        let call = calls.fetch_add(1, Ordering::SeqCst);
        async move {
            use axum::response::IntoResponse;
            if call == 0 {
                (axum::http::StatusCode::TOO_MANY_REQUESTS, [("retry-after", "120")], "private").into_response()
            } else {
                Json(json!({"access_token":"sk-ant-oat01-new","refresh_token":"new-refresh","expires_in":3600})).into_response()
            }
        }
    }));
    let (url, server) = serve(app).await;
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("claude.json");
    let other = dir.path().join("other.json");
    fixture(&path, 1);
    fixture(&other, now() + 3600);
    let manager = TokenManager::default();
    let error = manager
        .obtain(&path, &client(), None, Some(&url))
        .await
        .unwrap_err();
    assert!(matches!(
        error.downcast_ref::<RefreshError>(),
        Some(RefreshError::RateLimited { .. })
    ));
    assert!(
        (119..=120).contains(
            &error
                .downcast_ref::<RefreshError>()
                .unwrap()
                .retry_after()
                .unwrap()
        )
    );
    manager.token(&other, &client()).await.unwrap();
    assert!(
        manager
            .obtain(&path, &client(), None, Some(&url))
            .await
            .is_err()
    );
    assert!(
        TokenManager::default()
            .obtain(&path, &client(), None, Some(&url))
            .await
            .is_err()
    );
    assert_eq!(count.load(Ordering::SeqCst), 1);
    let mut tokens = load(&path).unwrap();
    tokens.refresh_error = Some(RefreshError::RateLimited {
        retry_at: now() - 1,
    });
    save(&path, &tokens).unwrap();
    assert_eq!(
        TokenManager::default()
            .obtain(&path, &client(), None, Some(&url))
            .await
            .unwrap(),
        "sk-ant-oat01-new"
    );
    assert!(load(&path).unwrap().refresh_error.is_none());
    assert_eq!(count.load(Ordering::SeqCst), 2);
    server.abort();
}

#[tokio::test]
async fn malformed_success_and_interrupted_refresh_are_not_replayed() {
    let count = Arc::new(AtomicUsize::new(0));
    let calls = count.clone();
    let app = Router::new().route(
        "/token",
        post(move || {
            calls.fetch_add(1, Ordering::SeqCst);
            async { "not JSON: synthetic-refresh-old" }
        }),
    );
    let (url, server) = serve(app).await;
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("claude.json");
    fixture(&path, 1);
    for _ in 0..2 {
        let error = TokenManager::default()
            .obtain(&path, &client(), None, Some(&url))
            .await
            .unwrap_err();
        assert_eq!(
            error.downcast_ref::<RefreshError>(),
            Some(&RefreshError::OutcomeUnknown)
        );
    }
    assert_eq!(count.load(Ordering::SeqCst), 1);
    // This is also the durable state left by a process exit during the exchange.
    assert_eq!(
        load(&path).unwrap().refresh_error,
        Some(RefreshError::OutcomeUnknown)
    );
    server.abort();
}

#[tokio::test]
async fn refresh_records_login_expiry_and_preserves_it_when_omitted() {
    let app = Router::new().route("/token", post(|| async {
        Json(json!({"access_token":"sk-ant-oat01-new","refresh_token":"new-refresh","expires_in":3600,
            "refresh_token_expires_in":"86400"}))
    }));
    let (url, server) = serve(app).await;
    let tokens = exchange(&client(), &url, json!({"client_id":CLIENT_ID}), None)
        .await
        .unwrap();
    assert!((now() + 86399..=now() + 86400).contains(&tokens.refresh_expires_at.unwrap()));
    server.abort();
    let app = Router::new().route(
        "/token",
        post(|| async { Json(json!({"access_token":"sk-ant-oat01-newer","expires_in":3600})) }),
    );
    let (url, server) = serve(app).await;
    let refreshed = exchange(
        &client(),
        &url,
        json!({"client_id":CLIENT_ID}),
        Some(&tokens),
    )
    .await
    .unwrap();
    assert_eq!(refreshed.refresh_expires_at, tokens.refresh_expires_at);
    let new_login = exchange(&client(), &url, json!({"client_id":CLIENT_ID}), None).await;
    assert!(new_login.is_err()); // An initial login must supply a refresh token.
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("claude.json");
    let expired = Tokens {
        expires_at: 1,
        refresh_expires_at: Some(now() - 1),
        ..tokens
    };
    save(&path, &expired).unwrap();
    let error = TokenManager::default()
        .obtain(&path, &client(), None, Some("http://127.0.0.1:1"))
        .await
        .unwrap_err();
    assert_eq!(
        error.downcast_ref::<RefreshError>(),
        Some(&RefreshError::Expired)
    );
    server.abort();
}

#[tokio::test]
async fn lost_refresh_response_is_not_retried_after_restart() {
    use tokio::io::AsyncReadExt;
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let url = format!("http://{}/token", listener.local_addr().unwrap());
    let server = tokio::spawn(async move {
        let (mut stream, _) = listener.accept().await.unwrap();
        let mut bytes = vec![0; 4096];
        // The upstream receives the request, then loses the response after rotation.
        assert!(stream.read(&mut bytes).await.unwrap() > 0);
    });
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("claude.json");
    fixture(&path, 1);
    for _ in 0..2 {
        let error = TokenManager::default()
            .obtain(&path, &client(), None, Some(&url))
            .await
            .unwrap_err();
        assert_eq!(
            error.downcast_ref::<RefreshError>(),
            Some(&RefreshError::OutcomeUnknown)
        );
    }
    server.await.unwrap();
}
