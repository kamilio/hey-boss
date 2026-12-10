use super::super::subscription::resets;
use super::*;
use hey_proxy::usage::ResetRequest;
use sha2::{Digest, Sha256};
use tokio::time::Instant;

#[derive(Default)]
pub(in crate::proxy) struct Cache {
    identity: Option<[u8; 32]>,
    retry_at: Option<Instant>,
    updated_at: Option<u64>,
    data: Option<Value>,
    error: Option<String>,
}
impl Cache {
    fn value(&self) -> Value {
        json!({"state":if self.error.is_some() { if self.data.is_some() {"stale"} else {"error"} } else {"ok"},
            "updated_at":self.updated_at,"data":self.data,"error":self.error,
            "retry_after_seconds":self.retry_at.map(|t| t.saturating_duration_since(Instant::now()).as_secs())})
    }
}
fn reply(value: Value) -> Response {
    ([(header::CACHE_CONTROL, "no-store")], axum::Json(value)).into_response()
}
fn percent(value: &Value) -> Option<f64> {
    value.as_f64().filter(|n| n.is_finite() && *n >= 0.0)
}
fn bounded(value: &Value) -> Option<String> {
    value.as_str().map(|s| s.chars().take(160).collect())
}

// Only quota fields leave this endpoint, never arbitrary upstream metadata or account details.
fn normalize(value: &Value) -> Result<Value> {
    ensure!(value.is_object(), "Claude usage response is invalid");
    let mut windows = Vec::new();
    for (key, label) in [
        ("five_hour", "Session · 5 hours"),
        ("seven_day", "Weekly · all models"),
        ("seven_day_sonnet", "Weekly · Sonnet"),
        ("seven_day_opus", "Weekly · Opus"),
        ("seven_day_oauth_apps", "Weekly · OAuth apps"),
        ("seven_day_routines", "Weekly · Routines"),
    ] {
        if value[key].is_object() {
            windows.push(json!({"id":key,"label":label,"used_percent":percent(&value[key]["utilization"]),"resets_at":bounded(&value[key]["resets_at"])}));
        }
    }
    if let Some(limits) = value["limits"].as_array() {
        for (index, limit) in limits.iter().take(64).enumerate() {
            if !limit.is_object() {
                continue;
            }
            // Claude repeats the session and weekly totals in both legacy and new fields.
            // Only discard an alias with matching measurements and no model scope.
            // `is_active` marks the binding limit, not whether the limit exists.
            let alias = match limit["kind"].as_str() {
                Some("session") => "five_hour",
                Some("weekly_all") => "seven_day",
                _ => "",
            };
            if limit["scope"]
                .as_object()
                .is_none_or(|scope| scope.values().all(Value::is_null))
                && percent(&limit["percent"]).is_some()
                && bounded(&limit["resets_at"]).is_some()
                && windows.iter().any(|window| {
                    window["id"] == alias
                        && percent(&window["used_percent"]) == percent(&limit["percent"])
                        && bounded(&window["resets_at"]) == bounded(&limit["resets_at"])
                })
            {
                continue;
            }
            let label = bounded(&limit["scope"]["model"]["display_name"])
                .map(|name| format!("Weekly · {name}"))
                .filter(|_| limit["kind"] == "weekly_scoped")
                .or_else(|| bounded(&limit["scope"]["model"]["display_name"]))
                .or_else(|| bounded(&limit["scope"]["model"]["id"]))
                .or_else(|| bounded(&limit["kind"]))
                .unwrap_or_else(|| "Subscription limit".into());
            windows.push(json!({"id":format!("limit_{index}"),"label":label,"group":bounded(&limit["group"]),"model":bounded(&limit["scope"]["model"]["id"]),"used_percent":percent(&limit["percent"]),"resets_at":bounded(&limit["resets_at"])}));
        }
    }
    for window in &mut windows {
        window["remaining_percent"] =
            json!(percent(&window["used_percent"]).map(|used| (100.0 - used).max(0.0)));
    }
    let extra = &value["extra_usage"];
    let extra = extra.is_object().then(|| json!({"enabled":extra["is_enabled"].as_bool(),"used_percent":percent(&extra["utilization"]),
        "used_credits":percent(&extra["used_credits"]),"monthly_limit":percent(&extra["monthly_limit"]),"currency":bounded(&extra["currency"]),
        "remaining_percent":percent(&extra["utilization"]).map(|used| (100.0 - used).max(0.0)),
        "spend":extra_spend(extra)}));
    ensure!(
        !windows.is_empty() || extra.is_some(),
        "Claude did not report any subscription limits"
    );
    let grants = value["cedar_ember"]["grants"].as_array().map(|grants| grants.iter().take(64).filter_map(|g| {
        Some(json!({"id":bounded(&g["id"])? ,"label":bounded(&g["label"])? ,"remaining":g["resets_left"].as_u64()?,
            "expires_at":bounded(&g["ends_at"]),"usable":value["cedar_ember"]["eligible"] == true && g["usable_now"] == true && g["paused"] != true}))
    }).collect::<Vec<_>>());
    Ok(
        json!({"windows":windows,"extra_usage":extra,"resets":grants,
        "availability_unknown":value["limits"].as_array().is_some_and(|limits|limits.len()>64)}),
    )
}
// OAuth extra_usage uses hundredths of the currency unit, USD when omitted.
// Keep legacy raw fields above; expose explicit major-unit amounts for all clients.
fn extra_spend(extra: &Value) -> Option<hey_proxy::usage::SpendLimit> {
    let currency = match &extra["currency"] {
        Value::Null => "USD".to_owned(),
        Value::String(code) if code.trim().is_empty() => "USD".to_owned(),
        Value::String(code)
            if code.trim().len() == 3 && code.trim().bytes().all(|c| c.is_ascii_alphabetic()) =>
        {
            code.trim().to_ascii_uppercase()
        }
        _ => return None, // Unrecognized units must never silently become dollars.
    };
    let used = percent(&extra["used_credits"]).map(|n| n / 100.0);
    let limit = percent(&extra["monthly_limit"]).map(|n| n / 100.0);
    Some(hey_proxy::usage::SpendLimit {
        currency,
        period: "monthly".into(),
        used,
        limit,
        remaining: used.zip(limit).map(|(used, limit)| (limit - used).max(0.0)),
        over_limit: used.zip(limit).map(|(used, limit)| (used - limit).max(0.0)),
        resets_at: None,
    })
}
fn retry_delay(headers: &HeaderMap) -> Duration {
    let raw = headers
        .get(header::RETRY_AFTER)
        .and_then(|h| h.to_str().ok());
    let seconds = raw
        .and_then(|v| v.parse::<u64>().ok())
        .or_else(|| {
            raw.and_then(|v| httpdate::parse_http_date(v).ok())
                .map(|t| {
                    t.duration_since(SystemTime::now())
                        .unwrap_or_default()
                        .as_secs()
                })
        })
        .unwrap_or(60);
    Duration::from_secs(seconds.clamp(30, 86400))
}

pub(in crate::proxy) async fn usage(
    State(service): State<Arc<Service>>,
    request: Request,
) -> Response {
    let proxy = service.snapshot();
    if proxy.config.mode == Mode::Client {
        return super::super::forward(State(service), request).await;
    }
    reply(reading(&proxy).await)
}

pub(in crate::proxy) async fn reading(proxy: &Proxy) -> Value {
    read_or_reset(proxy, None).await
}

pub(in crate::proxy) async fn read_or_reset(proxy: &Proxy, reset: Option<&ResetRequest>) -> Value {
    let service = &proxy.service;
    let default_provider;
    let provider = if let Some(configured) = &proxy.config.claude {
        configured
    } else if service
        .source
        .as_deref()
        .is_some_and(|p| p.with_extension("claude.json").exists())
    {
        default_provider = ProviderConfig::default();
        &default_provider
    } else {
        return json!({"state":"disabled"});
    };
    if provider.auth != crate::claude_auth::Auth::Subscription {
        return json!({"state":"disabled"});
    }
    let path = match proxy
        .claude
        .paths
        .resolve(provider, service.source.as_deref())
        .await
    {
        Ok(path) => path,
        Err(_) => {
            return json!({"state":"error","error":"Claude credential store is not configured"});
        }
    };
    let token = if let Some(binding) = &proxy.binding {
        binding.token.clone()
    } else {
        match proxy.claude.tokens.token(&path, &proxy.client).await {
            Ok(token) => token,
            Err(error) => {
                return json!({"state":"error","error":error.to_string(),
                "retry_after_seconds":error.downcast_ref::<crate::claude_auth::RefreshError>().and_then(|e| e.retry_after())});
            }
        }
    };
    let identity: [u8; 32] = Sha256::digest(
        format!("{}\0{}\0{}", path.display(), provider.upstream_url, token).as_bytes(),
    )
    .into();
    // This mutex coalesces polling across tabs. It never blocks model requests.
    let legacy_quota = if proxy.binding.is_none() && !proxy.config.accounts.is_empty() {
        let resolved = async {
            let id = crate::claude_auth::account_identity(
                &path,
                &proxy.client,
                &provider.upstream_url,
                &token,
                provider.workspace_id.as_deref(),
            )
            .await?;
            proxy.quota_for("claude", &id).await
        }
        .await;
        match resolved {
            Ok(quota) => Some(quota),
            Err(_) => return json!({"state":"error","error":"Subscription identity unavailable"}),
        }
    } else {
        None
    };
    let identity = proxy
        .binding
        .as_ref()
        .map(|b| Sha256::digest(b.reference.as_bytes()).into())
        .or_else(|| {
            legacy_quota
                .as_ref()
                .map(|(reference, _)| Sha256::digest(reference.as_bytes()).into())
        })
        .unwrap_or(identity);
    let cache_mutex = proxy
        .binding
        .as_ref()
        .map(|b| &b.quota.claude)
        .or_else(|| legacy_quota.as_ref().map(|(_, quota)| &quota.claude))
        .unwrap_or(&proxy.claude.usage);
    let mut cache = cache_mutex.lock().await;
    if cache.identity != Some(identity) {
        *cache = Cache {
            identity: Some(identity),
            ..Default::default()
        };
    }
    if let Some(reset) = reset {
        if cache.error.is_some() || !resets::validate(cache.data.as_ref(), cache.updated_at, reset)
        {
            return resets::result(false, "Refresh usage and select an available reset.");
        }
        let org = match crate::claude_auth::account_identity(
            &path,
            &proxy.client,
            &provider.upstream_url,
            &token,
            None,
        )
        .await
        {
            Ok(org) if org.bytes().all(|c| c.is_ascii_alphanumeric() || c == b'-') => org,
            _ => {
                return resets::result(
                    false,
                    "Cannot verify the subscription account. Refresh usage.",
                );
            }
        };
        let request = proxy.client.post(format!("{}/api/organizations/{org}/reset_rate_limits", provider.upstream_url.trim_end_matches('/')))
            .bearer_auth(&token).header("anthropic-beta", OAUTH_BETA).header("user-agent", resets::CLAUDE_USER_AGENT)
            .json(&json!({"program":"cedar_ember","grant_id":reset.grant_id,"request_id":reset.request_id}));
        let result = resets::send(request, "claude").await;
        // Invalidate even an uncertain outcome; never offer the same cached credit again.
        cache.data = None;
        cache.updated_at = None;
        cache.retry_at = None;
        cache.error = None;
        return result;
    }
    if cache.error.is_none()
        && super::super::routes::quota::crossed_reset(cache.data.as_ref(), cache.updated_at)
    {
        cache.retry_at = None;
    }
    if cache.retry_at.is_some_and(|t| t > Instant::now()) {
        return cache.value();
    }
    let mut delay = Duration::from_secs(provider.usage_cache_seconds);
    let result = async {
        let mut response = proxy.client.get(format!("{}/api/oauth/usage?cedar_ember=1", provider.upstream_url.trim_end_matches('/')))
            .timeout(Duration::from_secs(20)).bearer_auth(token).header("anthropic-beta", OAUTH_BETA)
            .header("user-agent", resets::CLAUDE_USER_AGENT).header("accept", "application/json").send().await
            .map_err(|_| anyhow::anyhow!("Cannot reach Claude usage endpoint"))?;
        let status = response.status();
            if status == StatusCode::UNAUTHORIZED { proxy.rejected_binding().await; }
        if status == StatusCode::TOO_MANY_REQUESTS {
            delay = delay.max(retry_delay(response.headers()));
            anyhow::bail!("Claude usage is rate limited; waiting before retrying");
        }
        if matches!(status.as_u16(), 401 | 403) {
            anyhow::bail!("Claude usage authorization rejected; sign in again with hey-proxy claude-login (profile scope is required)");
        }
        ensure!(status.is_success(), "Claude usage unavailable (HTTP {})", status.as_u16());
        let mut bytes = Vec::new();
        while let Some(chunk) = response.chunk().await.map_err(|_| anyhow::anyhow!("Cannot read Claude usage response"))? {
            ensure!(bytes.len() + chunk.len() <= 1024 * 1024, "Claude usage response is too large");
            bytes.extend_from_slice(&chunk);
        }
        let value: Value = serde_json::from_slice(&bytes).map_err(|_| anyhow::anyhow!("Claude usage response is invalid"))?;
        normalize(&value)
    }.await;
    cache.retry_at = Some(Instant::now() + delay);
    match result {
        Ok(data) => {
            cache.data = Some(data);
            cache.updated_at = Some(crate::claude_auth::now());
            cache.error = None;
        }
        Err(error) => {
            cache.error = Some(error.to_string());
        }
    }
    cache.value()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn duplicate_session_alias_is_removed_without_losing_distinct_limits() {
        let data = normalize(&json!({
            "five_hour":{"utilization":72,"resets_at":"2026-10-20T21:30:00Z"},
            "limits":[
                {"kind":"session","group":"session","percent":72,"resets_at":"2026-10-20T21:30:00Z"},
                {"kind":"session","percent":72,"scope":{"model":{"id":"sonnet"}},"resets_at":"2026-10-20T21:30:00Z"},
                {"kind":"session","percent":73,"resets_at":"2026-10-20T21:30:00Z"},
                {"kind":"session","percent":72,"resets_at":"2026-10-20T22:30:00Z"}
            ]
        })).unwrap();
        assert_eq!(data["windows"].as_array().unwrap().len(), 4);
        assert_eq!(data["windows"][0]["id"], "five_hour");
        assert_eq!(data["windows"][1]["model"], "sonnet");
        let real = normalize(&json!({
            "five_hour":{"utilization":10.0,"resets_at":"2026-11-20T23:10:00Z"},
            "seven_day":{"utilization":32.0,"resets_at":"2026-11-23T05:00:00Z"},
            "limits":[
                {"kind":"session","percent":10,"resets_at":"2026-11-20T23:10:00Z","scope":null,"is_active":false},
                {"kind":"weekly_all","percent":32,"resets_at":"2026-11-23T05:00:00Z","scope":null,"is_active":true},
                {"kind":"weekly_scoped","group":"weekly","percent":15,"resets_at":"2026-11-23T05:00:00Z","scope":{"model":{"id":null,"display_name":"Fable"},"surface":null},"is_active":false}
            ]
        })).unwrap();
        assert_eq!(real["windows"].as_array().unwrap().len(), 3);
        assert_eq!(real["windows"][2]["label"], "Weekly · Fable");
        assert_eq!(real["windows"][2]["used_percent"], 15.0);
        let only_new = normalize(&json!({"limits":[{"kind":"session","percent":72}]})).unwrap();
        assert_eq!(only_new["windows"].as_array().unwrap().len(), 1);
    }

    #[test]
    fn remaining_and_extra_spend_have_explicit_units_and_preserve_unknowns() {
        let data = normalize(&json!({
            "five_hour":{"utilization":112},"seven_day":{"utilization":null},
            "extra_usage":{"is_enabled":false,"used_credits":1250,"monthly_limit":1000,"utilization":125}
        })).unwrap();
        assert_eq!(data["windows"][0]["remaining_percent"], 0.0);
        assert!(data["windows"][1]["remaining_percent"].is_null());
        assert_eq!(data["extra_usage"]["used_credits"], 1250.0); // Legacy contract.
        assert_eq!(
            data["extra_usage"]["spend"],
            json!({"currency":"USD","period":"monthly","used":12.5,"limit":10.0,"remaining":0.0,"over_limit":2.5,"resets_at":null})
        );
        assert_eq!(data["extra_usage"]["remaining_percent"], 0.0);
        let data = normalize(
            &json!({"extra_usage":{"is_enabled":true,"used_credits":0,"monthly_limit":null}}),
        )
        .unwrap();
        assert_eq!(data["extra_usage"]["spend"]["used"], 0.0);
        assert!(data["extra_usage"]["spend"]["remaining"].is_null());
        assert!(data["extra_usage"]["remaining_percent"].is_null());
        for bad in [json!(-1), json!("1250"), Value::Null] {
            let spend =
                extra_spend(&json!({"used_credits":bad,"monthly_limit":1000,"currency":" eur "}))
                    .unwrap();
            assert_eq!(spend.currency, "EUR");
            assert_eq!(spend.used, None);
            assert_eq!(spend.remaining, None);
        }
        assert!(extra_spend(&json!({"currency":"not money","used_credits":100})).is_none());
        assert!(extra_spend(&json!({"currency":12,"used_credits":100})).is_none());
        let zero_cap = extra_spend(&json!({"used_credits":100,"monthly_limit":0})).unwrap();
        assert_eq!(zero_cap.remaining, Some(0.0));
        assert_eq!(zero_cap.over_limit, Some(1.0));
        let available = extra_spend(&json!({"used_credits":250,"monthly_limit":1000})).unwrap();
        assert_eq!(available.remaining, Some(7.5));
        assert_eq!(available.over_limit, Some(0.0));
    }
}
