//! Proxy-owned Claude OAuth credentials. Never reads or writes Claude Code's login.
mod cache;
mod refresh;
pub(crate) use refresh::RefreshError;
pub(crate) mod wif;
use aes_gcm_siv::{
    Aes256GcmSiv, KeyInit, Nonce,
    aead::{Aead, Payload},
};
use anyhow::{Context, Result, bail, ensure};
use base64::{
    Engine,
    engine::general_purpose::{STANDARD, URL_SAFE_NO_PAD},
};
use rand::TryRngCore;
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use sha2::{Digest, Sha256};
use std::{
    fs,
    io::{Read, Write},
    path::{Path, PathBuf},
    sync::Arc,
    time::{Duration, Instant, SystemTime, UNIX_EPOCH},
};
use tokio::sync::Mutex;

const CLIENT_ID: &str = "9d1c250a-e61b-44d9-88ed-5944d1962f5e";
const TOKEN_URL: &str = "https://platform.claude.com/v1/oauth/token";
const CONSOLE_CLIENT_ID: &str = "41077d10-94b8-4194-be48-d251e9eb21b4";
const CONSOLE_TOKEN_URL: &str = "https://api.anthropic.com/v1/oauth/token";
const REDIRECT: &str = "http://localhost:54545/callback";
const SCOPES: &str =
    "user:profile user:inference user:sessions:claude_code user:mcp_servers user:file_upload";
const AAD: &[u8] = b"hey-proxy Claude OAuth v1";
const MAX_BYTES: u64 = 1024 * 1024;

#[derive(Clone, Copy, Default, PartialEq, Eq, Deserialize, Serialize)]
#[serde(rename_all = "lowercase")]
pub(crate) enum Auth {
    #[default]
    Subscription,
    Console,
    Wif,
}
impl Auth {
    fn client_id(self) -> &'static str {
        match self {
            Self::Subscription => CLIENT_ID,
            Self::Console | Self::Wif => CONSOLE_CLIENT_ID,
        }
    }
    fn token_url(self) -> &'static str {
        match self {
            Self::Subscription => TOKEN_URL,
            Self::Console | Self::Wif => CONSOLE_TOKEN_URL,
        }
    }
}

#[derive(Clone, Serialize, Deserialize)]
pub(crate) struct Tokens {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub workspace_id: Option<String>,
    pub access_token: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub account_id: Option<String>,
    refresh_token: String,
    expires_at: u64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    refresh_expires_at: Option<u64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    refresh_error: Option<RefreshError>,
}

pub(crate) fn now() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_secs()
}
fn random<const N: usize>() -> Result<[u8; N]> {
    let mut bytes = [0; N];
    rand::rngs::OsRng
        .try_fill_bytes(&mut bytes)
        .map_err(|_| anyhow::anyhow!("Cannot generate OAuth randomness"))?;
    Ok(bytes)
}

fn private_open(path: &Path, create: bool) -> Result<fs::File> {
    let mut options = fs::OpenOptions::new();
    options
        .read(true)
        .write(create)
        .create(create)
        .truncate(false);
    #[cfg(unix)]
    {
        use std::os::unix::fs::{OpenOptionsExt, PermissionsExt};
        options.mode(0o600).custom_flags(libc::O_NOFOLLOW);
        let file = options
            .open(path)
            .context("Cannot open private Claude credential file; run hey-proxy claude-login")?;
        ensure!(
            file.metadata()?.is_file() && file.metadata()?.permissions().mode() & 0o077 == 0,
            "Claude credential files must be regular files with private permissions (chmod 600)"
        );
        Ok(file)
    }
    #[cfg(not(unix))]
    {
        Ok(options.open(path)?)
    }
}
fn atomic_write(path: &Path, bytes: &[u8]) -> Result<()> {
    let parent = path
        .parent()
        .context("Claude credentials require a parent directory")?;
    let mut file = tempfile::NamedTempFile::new_in(parent)?;
    file.write_all(bytes)?;
    file.as_file().sync_all()?;
    file.persist(path)
        .map_err(|_| anyhow::anyhow!("Cannot save Claude credentials"))?;
    #[cfg(unix)]
    fs::File::open(parent)?.sync_all()?;
    Ok(())
}
fn key(path: &Path, create: bool) -> Result<[u8; 32]> {
    let key_path = path.with_extension("key");
    if create && !key_path.exists() {
        let mut file = tempfile::NamedTempFile::new_in(path.parent().unwrap())?;
        file.write_all(&random::<32>()?)?;
        file.as_file().sync_all()?;
        if let Err(error) = file.persist_noclobber(&key_path) {
            ensure!(
                error.error.kind() == std::io::ErrorKind::AlreadyExists,
                "Cannot save Claude credential key"
            );
        }
        #[cfg(unix)]
        fs::File::open(path.parent().unwrap())?.sync_all()?;
    }
    let mut file = private_open(&key_path, false)?;
    ensure!(
        file.metadata()?.len() == 32,
        "Invalid Claude credential encryption key"
    );
    let mut bytes = [0; 32];
    file.read_exact(&mut bytes)?;
    Ok(bytes)
}
fn load(path: &Path) -> Result<Tokens> {
    let mut data = Vec::new();
    private_open(path, false)?
        .take(MAX_BYTES + 1)
        .read_to_end(&mut data)?;
    ensure!(
        data.len() as u64 <= MAX_BYTES,
        "Claude credential file is too large"
    );
    let envelope: Value = serde_json::from_slice(&data)
        .map_err(|_| anyhow::anyhow!("Invalid Claude credential file"))?;
    let encoded = envelope["encrypted"]
        .as_str()
        .and_then(|s| s.strip_prefix("v1:"))
        .context("Invalid Claude credential envelope")?;
    let bytes = STANDARD
        .decode(encoded)
        .ok()
        .filter(|b| b.len() >= 28)
        .context("Invalid Claude credential encoding")?;
    let cipher = Aes256GcmSiv::new((&key(path, false)?).into());
    let plaintext = cipher
        .decrypt(
            Nonce::from_slice(&bytes[..12]),
            Payload {
                msg: &bytes[12..],
                aad: AAD,
            },
        )
        .map_err(|_| {
            anyhow::anyhow!("Cannot decrypt Claude credentials; restore the matching key file")
        })?;
    let tokens: Tokens = serde_json::from_slice(&plaintext)
        .map_err(|_| anyhow::anyhow!("Invalid Claude credentials"))?;
    ensure!(
        is_oauth_token(&tokens.access_token) && !tokens.refresh_token.is_empty(),
        "Invalid Claude OAuth tokens; run hey-proxy claude-login"
    );
    Ok(tokens)
}
pub(crate) fn save(path: &Path, tokens: &Tokens) -> Result<()> {
    let cipher = Aes256GcmSiv::new((&key(path, true)?).into());
    let nonce = random::<12>()?;
    let encrypted = cipher
        .encrypt(
            Nonce::from_slice(&nonce),
            Payload {
                msg: &serde_json::to_vec(tokens)?,
                aad: AAD,
            },
        )
        .map_err(|_| anyhow::anyhow!("Cannot encrypt Claude credentials"))?;
    let mut bytes = nonce.to_vec();
    bytes.extend(encrypted);
    atomic_write(
        path,
        &serde_json::to_vec(&json!({"encrypted":format!("v1:{}", STANDARD.encode(bytes))}))?,
    )
}
pub(crate) fn is_oauth_token(token: &str) -> bool {
    token.starts_with("sk-ant-oat")
        && reqwest::header::HeaderValue::from_str(&format!("Bearer {token}")).is_ok()
}

async fn lock(path: &Path) -> Result<fs::File> {
    let path = path.with_extension("lock");
    let file = tokio::task::spawn_blocking(move || private_open(&path, true)).await??;
    let deadline = Instant::now() + Duration::from_secs(40);
    loop {
        match fs2::FileExt::try_lock_exclusive(&file) {
            Ok(()) => return Ok(file),
            Err(e) if e.kind() == std::io::ErrorKind::WouldBlock && Instant::now() < deadline => {
                tokio::time::sleep(Duration::from_millis(50)).await;
            }
            Err(_) => bail!("Claude credential refresh is busy; retry shortly"),
        }
    }
}

async fn exchange(
    client: &reqwest::Client,
    endpoint: &str,
    body: Value,
    previous: Option<&Tokens>,
) -> Result<Tokens> {
    let console = body["client_id"] == CONSOLE_CLIENT_ID;
    let request = client
        .post(endpoint)
        .timeout(Duration::from_secs(30))
        .header("accept", "application/json");
    // Console authorization uses form encoding; refresh uses JSON and the OAuth beta.
    let request = if console && body["grant_type"] == "authorization_code" {
        request.form(&body)
    } else if console {
        request
            .header("anthropic-beta", "oauth-2025-04-20")
            .json(&body)
    } else {
        request.json(&body)
    };
    let bytes = refresh::response_bytes(request).await?;
    let value: Value = serde_json::from_slice(&bytes)
        .map_err(|_| anyhow::anyhow!("Invalid Claude OAuth response"))?;
    let access = value["access_token"]
        .as_str()
        .filter(|s| is_oauth_token(s))
        .context("Claude OAuth did not return an access token")?;
    let refresh = value["refresh_token"]
        .as_str()
        .filter(|s| !s.is_empty())
        .or_else(|| previous.map(|p| p.refresh_token.as_str()))
        .context("Claude OAuth did not return a refresh token")?;
    let expires = value["expires_in"]
        .as_u64()
        .filter(|n| *n > 0 && *n <= 366 * 86400)
        .context("Invalid Claude OAuth token lifetime")?;
    let workspace_id = value
        .pointer("/workspace/id")
        .and_then(Value::as_str)
        .map(str::to_owned)
        .or_else(|| previous.and_then(|p| p.workspace_id.clone()));
    let account_id = value
        .pointer("/organization/uuid")
        .and_then(Value::as_str)
        .map(str::to_owned)
        .or_else(|| previous.and_then(|p| p.account_id.clone()));
    if console {
        ensure!(
            workspace_id.as_deref().is_some_and(|id| !id.is_empty())
                && account_id.as_deref().is_some_and(|id| !id.is_empty()),
            "Console OAuth did not return a workspace and organization binding"
        );
        if let Some(previous) = previous {
            ensure!(
                previous.workspace_id == workspace_id && previous.account_id == account_id,
                "Console OAuth workspace or organization changed; sign in again"
            );
        }
    }
    Ok(Tokens {
        workspace_id: if console { workspace_id } else { None },
        account_id,
        access_token: access.into(),
        refresh_token: refresh.into(),
        expires_at: now().saturating_add(expires),
        refresh_expires_at: value["refresh_token_expires_in"]
            .as_u64()
            .or_else(|| value["refresh_token_expires_in"].as_str()?.parse().ok())
            .filter(|seconds| *seconds <= 366 * 86400)
            .map(|seconds| now().saturating_add(seconds))
            .or_else(|| previous.and_then(|p| p.refresh_expires_at)),
        refresh_error: None,
    })
}

#[derive(Default, Clone)]
pub(crate) struct TokenManager {
    // One refresh owner per process, plus a file lock shared by other proxy processes.
    refreshing: Arc<Mutex<()>>,
    cache: Arc<cache::Cache>,
}
impl TokenManager {
    pub async fn token(&self, path: &Path, client: &reqwest::Client) -> Result<String> {
        self.obtain(path, client, None, None).await
    }
    pub async fn rejected(
        &self,
        path: &Path,
        client: &reqwest::Client,
        token: String,
    ) -> Result<String> {
        self.obtain(path, client, Some(token), None).await
    }
    async fn obtain(
        &self,
        path: &Path,
        client: &reqwest::Client,
        rejected: Option<String>,
        endpoint: Option<&str>,
    ) -> Result<String> {
        if let Some(cached) = self.cache.get(path, rejected.as_deref()) {
            return cached;
        }
        let path = path.to_owned();
        let client = client.clone();
        let endpoint = endpoint.map(str::to_owned);
        let refreshing = self.refreshing.clone();
        let cache = self.cache.clone();
        // Finish rotating-token exchanges and durable saves even if the caller
        // disconnects. Cold file reads and encryption never run on Tokio workers.
        tokio::spawn(async move {
            let _gate = refreshing.lock().await;
            if let Some(cached) = cache.get(&path, rejected.as_deref()) { return cached; }
            let disk_path = path.clone();
            let tokens = match tokio::task::spawn_blocking(move || load(&disk_path)).await? {
                Ok(tokens) => tokens,
                Err(error) => { cache.failure(path, &error); return Err(error); }
            };
            let usable = |t: &Tokens| t.refresh_error.is_none() && t.expires_at > now().saturating_add(60)
                && rejected.as_ref().is_none_or(|r| r != &t.access_token);
            if usable(&tokens) { cache.store(path, &tokens); return Ok(tokens.access_token); }
            let _lock = lock(&path).await?;
            let disk_path = path.clone();
            let mut tokens = tokio::task::spawn_blocking(move || load(&disk_path)).await??;
            if usable(&tokens) { cache.store(path, &tokens); return Ok(tokens.access_token); }
            if let Some(error) = tokens.refresh_error {
                if error.retry_after() != Some(0) {
                    cache.store(path, &tokens);
                    return Err(error.into());
                }
            }
            if tokens.refresh_expires_at.is_some_and(|expires| expires <= now()) {
                return Err(RefreshError::Expired.into());
            }
            if !crate::oauth_refresh::ready().await {
                return Err(RefreshError::Unavailable { retry_at: now() + 30 }.into());
            }
            // Save before sending: a process exit or lost response must not replay
            // a single-use refresh token. A successful login replaces this state.
            tokens.refresh_error = Some(RefreshError::OutcomeUnknown);
            let (save_path, save_tokens) = (path.clone(), tokens.clone());
            tokio::task::spawn_blocking(move || save(&save_path, &save_tokens)).await??;
            let auth = if tokens.workspace_id.is_some() { Auth::Console } else { Auth::Subscription };
            let endpoint = endpoint.as_deref().unwrap_or(auth.token_url());
            let body = json!({"grant_type":"refresh_token","refresh_token":tokens.refresh_token,"client_id":auth.client_id()});
            let fresh = match exchange(&client, endpoint, body, Some(&tokens)).await {
                Ok(fresh) => fresh,
                Err(error) => {
                    let error = error.downcast_ref::<RefreshError>().copied()
                        .unwrap_or(RefreshError::OutcomeUnknown);
                    tokens.refresh_error = Some(error);
                    let (save_path, save_tokens) = (path.clone(), tokens.clone());
                    tokio::task::spawn_blocking(move || save(&save_path, &save_tokens)).await??;
                    cache.store(path, &tokens);
                    return Err(error.into());
                }
            };
            let (save_path, save_tokens) = (path.clone(), fresh.clone());
            tokio::task::spawn_blocking(move || save(&save_path, &save_tokens)).await??;
            cache.store(path, &fresh);
            Ok(fresh.access_token)
        }).await.map_err(|_| anyhow::anyhow!("Claude credential operation failed"))?
    }
}

fn authorization_url(state: &str, verifier: &str, workspace: Option<&str>) -> Result<url::Url> {
    let auth = if workspace.is_some() {
        Auth::Console
    } else {
        Auth::Subscription
    };
    let mut url = url::Url::parse(if workspace.is_some() {
        "https://platform.claude.com/oauth/authorize"
    } else {
        "https://claude.ai/oauth/authorize"
    })?;
    let challenge = URL_SAFE_NO_PAD.encode(Sha256::digest(verifier.as_bytes()));
    url.query_pairs_mut().extend_pairs([
        ("client_id", auth.client_id()),
        ("response_type", "code"),
        ("redirect_uri", REDIRECT),
        (
            "scope",
            if workspace.is_some() {
                "user:profile user:inference user:developer"
            } else {
                SCOPES
            },
        ),
        ("code_challenge", &challenge),
        ("code_challenge_method", "S256"),
        ("state", state),
    ]);
    if let Some(workspace) = workspace {
        url.query_pairs_mut().append_pair("workspace_id", workspace);
    } else {
        url.query_pairs_mut().append_pair("code", "true");
    }
    Ok(url)
}

#[derive(Deserialize)]
struct Callback {
    state: Option<String>,
    code: Option<String>,
    error: Option<String>,
}
struct CallbackState {
    state: String,
    sender: Mutex<Option<tokio::sync::oneshot::Sender<Result<String>>>>,
}
async fn callback(
    axum::extract::State(state): axum::extract::State<Arc<CallbackState>>,
    axum::extract::Query(query): axum::extract::Query<Callback>,
) -> (axum::http::StatusCode, &'static str) {
    use axum::http::StatusCode;
    if query.state.as_deref() != Some(&state.state) {
        return (
            StatusCode::BAD_REQUEST,
            "OAuth state mismatch. Return to the authorization page.",
        );
    }
    let result = if query.error.is_some() {
        Err(anyhow::anyhow!("Claude sign-in was declined"))
    } else if let Some(code) = query.code.filter(|c| !c.is_empty()) {
        Ok(code)
    } else {
        return (StatusCode::BAD_REQUEST, "Missing authorization code.");
    };
    if let Some(sender) = state.sender.lock().await.take() {
        let _ = sender.send(result);
    }
    (
        StatusCode::OK,
        "Authorization received. Return to your terminal to check that sign-in completed. You can close this tab.",
    )
}

pub(crate) async fn login(
    config: &crate::config::Config,
    config_path: &Path,
    no_browser: bool,
) -> Result<()> {
    let provider = config.claude.clone().unwrap_or_default();
    ensure!(
        provider.auth != Auth::Wif,
        "WIF uses the workload identity source; browser login is not required"
    );
    ensure!(
        config.mode != crate::config::Mode::Client,
        "Sign in on the proxy host, not a client relay"
    );
    let path = provider.credentials_path(Some(config_path))?;
    crate::config::accounts::owned_store(&path)?;
    fs::create_dir_all(path.parent().context("Invalid Claude credential path")?)?;
    let listener = tokio::net::TcpListener::bind("127.0.0.1:54545")
        .await
        .context("Cannot bind Claude OAuth callback on port 54545")?;
    let state = URL_SAFE_NO_PAD.encode(random::<32>()?);
    let verifier = URL_SAFE_NO_PAD.encode(random::<32>()?);
    let url = authorization_url(&state, &verifier, provider.workspace_id.as_deref())?;
    let (sender, receiver) = tokio::sync::oneshot::channel();
    let app = axum::Router::new()
        .route("/callback", axum::routing::get(callback))
        .with_state(Arc::new(CallbackState {
            state: state.clone(),
            sender: Mutex::new(Some(sender)),
        }));
    let server = tokio::spawn(async move { axum::serve(listener, app).await });
    println!(
        "Sign in to Claude for hey-proxy:\n{url}\nWaiting up to five minutes for browser authorization…"
    );
    if !no_browser {
        #[cfg(target_os = "macos")]
        let command = "open";
        #[cfg(not(target_os = "macos"))]
        let command = "xdg-open";
        let _ = std::process::Command::new(command)
            .arg(url.as_str())
            .stdout(std::process::Stdio::null())
            .stderr(std::process::Stdio::null())
            .spawn();
    }
    let result = tokio::time::timeout(Duration::from_secs(300), receiver).await;
    server.abort();
    let code = result
        .context("Claude sign-in timed out; run hey-proxy claude-login again")?
        .context("Claude sign-in callback closed")??;
    let _lock = lock(&path).await?;
    let client = crate::proxy::build_client(config)?;
    let tokens = exchange(&client, provider.auth.token_url(), json!({"grant_type":"authorization_code","code":code,"redirect_uri":REDIRECT,"client_id":provider.auth.client_id(),"code_verifier":verifier,"state":state}), None).await?;
    ensure!(
        tokens.workspace_id == provider.workspace_id,
        "Console signed in to a different workspace; credentials were not saved"
    );
    crate::config::accounts::owned_store(&path)?;
    save(&path, &tokens)?;
    if let Some(expires) = tokens.refresh_expires_at {
        println!(
            "Sign-in ends: {}. Sign in again before this date.",
            httpdate::fmt_http_date(UNIX_EPOCH + Duration::from_secs(expires))
        );
    }
    if let Some(workspace) = &tokens.workspace_id {
        println!(
            "Claude Console workspace {workspace} connected. hey-proxy owns and refreshes these credentials."
        );
    } else {
        println!("Claude subscription connected. hey-proxy owns and refreshes these credentials.");
    }
    if config.claude.is_none() {
        println!("Enable it in your proxy config: \"providers\": {{\"claude\": {{}}}}");
    }
    Ok(())
}

#[cfg(test)]
pub(crate) mod tests;

/// Resolve a provider-reported organization identity, never a user-supplied alias.
/// Old encrypted stores are upgraded locally without touching the Claude CLI.
pub(crate) async fn account_identity(
    path: &Path,
    client: &reqwest::Client,
    endpoint: &str,
    token: &str,
    workspace: Option<&str>,
) -> Result<String> {
    let disk = path.to_owned();
    let stored = tokio::task::spawn_blocking(move || load(&disk)).await??;
    ensure!(
        stored.access_token == token,
        "Account credentials changed; retry selection"
    );
    ensure!(
        stored.workspace_id.as_deref() == workspace,
        "Claude credential workspace does not match the configured account; sign in again"
    );
    if let Some(workspace) = workspace {
        let org = stored
            .account_id
            .filter(|id| !id.is_empty())
            .context("Console organization identity unavailable; sign in again")?;
        return Ok(format!("console:{org}:{workspace}"));
    }
    if let Some(id) = stored.account_id.filter(|id| !id.is_empty()) {
        return Ok(id);
    }
    let mut response = client
        .get(format!(
            "{}/api/oauth/profile",
            endpoint.trim_end_matches('/')
        ))
        .bearer_auth(token)
        .header("anthropic-beta", "oauth-2025-04-20")
        .timeout(Duration::from_secs(20))
        .send()
        .await
        .map_err(|_| anyhow::anyhow!("Cannot verify Claude account identity"))?;
    ensure!(
        response.status().is_success(),
        "Cannot verify Claude account identity"
    );
    let mut bytes = Vec::new();
    while let Some(chunk) = response
        .chunk()
        .await
        .map_err(|_| anyhow::anyhow!("Cannot read Claude identity"))?
    {
        ensure!(
            bytes.len() + chunk.len() <= MAX_BYTES as usize,
            "Claude identity response too large"
        );
        bytes.extend_from_slice(&chunk);
    }
    let value: Value = serde_json::from_slice(&bytes)
        .map_err(|_| anyhow::anyhow!("Invalid Claude identity response"))?;
    let id = value
        .pointer("/organization/uuid")
        .and_then(Value::as_str)
        .filter(|id| !id.is_empty() && id.len() <= 256)
        .context("Claude organization identity unavailable")?
        .to_owned();
    let _lock = lock(path).await?;
    let disk = path.to_owned();
    let expected = token.to_owned();
    let identity = id.clone();
    tokio::task::spawn_blocking(move || {
        let mut current = load(&disk)?;
        ensure!(
            current.access_token == expected,
            "Account credentials changed; retry selection"
        );
        current.account_id = Some(identity);
        save(&disk, &current)
    })
    .await??;
    Ok(id)
}
