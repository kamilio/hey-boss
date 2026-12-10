use super::*;

// Persist only recognized categories, never server text that might echo credentials.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub(crate) enum RefreshError {
    Unavailable { retry_at: u64 },
    RateLimited { retry_at: u64 },
    Expired,
    Invalid,
    AccountOnHold,
    Rejected,
    OutcomeUnknown,
}

impl RefreshError {
    pub fn code(self) -> &'static str {
        match self {
            Self::Unavailable { .. } => "claude_oauth_unavailable",
            Self::RateLimited { .. } => "claude_oauth_rate_limited",
            Self::Expired => "claude_login_expired",
            Self::Invalid => "claude_refresh_token_invalid",
            Self::AccountOnHold => "claude_account_on_hold",
            Self::Rejected => "claude_oauth_rejected",
            Self::OutcomeUnknown => "claude_refresh_outcome_unknown",
        }
    }

    pub fn status(self) -> reqwest::StatusCode {
        match self {
            Self::Unavailable { .. } => reqwest::StatusCode::SERVICE_UNAVAILABLE,
            Self::RateLimited { .. } => reqwest::StatusCode::TOO_MANY_REQUESTS,
            Self::AccountOnHold => reqwest::StatusCode::FORBIDDEN,
            _ => reqwest::StatusCode::UNAUTHORIZED,
        }
    }

    pub fn retry_after(self) -> Option<u64> {
        match self {
            Self::Unavailable { retry_at } | Self::RateLimited { retry_at } => {
                Some(retry_at.saturating_sub(now()))
            }
            _ => None,
        }
    }

    pub fn message(self) -> &'static str {
        match self {
            Self::Unavailable { .. } => "Claude OAuth is temporarily unavailable",
            Self::RateLimited { .. } => "Claude OAuth refresh is rate limited",
            Self::Expired => "Claude login expired; run hey-proxy claude-login for this account",
            Self::Invalid => {
                "Claude refresh token is invalid or was already used; run hey-proxy claude-login for this account"
            }
            Self::AccountOnHold => {
                "Claude account is on hold; resolve the restriction with Claude before signing in again"
            }
            Self::Rejected => {
                "Claude OAuth authorization rejected; run hey-proxy claude-login for this account"
            }
            Self::OutcomeUnknown => {
                "Claude refresh may have completed without saving its replacement token; run hey-proxy claude-login for this account"
            }
        }
    }
}

impl std::fmt::Display for RefreshError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(self.message())?;
        if let Some(seconds) = self.retry_after() {
            write!(f, "; retry in {seconds} seconds")?;
        }
        Ok(())
    }
}
impl std::error::Error for RefreshError {}

fn retry_at(headers: &reqwest::header::HeaderMap) -> u64 {
    let seconds = headers
        .get("retry-after")
        .and_then(|v| v.to_str().ok())
        .and_then(|s| {
            s.parse::<u64>().ok().or_else(|| {
                httpdate::parse_http_date(s).ok().map(|date| {
                    date.duration_since(SystemTime::now())
                        .unwrap_or_default()
                        .as_secs()
                })
            })
        })
        .or_else(|| {
            headers
                .get("retry-after-ms")?
                .to_str()
                .ok()?
                .parse::<u64>()
                .ok()
                .map(|ms| ms.div_ceil(1000))
        })
        .unwrap_or(30);
    now().saturating_add(seconds.clamp(1, 86400))
}

pub(super) async fn response_bytes(request: reqwest::RequestBuilder) -> Result<Vec<u8>> {
    let mut response = request.send().await.map_err(|error| {
        if error.is_connect() || error.is_builder() {
            RefreshError::Unavailable {
                retry_at: now() + 30,
            }
        } else {
            // The single-use token may have been consumed before a timeout/disconnect.
            RefreshError::OutcomeUnknown
        }
    })?;
    let status = response.status();
    if status == reqwest::StatusCode::TOO_MANY_REQUESTS {
        return Err(RefreshError::RateLimited {
            retry_at: retry_at(response.headers()),
        }
        .into());
    }
    if status.is_server_error() {
        return Err(RefreshError::Unavailable {
            retry_at: retry_at(response.headers()),
        }
        .into());
    }
    let unreadable = if status.is_success() {
        RefreshError::OutcomeUnknown
    } else {
        RefreshError::Rejected
    };
    let mut bytes = Vec::new();
    while let Some(chunk) = response.chunk().await.map_err(|_| unreadable)? {
        if bytes.len() + chunk.len() > MAX_BYTES as usize {
            return Err(unreadable.into());
        }
        bytes.extend_from_slice(&chunk);
    }
    if status.is_success() {
        return Ok(bytes);
    }
    let value: Value = serde_json::from_slice(&bytes).unwrap_or(Value::Null);
    let code = value["error"]
        .as_str()
        .or_else(|| value["error"]["code"].as_str());
    let description = value["error_description"].as_str();
    Err(match (code, description) {
        (_, Some("account_on_hold")) => RefreshError::AccountOnHold,
        (Some("refresh_token_expired"), _) | (_, Some("Refresh token expired")) => {
            RefreshError::Expired
        }
        (Some("invalid_grant" | "invalid_refresh_token" | "refresh_token_reused"), _) => {
            RefreshError::Invalid
        }
        _ => RefreshError::Rejected,
    }
    .into())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn retry_headers_accept_seconds_dates_and_milliseconds() {
        for (name, value, expected) in [
            ("retry-after", "120".to_owned(), 120),
            (
                "retry-after",
                httpdate::fmt_http_date(SystemTime::now() + Duration::from_secs(180)),
                180,
            ),
            ("retry-after-ms", "1501".to_owned(), 2),
            ("retry-after", "invalid".to_owned(), 30),
        ] {
            let mut headers = reqwest::header::HeaderMap::new();
            headers.insert(name, value.parse().unwrap());
            let remaining = retry_at(&headers) - now();
            assert!((expected - 1..=expected).contains(&remaining));
        }
    }
}
