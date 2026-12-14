//! Shared PoeTeamBot credentials. Only this module reads the app secrets and
//! renews installation tokens; callers never fall back to personal credentials.
use crate::{Error, Result, now_ms};
use serde::Deserialize;
use serde_json::{Value, json};
use std::{
    collections::{BTreeMap, BTreeSet},
    path::PathBuf,
    time::Duration,
};

pub const SCOPE: &str = "poeteambot:6213285";

fn error() -> Error {
    Error::Invalid("PoeTeamBot authentication failed; personal credentials were not used".into())
}
fn directory() -> Result<PathBuf> {
    Ok(dirs::data_local_dir()
        .ok_or_else(error)?
        .join("hey-gh/poeteambot"))
}
pub fn enabled() -> bool {
    directory().is_ok_and(|p| p.join("author").is_file())
}
pub fn author() -> Result<String> {
    let author = std::fs::read_to_string(directory()?.join("author")).map_err(|_| error())?;
    if author.is_empty()
        || !author
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b == b'-')
    {
        return Err(error());
    }
    Ok(author)
}
pub fn enable(author: &str) -> Result<()> {
    if author.is_empty()
        || !author
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b == b'-')
    {
        return Err(error());
    }
    let dir = directory()?;
    std::fs::create_dir_all(&dir).map_err(|_| error())?;
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(&dir, std::fs::Permissions::from_mode(0o700))
            .map_err(|_| error())?;
    }
    std::fs::write(dir.join("author"), author).map_err(|_| error())
}
async fn secret(name: &str) -> Result<Vec<u8>> {
    let output = tokio::time::timeout(
        Duration::from_secs(20),
        tokio::process::Command::new("hey-boss")
            .args(["secrets", "get", name, "--stdout"])
            .kill_on_drop(true)
            .output(),
    )
    .await
    .map_err(|_| error())?
    .map_err(|_| error())?;
    if !output.status.success() || output.stdout.len() > 64 * 1024 {
        return Err(error());
    }
    Ok(output.stdout)
}
#[derive(Deserialize)]
struct Config {
    app_id: u64,
    client_id: String,
    installation_ids: BTreeMap<String, u64>,
}
async fn config() -> Result<Config> {
    let config: Config =
        serde_json::from_slice(&secret("github/poeteambot/config").await?).map_err(|_| error())?;
    if config.app_id != 6213285 || config.installation_ids.is_empty() {
        return Err(error());
    }
    Ok(config)
}
pub async fn owners() -> Result<Vec<String>> {
    Ok(config().await?.installation_ids.into_keys().collect())
}

/// Determine the installation from the actual request, never from a global token.
/// A request spanning installations must be split by its caller.
pub fn owner(target: &str, body: &Value) -> Result<String> {
    let url = url::Url::parse(target)
        .or_else(|_| {
            url::Url::parse(&format!(
                "https://api.github.com/{}",
                target.trim_start_matches('/')
            ))
        })
        .map_err(|_| error())?;
    if url.scheme() != "https"
        || url.host_str() != Some("api.github.com")
        || !url.username().is_empty()
        || url.password().is_some()
    {
        return Err(error());
    }
    let mut owners = BTreeSet::new();
    let parts: Vec<_> = url.path().trim_matches('/').split('/').collect();
    if matches!(parts.first(), Some(&"repos" | &"orgs")) {
        if let Some(owner) = parts.get(1) {
            owners.insert(owner.to_ascii_lowercase());
        }
    }
    fn search(text: &str, owners: &mut BTreeSet<String>) {
        for word in text.split_whitespace() {
            if let Some(value) = word
                .strip_prefix("repo:")
                .or_else(|| word.strip_prefix("org:"))
            {
                owners.insert(value.split('/').next().unwrap_or("").to_ascii_lowercase());
            }
        }
    }
    for (_, value) in url.query_pairs().filter(|(name, _)| name == "q") {
        search(&value, &mut owners);
    }
    if parts == ["graphql"] {
        use graphql_parser::query::{
            Definition, OperationDefinition, Selection, SelectionSet, Value as G,
        };
        let variables = &body["variables"];
        fn visit(set: &SelectionSet<'_, String>, variables: &Value, owners: &mut BTreeSet<String>) {
            for selection in &set.items {
                match selection {
                    Selection::Field(field) => {
                        for (key, value) in &field.arguments {
                            let text = match value {
                                G::String(s) => Some(s.as_str()),
                                G::Variable(v) => variables[v].as_str(),
                                _ => None,
                            };
                            if let Some(text) = text {
                                if (field.name == "repository" && key == "owner")
                                    || (field.name == "organization" && key == "login")
                                {
                                    owners.insert(text.to_ascii_lowercase());
                                }
                                if field.name == "search" && key == "query" {
                                    search(text, owners);
                                }
                            }
                        }
                        visit(&field.selection_set, variables, owners);
                    }
                    Selection::InlineFragment(f) => visit(&f.selection_set, variables, owners),
                    Selection::FragmentSpread(_) => (),
                }
            }
        }
        let query = body["query"].as_str().ok_or_else(error)?;
        let document = graphql_parser::parse_query::<String>(query).map_err(|_| error())?;
        for definition in &document.definitions {
            let set = match definition {
                Definition::Fragment(f) => &f.selection_set,
                Definition::Operation(OperationDefinition::SelectionSet(s)) => s,
                Definition::Operation(OperationDefinition::Query(q)) => &q.selection_set,
                Definition::Operation(OperationDefinition::Mutation(q)) => &q.selection_set,
                Definition::Operation(OperationDefinition::Subscription(q)) => &q.selection_set,
            };
            visit(set, variables, &mut owners);
        }
    }
    match owners.len() {
        0 if matches!(
            parts.first(),
            Some(&"users" | &"user" | &"rate_limit" | &"advisories")
        ) =>
        {
            Ok("poe-internal".into())
        }
        0 if parts == ["graphql"]
            && body["query"]
                .as_str()
                .is_some_and(|q| q.contains("user(") || q.contains("rateLimit")) =>
        {
            Ok("poe-internal".into())
        }
        1 => Ok(owners.into_iter().next().unwrap()),
        _ => Err(Error::Invalid(
            "PoeTeamBot requires a request scoped to one installation owner".into(),
        )),
    }
}

pub async fn request_token(target: &str, body: &Value) -> Result<String> {
    token(&owner(target, body)?).await
}

pub async fn token(owner: &str) -> Result<String> {
    let config = config().await?;
    let installation = *config
        .installation_ids
        .get(&owner.to_ascii_lowercase())
        .ok_or_else(|| {
            Error::Invalid(format!(
                "PoeTeamBot has no installation for {owner}; personal credentials were not used"
            ))
        })?;
    let dir = directory()?;
    std::fs::create_dir_all(&dir).map_err(|_| error())?;
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(&dir, std::fs::Permissions::from_mode(0o700))
            .map_err(|_| error())?;
    }
    // Lock a stable file across CLI processes; token replacement stays atomic.
    let lock_path = dir.join(format!("{installation}.lock"));
    let mut options = std::fs::OpenOptions::new();
    options.create(true).read(true).write(true).truncate(false);
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        options.mode(0o600).custom_flags(libc::O_NOFOLLOW);
    }
    let lock = options.open(lock_path).map_err(|_| error())?;
    let deadline = tokio::time::Instant::now() + Duration::from_secs(30);
    loop {
        match lock.try_lock() {
            Ok(()) => break,
            Err(std::fs::TryLockError::WouldBlock) if tokio::time::Instant::now() < deadline => {
                tokio::time::sleep(Duration::from_millis(25)).await
            }
            Err(_) => return Err(error()),
        }
    }
    let path = dir.join(format!("{installation}.json"));
    if let Ok(metadata) = std::fs::symlink_metadata(&path) {
        if !metadata.is_file() || metadata.len() > 64 * 1024 {
            return Err(error());
        }
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            if metadata.permissions().mode() & 0o077 != 0 {
                return Err(error());
            }
        }
    }
    if let Ok(bytes) = std::fs::read(&path) {
        if let Ok(value) = serde_json::from_slice::<Value>(&bytes) {
            if value["client_id"] == config.client_id {
                if let Some(token) = fresh_token(&value) {
                    drop(lock);
                    return Ok(token.to_owned());
                }
            }
        }
    }
    let key = secret("github/poeteambot/private-key").await?;
    let key = jsonwebtoken::EncodingKey::from_rsa_pem(&key).map_err(|_| error())?;
    let now = now_ms() / 1000;
    let jwt = jsonwebtoken::encode(
        &jsonwebtoken::Header::new(jsonwebtoken::Algorithm::RS256),
        &json!({"iss":config.app_id.to_string(),"iat":now.saturating_sub(60),"exp":now+540}),
        &key,
    )
    .map_err(|_| error())?;
    let http = reqwest::Client::builder()
        .user_agent("hey-gh/PoeTeamBot")
        .timeout(Duration::from_secs(30))
        .redirect(reqwest::redirect::Policy::none())
        .build()
        .map_err(|_| error())?;
    let mut response = http
        .post(format!(
            "https://api.github.com/app/installations/{installation}/access_tokens"
        ))
        .bearer_auth(jwt)
        .json(&json!({}))
        .send()
        .await
        .map_err(|_| error())?;
    if !response.status().is_success() {
        return Err(Error::Invalid(format!(
            "PoeTeamBot token exchange failed (HTTP {}); personal credentials were not used",
            response.status().as_u16()
        )));
    }
    let mut bytes = Vec::new();
    while let Some(chunk) = response.chunk().await.map_err(|_| error())? {
        if bytes.len() + chunk.len() > 64 * 1024 {
            return Err(error());
        }
        bytes.extend_from_slice(&chunk);
    }
    let mut value: Value = serde_json::from_slice(&bytes).map_err(|_| error())?;
    let token = fresh_token(&value).ok_or_else(error)?.to_owned();
    value["client_id"] = config.client_id.into();
    let mut file = tempfile::NamedTempFile::new_in(&dir).map_err(|_| error())?;
    serde_json::to_writer(file.as_file_mut(), &value).map_err(|_| error())?;
    file.persist(path).map_err(|_| error())?;
    drop(lock);
    Ok(token)
}
fn fresh_token(value: &Value) -> Option<&str> {
    let expiry = chrono::DateTime::parse_from_rfc3339(value["expires_at"].as_str()?)
        .ok()?
        .timestamp_millis();
    if expiry <= now_ms() as i64 + 120_000 {
        return None;
    }
    value["token"]
        .as_str()
        .filter(|s| super::valid_cli_token(s))
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn installation_routing_uses_request_scope() {
        assert_eq!(
            owner("/repos/quora-internal/ans/contents/x", &Value::Null).unwrap(),
            "quora-internal"
        );
        assert_eq!(
            owner(
                "/search/issues?q=repo%3Apoe-internal%2Fpoe+is%3Apr",
                &Value::Null
            )
            .unwrap(),
            "poe-internal"
        );
        assert_eq!(owner("/graphql", &json!({"query":"query($o:String!){repository(owner:$o,name:\"poe\"){id}}","variables":{"o":"poe-internal"}})).unwrap(),"poe-internal");
        assert!(owner("/graphql", &json!({"query":"{a:repository(owner:\"quora\",name:\"a\"){id} b:repository(owner:\"poe-internal\",name:\"b\"){id}}"})).is_err());
        assert!(owner("https://evil.test/repos/quora/poe-ios", &Value::Null).is_err());
        assert!(owner("/search/issues?q=is%3Apr", &Value::Null).is_err());
    }
    #[test]
    fn tokens_renew_before_expiry_and_reject_invalid_values() {
        assert!(
            fresh_token(&json!({"token":"secret","expires_at":"2000-01-01T00:00:00Z"})).is_none()
        );
        assert!(
            fresh_token(&json!({"token":"bad\ntoken","expires_at":"2099-01-01T00:00:00Z"}))
                .is_none()
        );
        assert_eq!(
            fresh_token(&json!({"token":"synthetic","expires_at":"2099-01-01T00:00:00Z"})),
            Some("synthetic")
        );
    }
}
