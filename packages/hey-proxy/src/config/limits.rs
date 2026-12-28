use super::*;
use serde_json::json;

#[derive(clap::Args)]
pub(crate) struct Limits {
    /// Stop these models when their subscription quota runs out (comma-separated or '*').
    #[arg(long, value_delimiter = ',', conflicts_with = "uncap")]
    cap: Vec<String>,
    /// Remove the subscription cap.
    #[arg(long)]
    uncap: bool,
    /// Disable a named provider.
    #[arg(long, conflicts_with = "enable")]
    disable: Option<String>,
    /// Re-enable a named provider.
    #[arg(long)]
    enable: Option<String>,
}

pub(super) fn models<'de, D: serde::Deserializer<'de>>(d: D) -> Result<Vec<String>, D::Error> {
    #[derive(Deserialize)]
    #[serde(untagged)]
    enum Models {
        One(String),
        Many(Vec<String>),
    }
    Ok(match Models::deserialize(d)? {
        Models::One(s) => vec![s],
        Models::Many(v) => v,
    })
}

impl Config {
    pub(crate) fn capped(&self, model: &str) -> bool {
        self.subscription_only
            .iter()
            .any(|m| m == "*" || m == model || Some(m.as_str()) == model.strip_prefix("openai/"))
    }

    pub(crate) fn warn_limits(&self) {
        if self.subscription_only.is_empty() {
            return;
        }
        let book = &crate::proxy::logs::pricing::PRICES;
        let unknown: Vec<_> = self
            .subscription_only
            .iter()
            .filter(|m| {
                let m = m.as_str();
                !(m == "*"
                    || ["prices", "claude_prices", "aliases"]
                        .iter()
                        .any(|key| book[*key].get(m).is_some())
                    || self.fallbacks.contains_key(m)
                    || self.fallbacks.values().flatten().any(|target| target == m)
                    || self
                        .model_registry
                        .as_ref()
                        .is_some_and(|r| r.models.contains_key(m))
                    || self.routes.iter().any(|r| {
                        r.model == m || r.legs.iter().any(|l| l.model.as_deref() == Some(m))
                    })
                    || self.accounts.values().any(|a| {
                        a.model_list()
                            .is_some_and(|(list, _)| list.iter().any(|s| s == m))
                    })
                    || self
                        .aliases
                        .iter()
                        .chain(self.overrides.values().flat_map(|a| a.values()))
                        .any(|a| {
                            a.from == m
                                || a.to.as_deref() == Some(m)
                                || a.reasoning_routes.values().any(|r| r.to == m)
                        }))
            })
            .cloned()
            .collect();
        if unknown.is_empty() {
            return;
        }
        let message = format!(
            "Unknown subscription_only model(s): {}. Check spelling. Only exact matches are protected.",
            unknown.join(", ")
        );
        eprintln!("{message}");
        std::thread::spawn(move || {
            let bin = if Path::new("/opt/homebrew/bin/hey-boss").exists() {
                "/opt/homebrew/bin/hey-boss"
            } else {
                "hey-boss"
            };
            if !std::process::Command::new(bin)
                .args([
                    "notif",
                    "alert",
                    "--title",
                    "hey-proxy config",
                    "--severity",
                    "warning",
                    &message,
                ])
                .status()
                .is_ok_and(|s| s.success())
            {
                eprintln!("Could not send hey-proxy config notification");
            }
        });
    }
}

impl Limits {
    pub(crate) fn run(self, path: &Path) -> Result<()> {
        let path = fs::canonicalize(path)?;
        let original = fs::read(&path)?;
        let mut config = parse(&original, &path)?;
        anyhow::ensure!(
            config.mode != Mode::Client,
            "Set limits on the credential-owning host"
        );
        let mut value = read_value(&original)?;
        let changed =
            self.uncap || !self.cap.is_empty() || self.disable.is_some() || self.enable.is_some();
        if let Some(name) = self.disable.as_ref().or(self.enable.as_ref()) {
            anyhow::ensure!(
                config.accounts.contains_key(name)
                    || (name == "claude" && config.claude.is_some())
                    || (name == "openai" && !config.api_keys.is_empty()),
                "Unknown provider: {name}"
            );
            config.disabled_providers.retain(|n| n != name);
            if self.disable.is_some() {
                config.disabled_providers.push(name.clone());
            }
            value["disabled_providers"] = json!(config.disabled_providers);
        }
        if self.uncap || !self.cap.is_empty() {
            config.subscription_only = self.cap;
            value["subscription_only"] = json!(config.subscription_only);
        }
        if changed {
            secrets::save(&path, &original, &value)?;
        }
        println!(
            "subscription_only: {}\ndisabled_providers: {}",
            json!(config.subscription_only),
            json!(config.disabled_providers)
        );
        Ok(())
    }
}

#[test]
fn cap_accepts_wildcard_and_preserves_unknown_names() {
    for (value, all) in [
        (json!("*"), true),
        (json!(["unlisted", "gpt-6-astra"]), false),
    ] {
        let config: Config =
            serde_json::from_value(json!({"listen":"127.0.0.1:8080","subscription_only":value}))
                .unwrap();
        config.validate().unwrap();
        assert!(config.capped("unlisted"));
        assert!(config.capped("openai/gpt-6-astra"));
        assert_eq!(config.capped("other"), all);
        let saved: Config = serde_json::from_value(serde_json::to_value(&config).unwrap()).unwrap();
        assert_eq!(saved.subscription_only, config.subscription_only);
    }
}
