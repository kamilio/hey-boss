//! Subscription readings shared by the management API and inference limits.
use super::*;
pub(in crate::proxy) mod resets;
#[cfg(test)]
mod tests;
mod workers;
use hey_proxy::usage::{Account, AccountUsage, Accounts, Reading, Recommendation, SCHEMA_VERSION};
pub(super) use resets::reset;
use serde::{Serialize, de::DeserializeOwned};
use std::path::Path;
pub(super) use workers::recommend_workers;

fn reply<T: Serialize>(value: T) -> Response {
    ([(header::CACHE_CONTROL, "no-store")], axum::Json(value)).into_response()
}
fn failure(status: StatusCode, code: &str, message: &str) -> Response {
    (
        status,
        [(header::CACHE_CONTROL, "no-store")],
        axum::Json(json!({"error":{"code":code,"message":message}})),
    )
        .into_response()
}

pub(crate) fn configured_accounts(config: &Config, source: Option<&Path>) -> Vec<Account> {
    let mut list = Vec::new();
    if claude::is_enabled(config, source)
        && config
            .claude
            .as_ref()
            .is_none_or(|p| p.auth == crate::claude_auth::Auth::Subscription)
    {
        list.push(Account {
            provider: "claude".into(),
            id: "default".into(),
        });
    }
    if codex::is_enabled(config, source) {
        list.push(Account {
            provider: "codex".into(),
            id: "default".into(),
        });
    }
    list.extend(
        config
            .accounts
            .iter()
            .filter(|(_, a)| a.auth() == "subscription")
            .map(|(name, a)| Account {
                provider: a.implementation().into(),
                id: name.clone(),
            }),
    );
    deduplicate_accounts(&mut list, config, source);
    list
}

/// Discovery shows each credential store once. Keep explicit alias lookup intact;
/// equal quota values are not evidence that two accounts are the same.
pub(crate) fn deduplicate_accounts(
    list: &mut Vec<Account>,
    config: &Config,
    source: Option<&Path>,
) {
    let mut aliases = std::collections::HashSet::new();
    let mut stores = std::collections::HashSet::new();
    list.retain(|account| {
        if !aliases.insert((account.provider.clone(), account.id.clone())) {
            return false;
        }
        use crate::config::accounts::AccountConfig;
        let path = match (account.provider.as_str(), account.id.as_str()) {
            ("codex", "default") => config
                .codex
                .clone()
                .unwrap_or_default()
                .credentials_path(source),
            ("claude", "default") => config
                .claude
                .clone()
                .unwrap_or_default()
                .credentials_path(source),
            (provider, id) => match config.accounts.get(id) {
                Some(AccountConfig::Codex {
                    credentials_file, ..
                }) if provider == "codex" => codex::ProviderConfig {
                    credentials_file: Some(credentials_file.clone()),
                    ..Default::default()
                }
                .credentials_path(source),
                Some(AccountConfig::Claude {
                    credentials_file, ..
                }) if provider == "claude" => claude::ProviderConfig {
                    credentials_file: credentials_file.clone(),
                    ..Default::default()
                }
                .credentials_path(source),
                _ => return true,
            },
        };
        let Ok(path) = path else { return true };
        let path = std::fs::canonicalize(&path).unwrap_or(path);
        stores.insert((account.provider.clone(), path))
    });
}

pub(super) async fn accounts(State(service): State<Arc<Service>>) -> Response {
    let proxy = service.snapshot();
    if proxy.config.mode == Mode::Client {
        return relay::<Accounts>(&proxy, "/usage/v1/accounts").await;
    }
    reply(Accounts {
        schema_version: SCHEMA_VERSION,
        accounts: configured_accounts(&proxy.config, proxy.service.source.as_deref()),
    })
}

pub(crate) async fn account_usage(
    proxy: &Proxy,
    provider: &str,
    account: &str,
) -> std::result::Result<AccountUsage, (StatusCode, &'static str, &'static str)> {
    if !matches!(provider, "claude" | "codex") {
        return Err((
            StatusCode::NOT_IMPLEMENTED,
            "unsupported_provider",
            "Subscription usage is not implemented for this provider",
        ));
    }
    let selected;
    let proxy = if account != "default" {
        if !proxy
            .config
            .accounts
            .get(account)
            .is_some_and(|a| a.implementation() == provider && a.auth() == "subscription")
        {
            return Err((
                StatusCode::NOT_FOUND,
                "unknown_account",
                "Unknown subscription account",
            ));
        }
        selected = proxy.select(account).await.map_err(|error| {
            if let Some(error) = error.downcast_ref::<crate::claude_auth::RefreshError>() {
                return (error.status(), error.code(), error.message());
            }
            if let Some(error) = error.downcast_ref::<crate::codex_auth::RefreshError>() {
                return (
                    StatusCode::SERVICE_UNAVAILABLE,
                    error.code(),
                    error.message(),
                );
            }
            (
                StatusCode::SERVICE_UNAVAILABLE,
                "account_unavailable",
                "Named account is not ready",
            )
        })?;
        &selected
    } else {
        proxy
    };
    let raw = match provider {
        "claude" => claude::reading(proxy).await,
        "codex" => codex::reading(proxy).await,
        _ => unreachable!(),
    };
    let reading: Reading = serde_json::from_value(raw).map_err(|_| {
        (
            StatusCode::INTERNAL_SERVER_ERROR,
            "invalid_reading",
            "Cannot normalize subscription usage",
        )
    })?;
    let usage = AccountUsage {
        schema_version: SCHEMA_VERSION,
        account: Account {
            provider: provider.to_owned(),
            id: account.to_owned(),
        },
        reading,
    };
    Ok(usage)
}

pub(super) async fn usage(
    State(service): State<Arc<Service>>,
    axum::extract::Path((provider, account)): axum::extract::Path<(String, String)>,
) -> Response {
    if [&provider, &account].iter().any(|id| {
        id.is_empty()
            || id.len() > 128
            || !id
                .bytes()
                .all(|c| c.is_ascii_alphanumeric() || c == b'_' || c == b'-')
    }) {
        return failure(
            StatusCode::BAD_REQUEST,
            "invalid_identifier",
            "Invalid provider or account ID",
        );
    }
    let proxy = service.snapshot();
    // Dispatch on the host so a relay can query providers added by a newer host.
    if proxy.config.mode == Mode::Client {
        return relay::<AccountUsage>(&proxy, &format!("/usage/v1/{provider}/{account}")).await;
    }
    match account_usage(&proxy, &provider, &account).await {
        Ok(usage) => reply(usage),
        Err((status, code, message)) => failure(status, code, message),
    }
}

pub(crate) async fn evaluate_recommendation(proxy: &Proxy) -> Recommendation {
    let source = proxy.service.source.as_deref();
    let claude_enabled = claude::is_enabled(&proxy.config, source);
    let codex_enabled = codex::is_enabled(&proxy.config, source);
    let (claude_res, codex_res) = tokio::join!(
        async {
            if claude_enabled {
                account_usage(proxy, "claude", "default").await.ok()
            } else {
                None
            }
        },
        async {
            if codex_enabled {
                account_usage(proxy, "codex", "default").await.ok()
            } else {
                None
            }
        }
    );
    let mut usages = Vec::new();
    if let Some(u) = claude_res {
        usages.push(u);
    }
    if let Some(u) = codex_res {
        usages.push(u);
    }
    hey_proxy::usage::recommend(&usages, crate::claude_auth::now())
}

pub(super) async fn recommend(State(service): State<Arc<Service>>) -> Response {
    let proxy = service.snapshot();
    if proxy.config.mode == Mode::Client {
        return relay::<Recommendation>(&proxy, "/usage/v1/recommend").await;
    }
    reply(evaluate_recommendation(&proxy).await)
}

// Independent of inference forwarding: no retries, body inspection or request-log writes.
// Deserialize through the public schema to retain the allowlist across client relays.
pub(super) async fn relay<T: DeserializeOwned + Serialize>(proxy: &Proxy, path: &str) -> Response {
    relay_request::<T>(proxy, path, None).await
}

async fn relay_request<T: DeserializeOwned + Serialize>(
    proxy: &Proxy,
    path: &str,
    reset: Option<&hey_proxy::usage::ResetRequest>,
) -> Response {
    let result = tokio::time::timeout(Duration::from_secs(30), async {
        let source = proxy
            .config
            .api_keys
            .get(&proxy.config.default.api_key)
            .ok_or_else(|| anyhow::anyhow!("Host credential is missing"))?;
        let token = proxy
            .service
            .credentials
            .resolve(
                source,
                Duration::from_secs(proxy.config.credential_cache_seconds),
            )
            .await?;
        let mut request = proxy
            .client
            .request(
                if reset.is_some() {
                    reqwest::Method::POST
                } else {
                    reqwest::Method::GET
                },
                format!("{}{path}", proxy.config.upstream_url.trim_end_matches('/')),
            )
            .bearer_auth(token.to_str()?)
            .header("accept", "application/json");
        if let Some(reset) = reset {
            request = request.json(reset);
        }
        let mut response = request.send().await?;
        let status = response.status();
        if !status.is_success() {
            return Ok::<_, anyhow::Error>(Err(status));
        }
        let limit = if path.starts_with("/usage/v1/spend?") {
            8 * 1024 * 1024
        } else {
            1024 * 1024
        };
        let mut bytes = Vec::new();
        while let Some(chunk) = response.chunk().await? {
            anyhow::ensure!(
                bytes.len() + chunk.len() <= limit,
                "Host usage response is too large"
            );
            bytes.extend_from_slice(&chunk);
        }
        Ok(Ok(serde_json::from_slice::<T>(&bytes)?))
    })
    .await;
    match result {
        Ok(Ok(Ok(value))) => reply(value),
        Ok(Ok(Err(
            status
            @ (StatusCode::NOT_FOUND | StatusCode::NOT_IMPLEMENTED | StatusCode::BAD_REQUEST),
        ))) => failure(
            status,
            "host_usage_rejected",
            "Host does not support this usage provider, account or endpoint",
        ),
        _ => failure(
            StatusCode::BAD_GATEWAY,
            "host_usage_unavailable",
            "Host usage unavailable; check the host connection and access key",
        ),
    }
}

pub(super) async fn spend(
    State(service): State<Arc<Service>>,
    axum::extract::Query(params): axum::extract::Query<std::collections::HashMap<String, String>>,
) -> Response {
    let proxy = service.snapshot();
    if proxy.config.mode == Mode::Client {
        let query = url::form_urlencoded::Serializer::new(String::new())
            .extend_pairs(&params)
            .finish();
        return relay::<crate::spend::SpendReport>(&proxy, &format!("/usage/v1/spend?{query}"))
            .await;
    }
    let since = if let Some(raw) = params.get("since_ms") {
        match raw.parse::<i64>() {
            Ok(v)
                if v >= crate::spend::now_ms() / crate::spend::DAY_MS * crate::spend::DAY_MS
                    - 730 * crate::spend::DAY_MS
                    && v <= crate::spend::now_ms() =>
            {
                Some(v)
            }
            _ => {
                return failure(
                    StatusCode::BAD_REQUEST,
                    "invalid_window",
                    "Invalid since_ms",
                );
            }
        }
    } else if let Some(raw) = params.get("days") {
        match raw.parse::<i64>() {
            Ok(v) if (1..=730).contains(&v) => {
                Some(crate::spend::now_ms() - v * crate::spend::DAY_MS)
            }
            _ => {
                return failure(
                    StatusCode::BAD_REQUEST,
                    "invalid_window",
                    "days must be 1..730",
                );
            }
        }
    } else {
        None
    };
    let provider = params.get("provider").cloned();
    // A bounded asynchronous barrier makes freshly completed usage visible, while
    // a slow disk still returns a report with queue/health information promptly.
    if let Some(tracker) = &service.logs.spend {
        let health = tracker.health();
        if health.ready && health.queued_records > 0 {
            let _ = tokio::time::timeout(Duration::from_millis(300), tracker.flush()).await;
        }
    }
    let path = crate::spend::default_db_path(proxy.service.source.as_deref());
    let result = tokio::task::spawn_blocking(move || {
        crate::spend::generate_spend_report(&path, since, provider.as_deref())
    })
    .await;
    match result {
        Ok(Ok(mut report)) => {
            report.writer = service.logs.spend.as_ref().map(|t| t.health());
            reply(report)
        }
        _ => failure(
            StatusCode::SERVICE_UNAVAILABLE,
            "accounting_unavailable",
            "Accounting is initializing or unavailable; forwarding is unaffected",
        ),
    }
}

pub(super) fn paid() -> Response {
    failure(
        StatusCode::PAYMENT_REQUIRED,
        "subscription_required",
        "Subscription-only mode blocks paid inference. Choose a Claude or Codex subscription with included quota.",
    )
}

pub(super) async fn check(proxy: &Proxy, provider: &str, model: &str) -> Option<Response> {
    if !proxy.config.capped(model) {
        return None;
    }
    if provider == "claude"
        && proxy.config.claude.as_ref()?.auth != crate::claude_auth::Auth::Subscription
    {
        return Some(paid());
    }
    // The request already owns the selected account's token and usage cache.
    let quota = account_usage(proxy, provider, "default")
        .await
        .map_err(|_| hey_proxy::usage::SkipReason::ReadingUnavailable)
        .and_then(|usage| {
            hey_proxy::usage::included_quota(&usage, model, crate::claude_auth::now())
        });
    match quota {
        Ok(_) => None,
        Err(hey_proxy::usage::SkipReason::IncludedExhausted) => Some(failure(
            StatusCode::TOO_MANY_REQUESTS,
            "subscription_exhausted",
            &format!(
                "{provider} included quota exhausted for {model}. Wait for reset. Paid usage is blocked."
            ),
        )),
        Err(_) => Some(failure(
            StatusCode::SERVICE_UNAVAILABLE,
            "subscription_unverified",
            &format!(
                "Cannot verify included {provider} quota for {model}. Paid usage is blocked. Check hey-proxy usage."
            ),
        )),
    }
}
