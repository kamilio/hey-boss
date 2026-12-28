use super::*;
use std::sync::atomic::{AtomicUsize, Ordering};

struct Fixture {
    _dir: tempfile::TempDir,
    proxy: Arc<Proxy>,
    task: tokio::task::JoinHandle<()>,
    seen: Arc<Mutex<Vec<Value>>>,
    usage_calls: Arc<AtomicUsize>,
    failure: Arc<Mutex<Option<(u16, String, String)>>>,
    response_gate: Arc<Mutex<Option<Arc<tokio::sync::Notify>>>>,
}
impl Drop for Fixture {
    fn drop(&mut self) {
        self.task.abort();
    }
}
impl Fixture {
    async fn new() -> Self {
        let seen = Arc::new(Mutex::new(Vec::new()));
        let usage_calls = Arc::new(AtomicUsize::new(0));
        let failure = Arc::new(Mutex::new(None::<(u16, String, String)>));
        let response_gate = Arc::new(Mutex::new(None::<Arc<tokio::sync::Notify>>));
        let gate = response_gate.clone();
        let (s, c, f) = (seen.clone(), usage_calls.clone(), failure.clone());
        let app = Router::new().fallback(axum::routing::any(move |request: Request| {
            let gate = gate.clone();
            let (s, c, f) = (s.clone(), c.clone(), f.clone());
            async move {
                let path = request.uri().path().to_owned();
                let auth = request.headers().get("authorization").and_then(|v| v.to_str().ok()).unwrap_or("").to_owned();
                let account = request.headers().get("chatgpt-account-id").and_then(|v| v.to_str().ok()).unwrap_or("").to_owned();
                if path == "/api/oauth/profile" { return axum::Json(json!({"organization":{"uuid":"synthetic-claude-org"}})).into_response(); }
                if matches!(path.as_str(), "/api/oauth/usage" | "/backend-api/wham/usage") {
                    c.fetch_add(1, Ordering::SeqCst);
                    return StatusCode::SERVICE_UNAVAILABLE.into_response();
                }
                let bytes = axum::body::to_bytes(request.into_body(), 1024*1024).await.unwrap();
                let body: Value = serde_json::from_slice(&bytes).unwrap();
                s.lock().unwrap().push(json!({"path":path,"auth":auth,"account":account,"body":body}));
                if path == "/v1/chat/completions" && body["stream"] == true {
                    return ([(header::CONTENT_TYPE, "text/event-stream")], "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"call_1\",\"type\":\"function\",\"function\":{\"name\":\"read\",\"arguments\":\"{}\"}}]}}]}\n\ndata: [DONE]\n\n").into_response();
                }
                if path == "/v1/messages" { return axum::Json(json!({"id":"synthetic-message","type":"message","model":body["model"],"role":"assistant","content":[],"stop_reason":"end_turn","usage":{"input_tokens":1,"output_tokens":0}})).into_response(); }
                if account == "personal" && let Some((status, content_type, body)) = f.lock().unwrap().clone() {
                    let gate = gate.lock().unwrap().clone();
                    let body = if let Some(gate) = gate {
                        Body::from_stream(async_stream::stream! {
                            yield Ok::<_, std::io::Error>(Bytes::from(body));
                            gate.notified().await;
                        })
                    } else {
                        Body::from(body)
                    };
                    let mut response = Response::new(body);
                    *response.status_mut() = StatusCode::from_u16(status).unwrap();
                    if !content_type.is_empty() { response.headers_mut().insert(header::CONTENT_TYPE,content_type.parse().unwrap()); }
                    return response;
                }
                axum::Json(json!({"id":"synthetic-response","object":"response","status":"completed","output":[],"model":body["model"],"usage":{"input_tokens":1,"output_tokens":0}})).into_response()
            }
        }));
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let url = format!("http://{}", listener.local_addr().unwrap());
        let task = tokio::spawn(async move { axum::serve(listener, app).await.unwrap() });
        let dir = tempfile::tempdir().unwrap();
        for name in ["personal", "work"] {
            crate::codex_auth::save(
                &dir.path().join(format!("{name}.json")),
                &crate::codex_auth::Tokens {
                    access_token: format!("oauth-{name}"),
                    refresh_token: format!("refresh-{name}"),
                    refresh_error: None,
                    expires_at: crate::codex_auth::now() + 3600,
                    account_id: Some(name.into()),
                },
            )
            .unwrap();
        }
        let key = dir.path().join("api-key");
        std::fs::write(&key, "synthetic-paid-key").unwrap();
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            std::fs::set_permissions(&key, std::fs::Permissions::from_mode(0o600)).unwrap();
        }
        let config: Config = serde_json::from_value(json!({
            "listen":"127.0.0.1:8080", "account_schema_version":1,
            "accounts":{
                "personal":{"implementation":"codex","auth":"subscription","credentials_file":"personal.json","endpoint":url},
                "work":{"implementation":"codex","auth":"subscription","credentials_file":"work.json","endpoint":url},
                "ultima":{"implementation":"openai","auth":"api","endpoint":url,"credential":format!("file://{}",key.display())}
            },
            "routes":[
                {"model":"gpt-6-astra","legs":[{"provider":"ultima","override":"astra"}]},
                {"model":"gpt-6.1-sol","legs":[{"provider":"personal"},{"provider":"work"},{"provider":"ultima"}]}
            ],
            "overrides":{"ultima":{"astra":{"from":"gpt-6-astra","to":"ultima-alpha","reasoning":"high"}}}
        })).unwrap();
        let path = dir.path().join("config.json");
        std::fs::write(&path, serde_json::to_vec(&config).unwrap()).unwrap();
        let proxy = Arc::new(local_snapshot(config, Some(path)).unwrap());
        Self {
            _dir: dir,
            proxy,
            task,
            seen,
            usage_calls,
            failure,
            response_gate,
        }
    }
    async fn request(&self, input: Value) -> Response {
        super::super::forward_api(
            self.proxy.clone(),
            Request::builder()
                .method("POST")
                .uri("/v1/responses")
                .header(header::CONTENT_TYPE, "application/json")
                .header("authorization", "Bearer incoming-key")
                .header("chatgpt-account-id", "untrusted-account")
                .body(Body::from(input.to_string()))
                .unwrap(),
        )
        .await
    }
    async fn cooldown(&self, provider: &str, model: &str) {
        quota::exhausted(&self.proxy.select(provider).await.unwrap(), model).await;
    }
    fn claude(&mut self) {
        let mut config = (*self.proxy.config).clone();
        let endpoint = match &config.accounts["ultima"] {
            config::accounts::AccountConfig::Openai { endpoint, .. } => endpoint.clone(),
            _ => unreachable!(),
        };
        let path = self._dir.path().join("claude.json");
        crate::claude_auth::tests::fixture(&path, crate::claude_auth::now() + 3600);
        config.accounts.insert("sonnet".into(),serde_json::from_value(json!({"implementation":"claude","auth":"subscription","credentials_file":path,"endpoint":endpoint})).unwrap());
        config.routes.push(serde_json::from_value(json!({"model":"claude-sonnet-5-5","legs":[{"provider":"sonnet"},{"provider":"ultima"}]})).unwrap());
        self.proxy = Arc::new(local_snapshot(config, self.proxy.service.source.clone()).unwrap());
    }
}

#[tokio::test]
async fn daybreak_enforces_program_and_key_for_routes_and_pinned_requests() {
    let mut f = Fixture::new().await;
    let mut config = (*f.proxy.config).clone();
    let mut account = serde_json::to_value(&config.accounts["ultima"]).unwrap();
    account["models"] = json!(["gpt-6.3-astra"]);
    account["api_shape"] = json!("responses");
    account["access_programs"] = json!({"cyber":"daybreak_blue"});
    config.accounts.insert(
        "daybreak".into(),
        serde_json::from_value(account.clone()).unwrap(),
    );
    account["models"] = json!(["gpt-6-cyber"]);
    account["access_programs"] = json!({"cyber":"daybreak_red"});
    config.accounts.insert(
        "daybreak-red".into(),
        serde_json::from_value(account).unwrap(),
    );
    f.proxy = Arc::new(local_snapshot(config, f.proxy.service.source.clone()).unwrap());
    for program in [
        None,
        Some(json!({"cyber":"standard"})),
        Some(json!({"cyber":"daybreak_red"})),
        Some(Value::Null),
    ] {
        let mut input = json!({"model":"daybreak/gpt-6.3-astra","input":"hello"});
        if let Some(program) = program {
            input["access_programs"] = program;
        }
        let response = f.request(input).await;
        assert_eq!(response.status(), StatusCode::OK);
        assert_eq!(response.headers()["x-hey-proxy-provider"], "daybreak");
        let seen = f.seen.lock().unwrap();
        let last = seen.last().unwrap();
        assert_eq!(last["auth"], "Bearer synthetic-paid-key");
        assert_eq!(last["body"]["model"], "gpt-6.3-astra");
        assert_eq!(
            last["body"]["access_programs"],
            json!({"cyber":"daybreak_blue"})
        );
    }
    let response = f.request(json!({"model":"daybreak-red/gpt-6-cyber","input":"hello","access_programs":{"cyber":"standard"}})).await;
    assert_eq!(response.status(), StatusCode::OK);
    assert_eq!(
        f.seen.lock().unwrap().last().unwrap()["body"]["access_programs"]["cyber"],
        "daybreak_red"
    );

    let pinned = Arc::new(f.proxy.select("daybreak").await.unwrap());
    let response = super::super::forward_api(
        pinned,
        Request::builder()
            .method("POST")
            .uri("/v1/responses")
            .body(Body::from(
                json!({"model":"gpt-6.3-astra","input":"hello"}).to_string(),
            ))
            .unwrap(),
    )
    .await;
    assert_eq!(response.status(), StatusCode::OK);
    assert_eq!(
        f.seen.lock().unwrap().last().unwrap()["body"]["access_programs"]["cyber"],
        "daybreak_blue"
    );

    let response = f
        .request(json!({"model":"gpt-6-astra","input":"hello"}))
        .await;
    assert_eq!(response.status(), StatusCode::OK);
    assert!(
        f.seen.lock().unwrap().last().unwrap()["body"]
            .get("access_programs")
            .is_none()
    );
}

#[tokio::test]
async fn daybreak_rejects_transports_that_cannot_carry_the_program() {
    let mut f = Fixture::new().await;
    let mut config = (*f.proxy.config).clone();
    let mut account = serde_json::to_value(&config.accounts["ultima"]).unwrap();
    account["access_programs"] = json!({"cyber":"daybreak_blue"});
    config
        .accounts
        .insert("daybreak".into(), serde_json::from_value(account).unwrap());
    f.proxy = Arc::new(local_snapshot(config, f.proxy.service.source.clone()).unwrap());
    let pinned = Arc::new(f.proxy.select("daybreak").await.unwrap());
    for (path, header_name, header_value, body, status) in [
        (
            "/v1/responses",
            "upgrade",
            "websocket",
            "{}",
            StatusCode::UPGRADE_REQUIRED,
        ),
        (
            "/v1/responses",
            "content-encoding",
            "gzip",
            "{}",
            StatusCode::BAD_REQUEST,
        ),
        (
            "/v1/chat/completions",
            "content-type",
            "application/json",
            "{}",
            StatusCode::BAD_REQUEST,
        ),
        (
            "/v1/responses/compact",
            "content-type",
            "application/json",
            "{}",
            StatusCode::BAD_REQUEST,
        ),
        (
            "/v1/responses",
            "content-type",
            "application/json",
            "null",
            StatusCode::BAD_REQUEST,
        ),
        (
            "/v1/responses",
            "content-type",
            "application/json",
            "invalid",
            StatusCode::BAD_REQUEST,
        ),
    ] {
        let response = super::super::forward_api(
            pinned.clone(),
            Request::builder()
                .method("POST")
                .uri(path)
                .header(header_name, header_value)
                .body(Body::from(body))
                .unwrap(),
        )
        .await;
        assert_eq!(response.status(), status, "{path} {header_name}");
    }
    assert!(f.seen.lock().unwrap().is_empty());
}

#[tokio::test]
async fn account_model_allowlist_covers_streams_shapes_routes_and_pins() {
    let mut f = Fixture::new().await;
    let mut config = (*f.proxy.config).clone();
    let mut account = serde_json::to_value(&config.accounts["ultima"]).unwrap();
    account["models"] = json!(["Gemini-4-Neon", "Kimi-K3.1-Pro"]);
    config
        .accounts
        .insert("poe".into(), serde_json::from_value(account).unwrap());
    config.routes = vec![
        serde_json::from_value(
            json!({"model":"bypass","legs":[{"provider":"poe","model":"unlisted"}]}),
        )
        .unwrap(),
    ];
    f.proxy = Arc::new(local_snapshot(config, f.proxy.service.source.clone()).unwrap());
    for model in ["Gemini-4-Neon", "Kimi-K3.1-Pro"] {
        let response = super::super::forward_api(f.proxy.clone(), Request::builder().method("POST").uri("/v1/chat/completions")
            .header(header::AUTHORIZATION, "Bearer client-key")
            .body(Body::from(json!({"model":format!("poe/{model}"),"stream":true,"messages":[{"role":"tool","tool_call_id":"old","content":"result"}],"tools":[{"type":"function","function":{"name":"read","parameters":{"type":"object"}}}]}).to_string())).unwrap()).await;
        assert_eq!(response.status(), StatusCode::OK);
        assert_eq!(response.headers()["x-hey-proxy-provider"], "poe");
        let body = axum::body::to_bytes(response.into_body(), 4096)
            .await
            .unwrap();
        assert!(String::from_utf8_lossy(&body).contains("tool_calls"));
        assert!(body.ends_with(b"data: [DONE]\n\n"));
    }
    let pinned = Arc::new(f.proxy.select("poe").await.unwrap());
    for (proxy, path, model) in [
        (f.proxy.clone(), "/v1/chat/completions", "poe/unlisted"),
        (f.proxy.clone(), "/v1/responses", "poe/Gemini-4-Neon"),
        (
            f.proxy.clone(),
            "/v1/custom/chat/completions",
            "poe/Gemini-4-Neon",
        ),
        (f.proxy.clone(), "/v1/chat/completions", "bypass"),
        (pinned.clone(), "/v1/chat/completions", "unlisted"),
        (pinned, "/v1/responses", "Gemini-4-Neon"),
    ] {
        let response = super::super::forward_api(
            proxy,
            Request::builder()
                .method("POST")
                .uri(path)
                .body(Body::from(json!({"model":model,"messages":[]}).to_string()))
                .unwrap(),
        )
        .await;
        assert_eq!(response.status(), StatusCode::BAD_REQUEST, "{path} {model}");
    }
    let seen = f.seen.lock().unwrap();
    assert_eq!(
        seen.len(),
        2,
        "Rejected models must never reach an upstream"
    );
    for (request, model) in seen.iter().zip(["Gemini-4-Neon", "Kimi-K3.1-Pro"]) {
        assert_eq!(request["body"]["model"], model);
        assert_eq!(request["auth"], "Bearer synthetic-paid-key");
        assert_eq!(request["body"]["messages"][0]["tool_call_id"], "old");
        assert_eq!(request["body"]["tools"][0]["function"]["name"], "read");
    }
}

#[tokio::test]
async fn default_subscription_preserves_requested_model_and_alpha_exception() {
    let mut f = Fixture::new().await;
    let mut config = (*f.proxy.config).clone();
    config.routes.insert(
        0,
        serde_json::from_value(json!({
            "model":"*", "api_shape":"responses", "legs":[{"provider":"personal"}]
        }))
        .unwrap(),
    );
    f.proxy = Arc::new(local_snapshot(config, f.proxy.service.source.clone()).unwrap());
    for model in ["gpt-future", "gpt-6-astra"] {
        let response = f.request(json!({"model":model,"input":[]})).await;
        assert_eq!(response.status(), StatusCode::OK);
    }
    let seen = f.seen.lock().unwrap();
    assert_eq!(seen.len(), 2);
    assert_eq!(seen[0]["auth"], "Bearer oauth-personal");
    assert_eq!(seen[0]["path"], "/backend-api/codex/responses");
    assert_eq!(seen[0]["body"]["model"], "gpt-future");
    assert_eq!(seen[1]["auth"], "Bearer synthetic-paid-key");
    assert_eq!(seen[1]["body"]["model"], "ultima-alpha");
}

#[tokio::test]
async fn oauth_refresh_errors_reach_routes_pinned_requests_usage_and_probes() {
    let mut f = Fixture::new().await;
    let calls = Arc::new(AtomicUsize::new(0));
    let count = calls.clone();
    let app = Router::new().route(
        "/oauth/token",
        axum::routing::post(move || {
            count.fetch_add(1, Ordering::SeqCst);
            async {
                (
                    StatusCode::UNAUTHORIZED,
                    axum::Json(
                        json!({"error":{"code":"refresh_token_reused","message":"private-token"}}),
                    ),
                )
            }
        }),
    );
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let issuer_url = format!("http://{}", listener.local_addr().unwrap());
    let task = tokio::spawn(async move { axum::serve(listener, app).await.unwrap() });
    let mut config = (*f.proxy.config).clone();
    if let config::accounts::AccountConfig::Codex { issuer, .. } =
        config.accounts.get_mut("personal").unwrap()
    {
        *issuer = Some(issuer_url);
    }
    crate::codex_auth::tests::fixture(&f._dir.path().join("personal.json"), 1);
    f.proxy = Arc::new(local_snapshot(config, f.proxy.service.source.clone()).unwrap());
    let route = f.request(json!({"model":"gpt-6.1-sol","input":[]})).await;
    let pinned = super::super::forward(
        State(f.proxy.service.clone()),
        Request::builder()
            .method("POST")
            .uri("/v1/responses")
            .header("x-hey-proxy-provider", "personal")
            .header("x-hey-proxy-account", "existing-binding")
            .body(Body::empty())
            .unwrap(),
    )
    .await;
    for response in [route, pinned] {
        assert_eq!(response.status(), StatusCode::SERVICE_UNAVAILABLE);
        let bytes = axum::body::to_bytes(response.into_body(), 65536)
            .await
            .unwrap();
        let value: Value = serde_json::from_slice(&bytes).unwrap();
        assert_eq!(value["error"]["code"], "codex_refresh_token_reused");
        assert!(!String::from_utf8_lossy(&bytes).contains("private-token"));
    }
    let usage = subscription::account_usage(&f.proxy, "codex", "personal")
        .await
        .unwrap_err();
    assert_eq!(usage.1, "codex_refresh_token_reused");
    let probe = f
        .request(json!({"model":"gpt-6.1-sol","input":"hello-hey-proxy-model"}))
        .await;
    assert_eq!(probe.status(), StatusCode::OK);
    let bytes = axum::body::to_bytes(probe.into_body(), 65536)
        .await
        .unwrap();
    assert!(String::from_utf8_lossy(&bytes).contains("refresh token was already used"));
    assert_eq!(calls.load(Ordering::SeqCst), 1);
    assert!(
        f.seen.lock().unwrap().is_empty(),
        "auth failures must not choose another account or paid fallback"
    );
    task.abort();
}

#[tokio::test]
async fn codex_route_waits_for_refresh_beyond_old_selection_deadline() {
    let mut f = Fixture::new().await;
    let app = Router::new().route("/oauth/token", axum::routing::post(|| async {
        tokio::time::sleep(Duration::from_secs(26)).await;
        axum::Json(json!({"access_token":"refreshed-oauth-personal","refresh_token":"refreshed-personal","expires_in":3600}))
    }));
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let issuer_url = format!("http://{}", listener.local_addr().unwrap());
    let task = tokio::spawn(async move { axum::serve(listener, app).await.unwrap() });
    let mut config = (*f.proxy.config).clone();
    if let config::accounts::AccountConfig::Codex { issuer, .. } =
        config.accounts.get_mut("personal").unwrap()
    {
        *issuer = Some(issuer_url);
    }
    crate::codex_auth::tests::fixture(&f._dir.path().join("personal.json"), 1);
    f.proxy = Arc::new(local_snapshot(config, f.proxy.service.source.clone()).unwrap());
    let response = f.request(json!({"model":"gpt-6.1-sol","input":[]})).await;
    assert_eq!(response.status(), StatusCode::OK);
    assert_eq!(response.headers()["x-hey-proxy-provider"], "personal");
    assert_eq!(
        f.seen.lock().unwrap()[0]["auth"],
        "Bearer refreshed-oauth-personal"
    );
    task.abort();
}

#[tokio::test]
async fn openai_prefix_uses_default_subscription_without_model_rewrites() {
    let mut f = Fixture::new().await;
    let mut config = (*f.proxy.config).clone();
    config.routes.push(
        serde_json::from_value(json!({
            "model":"*", "api_shape":"responses", "legs":[{"provider":"personal"}]
        }))
        .unwrap(),
    );
    config.aliases = serde_json::from_value(json!([
        {"from":"gpt-6-astra", "to":"ultima-alpha"},
        {"from":"gpt-6.1-sol", "to":"aurora-alpha"}
    ]))
    .unwrap();
    f.proxy = Arc::new(local_snapshot(config, f.proxy.service.source.clone()).unwrap());
    for model in ["gpt-6-astra", "gpt-6.1-sol"] {
        let response = f.request(json!({"model":format!("openai/{model}"),"input":[],"reasoning":{"effort":"medium"}})).await;
        assert_eq!(response.status(), StatusCode::OK);
        assert_eq!(response.headers()["x-hey-proxy-provider"], "personal");
    }
    let seen = f.seen.lock().unwrap();
    assert_eq!(seen.len(), 2);
    for (request, model) in seen.iter().zip(["gpt-6-astra", "gpt-6.1-sol"]) {
        assert_eq!(request["auth"], "Bearer oauth-personal");
        assert_eq!(request["path"], "/backend-api/codex/responses");
        assert_eq!(request["body"]["model"], model);
        assert_eq!(request["body"]["reasoning"]["effort"], "medium");
    }
}

#[tokio::test]
async fn default_responses_subscription_leaves_native_claude_on_its_subscription() {
    let mut f = Fixture::new().await;
    f.claude();
    let mut config = (*f.proxy.config).clone();
    config.claude = config.accounts["sonnet"].apply(&config).claude;
    config.routes.retain(|r| r.model != "claude-sonnet-5-5");
    config.routes.push(
        serde_json::from_value(json!({
            "model":"*", "api_shape":"responses", "legs":[{"provider":"personal"}]
        }))
        .unwrap(),
    );
    f.proxy = Arc::new(local_snapshot(config, f.proxy.service.source.clone()).unwrap());
    let response = super::super::forward_api(f.proxy.clone(), Request::builder()
        .method("POST").uri("/v1/messages")
        .header(header::CONTENT_TYPE, "application/json")
        .body(Body::from(json!({"model":"claude-sonnet-5-5","messages":[{"role":"user","content":"synthetic"}],"max_tokens":16}).to_string())).unwrap()).await;
    assert_eq!(response.status(), StatusCode::OK);
    let seen = f.seen.lock().unwrap();
    assert_eq!(seen.len(), 1);
    assert_eq!(seen[0]["auth"], "Bearer sk-ant-oat01-synthetic-old");
    assert_eq!(seen[0]["path"], "/v1/messages");
    assert_eq!(seen[0]["body"]["model"], "claude-sonnet-5-5");
}

#[tokio::test]
async fn sonnet_uses_included_native_messages_then_explicit_paid_responses_adapter() {
    for exhausted in [false, true] {
        let mut f = Fixture::new().await;
        f.claude();
        if exhausted {
            f.cooldown("sonnet", "claude-sonnet-5-5").await;
        }
        let response = super::super::forward_api(f.proxy.clone(),Request::builder().method("POST").uri("/v1/messages")
            .header(header::CONTENT_TYPE,"application/json")
            .body(Body::from(json!({"model":"claude-sonnet-5-5","messages":[{"role":"user","content":"synthetic"}],"max_tokens":16,"stream":false}).to_string())).unwrap()).await;
        assert_eq!(f.usage_calls.load(Ordering::SeqCst), 0);
        let status = response.status();
        let bytes = axum::body::to_bytes(response.into_body(), 65536)
            .await
            .unwrap();
        assert_eq!(
            status,
            StatusCode::OK,
            "{}",
            String::from_utf8_lossy(&bytes)
        );
        let seen = f.seen.lock().unwrap();
        assert_eq!(seen.len(), 1);
        assert_eq!(
            seen[0]["auth"],
            if exhausted {
                "Bearer synthetic-paid-key"
            } else {
                "Bearer sk-ant-oat01-synthetic-old"
            }
        );
        assert_eq!(
            seen[0]["path"],
            if exhausted {
                "/v1/responses"
            } else {
                "/v1/messages"
            }
        );
        assert_eq!(seen[0]["body"]["model"], "claude-sonnet-5-5");
        assert_eq!(
            serde_json::from_slice::<Value>(&bytes).unwrap()["type"],
            "message"
        );
    }
}

#[tokio::test]
async fn probes_do_not_wait_for_the_usage_cache() {
    let f = Fixture::new().await;
    let selected = f.proxy.select("personal").await.unwrap();
    let _guard = selected.binding.as_ref().unwrap().quota.codex.lock().await;
    let start = tokio::time::Instant::now();
    let plain = f
        .request(json!({"model":"gpt-6.1-sol","input":"hello-hey-proxy"}))
        .await;
    assert_eq!(plain.headers()["x-hey-proxy-probe"], "true");
    assert!(start.elapsed() < Duration::from_secs(1));
    let response = f
        .request(json!({"model":"gpt-6.1-sol","input":"hello-hey-proxy-model"}))
        .await;
    let bytes = axum::body::to_bytes(response.into_body(), 100_000)
        .await
        .unwrap();
    let text = String::from_utf8(bytes.to_vec()).unwrap();
    assert!(text.contains("Using: personal"), "{text}");
    assert!(start.elapsed() < Duration::from_secs(1));
    assert!(f.seen.lock().unwrap().is_empty());
    assert_eq!(f.usage_calls.load(Ordering::SeqCst), 0);
}

#[tokio::test]
async fn native_messages_probe_reaches_real_selection_before_replying() {
    let mut f = Fixture::new().await;
    f.claude();
    let response = super::super::forward(State(f.proxy.service.clone()), Request::builder()
        .method("POST").uri("/v1/messages").header(header::CONTENT_TYPE,"application/json")
        .body(Body::from(json!({"model":"claude-sonnet-5-5","messages":[{"role":"user","content":"hello-hey-proxy-model"}]}).to_string())).unwrap()).await;
    assert_eq!(response.status(), StatusCode::OK);
    let bytes = axum::body::to_bytes(response.into_body(), 100_000)
        .await
        .unwrap();
    let value: Value = serde_json::from_slice(&bytes).unwrap();
    let text = value["content"][0]["text"].as_str().unwrap();
    assert!(
        text.contains("Using: sonnet -> claude/claude-sonnet-5-5"),
        "{text}"
    );
    assert_eq!(f.usage_calls.load(Ordering::SeqCst), 0);
    assert!(f.seen.lock().unwrap().is_empty());
}

#[tokio::test]
async fn model_probe_honors_upstream_cooldowns_and_paid_model_overrides() {
    let f = Fixture::new().await;
    let selected = f.proxy.select("personal").await.unwrap();
    quota::exhausted(&selected, "gpt-6.1-sol").await;
    for (model, expected, detail) in [
        (
            "gpt-6.1-sol",
            "Using: work -> codex/gpt-6.1-sol",
            "personal: quota exhausted (upstream cooldown)",
        ),
        (
            "gpt-6-astra",
            "Using: ultima -> openai/ultima-alpha",
            "Reasoning: high",
        ),
    ] {
        let response = f.request(json!({"model":model,"input":"hello-hey-proxy-model","reasoning":{"effort":"medium"}})).await;
        let bytes = axum::body::to_bytes(response.into_body(), 100_000)
            .await
            .unwrap();
        let text = String::from_utf8(bytes.to_vec()).unwrap();
        assert!(text.contains(expected) && text.contains(detail), "{text}");
    }
    assert!(f.seen.lock().unwrap().is_empty());
    assert_eq!(f.usage_calls.load(Ordering::SeqCst), 0);
}

#[tokio::test]
async fn subscription_cooldowns_select_configured_paid_key() {
    let f = Fixture::new().await;
    f.cooldown("personal", "gpt-6.1-sol").await;
    f.cooldown("work", "gpt-6.1-sol").await;
    let response = f
        .request(json!({"model":"gpt-6.1-sol","input":[],"stream":true}))
        .await;
    assert_eq!(response.status(), StatusCode::OK);
    assert_eq!(response.headers()["x-hey-proxy-provider"], "ultima");
    let seen = f.seen.lock().unwrap();
    assert_eq!(seen.len(), 1);
    assert_eq!(seen[0]["auth"], "Bearer synthetic-paid-key");
    assert_eq!(seen[0]["account"], "");
    assert_eq!(seen[0]["body"]["model"], "gpt-6.1-sol");
    assert!(seen[0]["body"]["reasoning"].is_null());
}

#[tokio::test]
async fn typed_429_advances_but_auth_policy_invalid_and_transient_failures_do_not() {
    for (status, code, advances) in [
        (429, "usage_limit_reached", true),
        (429, "insufficient_quota", true),
        (429, "rate_limit_exceeded", false),
        (503, "server_error", false),
        (403, "usage_limit_reached", false),
        (401, "authentication_error", false),
        (400, "invalid_request_error", false),
        (429, "content_policy_violation", false),
    ] {
        let f = Fixture::new().await;
        *f.failure.lock().unwrap() = Some((
            status,
            "application/json".into(),
            json!({"error":{"code":code}}).to_string(),
        ));
        let response = f
            .request(json!({"model":"gpt-6.1-sol","input":[],"stream":true}))
            .await;
        assert_eq!(
            response.status().as_u16(),
            if advances { 200 } else { status },
            "{code}"
        );
        assert_eq!(
            f.seen.lock().unwrap().len(),
            if advances { 2 } else { 1 },
            "{code}"
        );
        if advances {
            f.seen.lock().unwrap().clear();
            let response = f
                .request(json!({"model":"gpt-6.1-sol","input":[],"stream":true}))
                .await;
            assert_eq!(response.headers()["x-hey-proxy-provider"], "work");
            assert_eq!(f.seen.lock().unwrap().len(), 1);
        }
    }
}

#[tokio::test]
async fn stateful_and_signed_history_uses_first_provider_without_rewriting_history() {
    let f = Fixture::new().await;
    for extra in [
        json!({"previous_response_id":"resp_remote"}),
        json!({"conversation":"conv_remote"}),
        json!({"input":[{"type":"reasoning","encrypted_content":"synthetic"}]}),
        json!({"tools":[{"type":"web_search"}]}),
        json!({"input":[{"type":"thinking","signature":"signed"}]}),
    ] {
        let mut input = json!({"model":"gpt-6.1-sol","input":[],"stream":true});
        input
            .as_object_mut()
            .unwrap()
            .extend(extra.as_object().unwrap().clone());
        let response = f.request(input).await;
        assert_eq!(response.status(), StatusCode::OK);
        assert_eq!(response.headers()["x-hey-proxy-provider"], "personal");
        let seen = f.seen.lock().unwrap();
        let sent = seen.last().unwrap();
        assert_eq!(sent["account"], "personal");
        for (key, value) in extra.as_object().unwrap() {
            assert_eq!(&sent["body"][key], value, "{key}");
        }
    }
    assert_eq!(f.usage_calls.load(Ordering::SeqCst), 0);
    assert_eq!(f.seen.lock().unwrap().len(), 5);
}

#[tokio::test]
async fn account_bound_history_never_skips_an_exhausted_first_provider() {
    let f = Fixture::new().await;
    f.cooldown("personal", "gpt-6.1-sol").await;
    let response = f
        .request(json!({"model":"gpt-6.1-sol","input":[
        {"type":"compaction","encrypted_content":"synthetic"}
    ],"stream":true}))
        .await;
    assert_eq!(response.status(), StatusCode::TOO_MANY_REQUESTS);
    assert_eq!(f.usage_calls.load(Ordering::SeqCst), 0);
    assert!(f.seen.lock().unwrap().is_empty());
}

#[tokio::test]
async fn stateful_stream_returns_prelude_without_waiting_for_generation() {
    let f = Fixture::new().await;
    let gate = Arc::new(tokio::sync::Notify::new());
    *f.response_gate.lock().unwrap() = Some(gate.clone());
    let prelude = "data: {\"type\":\"response.created\",\"response\":{\"output\":[]}}\n\n";
    *f.failure.lock().unwrap() = Some((200, "text/event-stream".into(), prelude.into()));
    let response = tokio::time::timeout(
        Duration::from_secs(1),
        f.request(json!({
            "model":"gpt-6.1-sol", "stream":true,
            "input":[{"type":"compaction","encrypted_content":"synthetic"}]
        })),
    )
    .await
    .expect("A request that cannot switch providers must not buffer its prelude");
    assert_eq!(response.status(), StatusCode::OK);
    let mut stream = response.into_body().into_data_stream();
    let first = tokio::time::timeout(Duration::from_secs(1), stream.next())
        .await
        .unwrap()
        .unwrap()
        .unwrap();
    assert_eq!(first, prelude);
    gate.notify_one();
    assert!(stream.next().await.is_none());
    assert_eq!(f.seen.lock().unwrap().len(), 1);
}

#[tokio::test]
async fn account_bound_history_never_replays_upstream_quota_refusal() {
    for (status, content_type, body) in [
        (
            429,
            "application/json",
            r#"{"error":{"code":"usage_limit_reached"}}"#,
        ),
        (
            200,
            "text/event-stream",
            "data: {\"type\":\"response.failed\",\"response\":{\"error\":{\"code\":\"usage_limit_reached\"}}}\n\n",
        ),
    ] {
        let f = Fixture::new().await;
        *f.failure.lock().unwrap() = Some((status, content_type.into(), body.into()));
        let response = f
            .request(json!({"model":"gpt-6.1-sol","input":[
            {"type":"compaction","encrypted_content":"synthetic"}
        ],"stream":true}))
            .await;
        assert_eq!(response.status().as_u16(), status);
        assert_eq!(response.headers()["x-hey-proxy-provider"], "personal");
        assert_eq!(
            axum::body::to_bytes(response.into_body(), 65536)
                .await
                .unwrap(),
            body
        );
        assert_eq!(f.seen.lock().unwrap().len(), 1);
        assert_eq!(f.usage_calls.load(Ordering::SeqCst), 0);
    }
}

#[tokio::test]
async fn stream_quota_refusals_advance_but_committed_output_never_replays() {
    let refusal = "data: {\"type\":\"response.failed\",\"response\":{\"error\":{\"code\":\"usage_limit_reached\"}}}\n\n";
    for streaming in [true, false] {
        let f = Fixture::new().await;
        *f.failure.lock().unwrap() = Some((200, "text/event-stream".into(), refusal.into()));
        let response = f
            .request(json!({"model":"gpt-6.1-sol","input":[],"stream":streaming}))
            .await;
        assert_eq!(response.status(), StatusCode::OK);
        assert_eq!(response.headers()["x-hey-proxy-provider"], "work");
        assert_eq!(f.seen.lock().unwrap().len(), 2);
    }
    for event in [
        "response.output_text.delta",
        "response.output_item.added",
        "response.reasoning.delta",
    ] {
        let f = Fixture::new().await;
        let body = format!("data: {{\"type\":\"{event}\"}}\n\n{refusal}");
        *f.failure.lock().unwrap() = Some((200, "text/event-stream".into(), body.clone()));
        let response = f
            .request(json!({"model":"gpt-6.1-sol","input":[],"stream":true}))
            .await;
        assert_eq!(response.headers()["x-hey-proxy-provider"], "personal");
        assert_eq!(
            axum::body::to_bytes(response.into_body(), 65536)
                .await
                .unwrap(),
            body
        );
        assert_eq!(f.seen.lock().unwrap().len(), 1);
    }
}

#[tokio::test]
async fn pin_bypasses_automatic_routes() {
    let f = Fixture::new().await;
    let selected = f.proxy.select("personal").await.unwrap();
    let response = super::super::forward_api(
        Arc::new(selected),
        Request::builder()
            .method("POST")
            .uri("/responses")
            .header(header::CONTENT_TYPE, "application/json")
            .body(Body::from(
                json!({"model":"gpt-6-astra","input":[],"stream":true}).to_string(),
            ))
            .unwrap(),
    )
    .await;
    assert_eq!(response.status(), StatusCode::OK);
    assert_eq!(f.seen.lock().unwrap()[0]["auth"], "Bearer oauth-personal");
    assert_eq!(f.seen.lock().unwrap()[0]["body"]["model"], "gpt-6-astra");
    assert_eq!(f.usage_calls.load(Ordering::SeqCst), 0);
}

#[tokio::test]
async fn subscription_capacity_events_use_the_responses_retry_translation_without_replay() {
    for content_type in ["", "text/event-stream"] {
        for kind in ["response.failed", "error"] {
            let f = Fixture::new().await;
            let original = json!({"code":"server_is_overloaded","type":"server_is_overloaded","message":"Selected model is at capacity"});
            let event = if kind == "response.failed" {
                json!({"type":kind,"response":{"id":"synthetic-refusal","error":original}})
            } else {
                json!({"type":kind,"status":503,"error":original})
            };
            let prelude = "data: {\"type\":\"response.created\",\"response\":{\"output\":[]}}\n\n";
            *f.failure.lock().unwrap() = Some((
                200,
                content_type.into(),
                format!("{prelude}data: {event}\n\n"),
            ));
            let response = f
                .request(json!({"model":"gpt-6.1-sol","input":[],"stream":true}))
                .await;
            assert_eq!(
                response.headers()[header::CONTENT_TYPE],
                "text/event-stream"
            );
            assert_eq!(response.headers()["x-hey-proxy-provider"], "personal");
            let bytes = axum::body::to_bytes(response.into_body(), 65536)
                .await
                .unwrap();
            assert!(bytes.starts_with(prelude.as_bytes()));
            let events = sse::SseDecoder::default().feed(&bytes, true).unwrap();
            let result = events.last().unwrap();
            let error = result
                .pointer("/response/error")
                .or_else(|| result.get("error"))
                .unwrap();
            assert_eq!(error["code"], "server_error", "{result}");
            assert_eq!(error["type"], "server_error");
            assert_eq!(error["upstream_code"], "server_is_overloaded");
            assert!(
                error["message"]
                    .as_str()
                    .unwrap()
                    .contains("Selected model is at capacity")
            );
            if kind == "error" {
                assert_eq!(result["status"], 500);
            }
            assert_eq!(
                f.seen.lock().unwrap().len(),
                1,
                "translation must not replay or switch providers"
            );
            assert_eq!(f.usage_calls.load(Ordering::SeqCst), 0);
        }
    }
}

#[tokio::test]
async fn codex_missing_content_type_remains_sse_and_nonstreaming_collects_terminal_object() {
    for streaming in [true, false] {
        let f = Fixture::new().await;
        let body = "data: {\"type\":\"response.created\",\"response\":{\"output\":[]}}\n\ndata: {\"type\":\"response.completed\",\"response\":{\"id\":\"synthetic-done\",\"object\":\"response\",\"status\":\"completed\",\"output\":[]}}\n\n";
        *f.failure.lock().unwrap() = Some((200, String::new(), body.into()));
        let response = f
            .request(json!({"model":"gpt-6.1-sol","input":[],"stream":streaming}))
            .await;
        assert_eq!(response.status(), StatusCode::OK);
        assert_eq!(
            response.headers()[header::CONTENT_TYPE],
            if streaming {
                "text/event-stream"
            } else {
                "application/json"
            }
        );
        let bytes = axum::body::to_bytes(response.into_body(), 65536)
            .await
            .unwrap();
        if streaming {
            assert_eq!(bytes, body);
        } else {
            assert_eq!(
                serde_json::from_slice::<Value>(&bytes).unwrap()["id"],
                "synthetic-done"
            );
        }
        assert_eq!(f.seen.lock().unwrap().len(), 1);
    }
}

#[tokio::test]
async fn astra_routes_directly_without_quota_or_recommender_and_scopes_override() {
    let f = Fixture::new().await;
    let response = f
        .request(json!({"model":"gpt-6-astra","input":[],"stream":true}))
        .await;
    assert_eq!(response.status(), StatusCode::OK);
    assert_eq!(
        response.headers()["x-hey-proxy-requested-model"],
        "gpt-6-astra"
    );
    assert_eq!(f.usage_calls.load(Ordering::SeqCst), 0);
    let seen = f.seen.lock().unwrap();
    assert_eq!(seen.len(), 1);
    assert_eq!(seen[0]["body"]["model"], "ultima-alpha");
    assert_eq!(seen[0]["body"]["reasoning"]["effort"], "high");
    assert_eq!(seen[0]["auth"], "Bearer synthetic-paid-key");
    assert_eq!(seen[0]["account"], "");
}

#[tokio::test]
async fn sol_uses_exact_subscription_credentials_and_next_account_on_exhaustion() {
    let f = Fixture::new().await;
    f.cooldown("personal", "gpt-6.1-sol").await;
    let response = f
        .request(json!({"model":"gpt-6.1-sol","input":[],"stream":true}))
        .await;
    assert_eq!(response.status(), StatusCode::OK);
    assert_eq!(f.usage_calls.load(Ordering::SeqCst), 0);
    let seen = f.seen.lock().unwrap();
    assert_eq!(seen.len(), 1);
    assert_eq!(seen[0]["path"], "/backend-api/codex/responses");
    assert_eq!(seen[0]["auth"], "Bearer oauth-work");
    assert_eq!(seen[0]["account"], "work");
    assert_eq!(seen[0]["body"]["model"], "gpt-6.1-sol");
    assert_eq!(seen[0]["body"]["store"], false);
}

#[tokio::test]
async fn reasoning_history_switches_on_quota_and_preserves_messages_and_tool_pairs() {
    for cooling_down in [true, false] {
        let f = Fixture::new().await;
        if cooling_down {
            f.cooldown("personal", "gpt-6.1-sol").await;
        } else {
            *f.failure.lock().unwrap() = Some((
                429,
                "application/json".into(),
                json!({"error":{"code":"usage_limit_reached"}}).to_string(),
            ));
        }
        let history = json!([
            {"role":"user","content":"synthetic request"},
            {"type":"reasoning","encrypted_content":"opaque","summary":[]},
            {"type":"function_call","name":"lookup","call_id":"call_1","arguments":"{}"},
            {"type":"function_call_output","call_id":"call_1","output":"synthetic result"},
            {"type":"custom_tool_call","name":"patch","call_id":"call_2","input":"synthetic patch"},
            {"type":"custom_tool_call_output","call_id":"call_2","output":"done"},
            {"role":"assistant","content":"visible answer"}
        ]);
        let response = f.request(json!({"model":"gpt-6.1-sol","input":history,"stream":true,
            "tools":[{"type":"function","name":"lookup","parameters":{"type":"object"}},{"type":"web_search"}]
        })).await;
        assert_eq!(response.status(), StatusCode::OK);
        assert_eq!(response.headers()["x-hey-proxy-provider"], "work");
        let seen = f.seen.lock().unwrap();
        assert_eq!(seen.len(), if cooling_down { 1 } else { 2 });
        if !cooling_down {
            assert_eq!(seen[0]["body"]["input"], history);
        }
        let mut expected = history.as_array().unwrap().clone();
        expected.remove(1);
        assert_eq!(seen.last().unwrap()["body"]["input"], json!(expected));
        assert_eq!(
            seen.last().unwrap()["body"]["tools"][1]["type"],
            "web_search"
        );
    }
}

#[test]
fn reasoning_cleanup_is_limited_to_history_and_preserves_compaction() {
    let mut body = json!({"input":[
        {"type":"reasoning","encrypted_content":"remove"},
        {"type":"compaction","encrypted_content":"keep"},
        {"type":"function_call_output","call_id":"c","output":{"type":"reasoning","signature":"tool data"}},
        {"role":"user","content":"reasoning is ordinary text"}
    ],"reasoning":{"effort":"high"},"tools":[{"type":"function","parameters":{"properties":{"signature":{"type":"string"}}}}]});
    let mut expected = body.clone();
    expected["input"].as_array_mut().unwrap().remove(0);
    assert_eq!(strip_reasoning(&mut body), 1);
    assert_eq!(body, expected);
    assert_eq!(replay_blocker(&body), Some("provider_bound_history"));
    assert_eq!(strip_reasoning(&mut body), 0);
    let mut native = json!({"messages":[
        {"role":"user","content":[{"type":"text","text":"synthetic"}]},
        {"role":"assistant","content":[{"type":"thinking","thinking":"optional","signature":"opaque"}]},
        {"role":"assistant","content":[{"type":"redacted_thinking","data":"opaque"},{"type":"tool_use","id":"t","name":"lookup","input":{"signature":"argument"}}]},
        {"role":"user","content":[{"type":"tool_result","tool_use_id":"t","content":"result"}]}
    ]});
    let mut expected = native.clone();
    expected["messages"].as_array_mut().unwrap().remove(1);
    expected["messages"][1]["content"]
        .as_array_mut()
        .unwrap()
        .remove(0);
    assert_eq!(strip_reasoning(&mut native), 2);
    assert_eq!(native, expected);
}

#[tokio::test]
async fn native_thinking_can_fall_back_without_losing_tool_history() {
    let mut f = Fixture::new().await;
    f.claude();
    f.cooldown("sonnet", "claude-sonnet-5-5").await;
    let response=super::super::forward_api(f.proxy.clone(),Request::builder().method("POST").uri("/v1/messages")
        .header(header::CONTENT_TYPE,"application/json")
        .body(Body::from(json!({"model":"claude-sonnet-5-5","max_tokens":16,"stream":false,
            "messages":[
                {"role":"user","content":"synthetic"},
                {"role":"assistant","content":[{"type":"thinking","thinking":"optional","signature":"foreign"},{"type":"tool_use","id":"c","name":"lookup","input":{}}]},
                {"role":"user","content":[{"type":"tool_result","tool_use_id":"c","content":"result"}]}
            ],"tools":[{"name":"lookup","input_schema":{"type":"object"}}]
        }).to_string())).unwrap()).await;
    assert_eq!(response.status(), StatusCode::OK);
    assert_eq!(response.headers()["x-hey-proxy-provider"], "ultima");
    assert_eq!(response.headers()["x-hey-proxy-reasoning-stripped"], "1");
    let seen = f.seen.lock().unwrap();
    assert_eq!(seen.len(), 1);
    let input = seen[0]["body"]["input"].as_array().unwrap();
    assert!(
        input
            .iter()
            .any(|i| i["type"] == "function_call" && i["call_id"] == "c")
    );
    assert!(input.iter().any(|i| i["type"] == "function_call_output"
        && i["call_id"] == "c"
        && i["output"] == json!([{"type":"input_text","text":"result"}])));
}

#[tokio::test]
async fn switchable_stream_does_not_wait_seconds_for_generation() {
    let f = Fixture::new().await;
    let gate = Arc::new(tokio::sync::Notify::new());
    *f.response_gate.lock().unwrap() = Some(gate.clone());
    let prelude = "data: {\"type\":\"response.created\",\"response\":{\"output\":[]}}\n\n";
    *f.failure.lock().unwrap() = Some((200, "text/event-stream".into(), prelude.into()));
    let response = tokio::time::timeout(
        Duration::from_secs(1),
        f.request(json!({
            "model":"gpt-6.1-sol", "stream":true,
            "input":[{"type":"reasoning","encrypted_content":"synthetic"}]
        })),
    )
    .await
    .expect("Fallback inspection must not stall response headers for model generation");
    assert_eq!(response.status(), StatusCode::OK);
    let mut stream = response.into_body().into_data_stream();
    assert_eq!(stream.next().await.unwrap().unwrap(), prelude);
    gate.notify_one();
    assert!(stream.next().await.is_none());
    assert_eq!(f.seen.lock().unwrap().len(), 1);
}

#[tokio::test]
async fn inference_and_model_probe_skip_subscription_usage() {
    let f = Fixture::new().await;
    for stream in [false, true] {
        let probe = f
            .request(json!({"model":"gpt-6.1-sol","input":"hello-hey-proxy-model","stream":stream}))
            .await;
        let body = axum::body::to_bytes(probe.into_body(), 100_000)
            .await
            .unwrap();
        assert!(String::from_utf8_lossy(&body).contains("Using: personal"));
    }
    assert!(f.seen.lock().unwrap().is_empty());
    let actual = f.request(json!({"model":"gpt-6.1-sol","input":[]})).await;
    assert_eq!(actual.headers()["x-hey-proxy-provider"], "personal");
    assert_eq!(f.usage_calls.load(Ordering::SeqCst), 0);
}

#[tokio::test]
async fn limits_block_disabled_paid_and_unverified_routes_before_inference() {
    let mut f = Fixture::new().await;
    let mut config = (*f.proxy.config).clone();
    config.disabled_providers.push("ultima".into());
    config.subscription_only.push("*".into());
    f.proxy = Arc::new(local_snapshot(config.clone(), f.proxy.service.source.clone()).unwrap());
    assert_eq!(
        f.request(json!({"model":"gpt-6-astra"})).await.status(),
        StatusCode::FORBIDDEN
    );
    config.disabled_providers.clear();
    f.proxy = Arc::new(local_snapshot(config.clone(), f.proxy.service.source.clone()).unwrap());
    assert_eq!(
        f.request(json!({"model":"gpt-6-astra"})).await.status(),
        StatusCode::PAYMENT_REQUIRED
    );
    assert_eq!(
        f.request(json!({"model":"gpt-6.1-sol"})).await.status(),
        StatusCode::SERVICE_UNAVAILABLE
    );
    assert_eq!(f.usage_calls.load(Ordering::SeqCst), 1);
    assert!(f.seen.lock().unwrap().is_empty());
    config.subscription_only = vec!["gpt-6.1-sol".into()];
    f.proxy = Arc::new(local_snapshot(config, f.proxy.service.source.clone()).unwrap());
    assert!(
        f.request(json!({"model":"gpt-6-astra"}))
            .await
            .status()
            .is_success()
    );
}
