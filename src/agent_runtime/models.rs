use super::*;
#[cfg(test)]
#[path = "model_discovery_tests.rs"]
mod tests;
use std::sync::{
    Arc,
    atomic::{AtomicBool, Ordering},
};

pub(super) struct Discovery {
    pub(super) deadline: Instant,
    pub(super) cancelled: Arc<AtomicBool>,
}
impl Discovery {
    pub(super) fn check(&self) -> io::Result<()> {
        if self.cancelled.load(Ordering::Acquire) {
            Err(io::Error::other("Model discovery cancelled"))
        } else if Instant::now() >= self.deadline {
            Err(io::Error::other("Model discovery exceeded its deadline"))
        } else {
            Ok(())
        }
    }
}

/// A logical model, independent of credentials, billing, or proxy backends.
#[derive(Debug, Clone, PartialEq, Eq, PartialOrd, Ord, Serialize, Deserialize)]
pub struct ModelSelection {
    pub id: String,
    /// Pi's configured provider entry point. Codex/Claude inherit their route.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub route: Option<String>,
}
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ModelChoice {
    pub selection: ModelSelection,
    pub label: String,
    pub configured: bool,
    /// Listed by the harness; this is not proof of inference entitlement.
    pub advertised: bool,
    /// Exact harness-advertised levels that this runtime can apply at launch.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub efforts: Vec<String>,
}
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ModelCatalog {
    pub provider: Provider,
    pub models: Vec<ModelChoice>,
    /// Discovery failures remain visible even when configured choices survive.
    pub error: Option<String>,
}
fn valid(value: &str) -> bool {
    !value.is_empty()
        && value.len() <= 512
        && !value.chars().any(char::is_whitespace)
        && !value.chars().any(char::is_control)
        && !value.starts_with('-')
}
pub(super) fn resolve(launch: &mut Launch) -> io::Result<()> {
    if let Some(saved) = &launch.resume {
        if let Some(requested) = &launch.model
            && saved.model.as_ref() != Some(requested)
        {
            return Err(io::Error::other(
                "Resume model differs from the saved model (or the legacy session has no model pin); resume with its saved selection",
            ));
        }
        launch.model = saved.model.clone();
    }
    if let Some(model) = &launch.model {
        if !valid(&model.id) || model.route.as_ref().is_some_and(|r| !valid(r)) {
            return Err(io::Error::other(
                "Model ID and route must be nonempty identifiers without whitespace or control characters",
            ));
        }
        if (launch.provider == Provider::Pi) != model.route.is_some() {
            return Err(io::Error::other(
                "Pi requires an exact configured model route; Codex and Claude inherit their configured route and do not accept a route override",
            ));
        }
    }
    Ok(())
}
impl AgentSession {
    pub(super) fn start_session(&mut self, codex_config: Option<Value>) -> io::Result<()> {
        match self.provider {
            Provider::Codex => {
                let (method, mut params) = match &self.expected_session {
                    Some(s) => ("thread/resume", json!({"threadId":s.id,"excludeTurns":true})),
                    None => ("thread/start", json!({"ephemeral":false})),
                };
                if let Some(model) = &self.model {
                    params["model"] = json!(model.id);
                }
                if let Some(config) = codex_config {
                    params["config"] = config;
                }
                let result = self.rpc(method, self.codex_execution.thread(params, &Value::Null))?;
                self.verify_model(&result["model"], &Value::Null)?;
                self.attach(required(&result["thread"], "id")?, None)?;
            }
            Provider::Claude => {}
            Provider::Pi => {
                // Verify the saved file actually restored the pinned execution
                // identity before issuing any mutating model command.
                if self.expected_session.is_some() && self.model.is_some() {
                    self.refresh_pi()?;
                }
                if let Some(model) = self.model.clone() {
                    let result = self.rpc(
                        "set_model",
                        json!({"provider":model.route,"modelId":model.id}),
                    )?;
                    self.verify_model(&result["id"], &result["provider"])?;
                }
                self.refresh_pi()?;
            }
        }
        Ok(())
    }
    pub(super) fn verify_model(&mut self, id: &Value, route: &Value) -> io::Result<()> {
        if let Some(expected) = &self.model
            && (id.as_str() != Some(expected.id.as_str())
                || (self.provider == Provider::Pi && route.as_str() != expected.route.as_deref()))
        {
            self.uncertain = true;
            return Err(io::Error::other(format!(
                "{} did not confirm the requested logical model {}; use an exact supported model ID and check the configured route. No replacement session was started",
                self.provider.name(),
                expected.id
            )));
        }
        if let Some(id) = id.as_str().filter(|id| valid(id)) {
            let route = (self.provider == Provider::Pi)
                .then(|| {
                    route
                        .as_str()
                        .filter(|route| valid(route))
                        .map(str::to_owned)
                })
                .flatten();
            if self.provider != Provider::Pi || route.is_some() {
                self.resolved_model = Some(ModelSelection {
                    id: id.to_owned(),
                    route,
                });
            }
        }
        self.model_verified = true;
        Ok(())
    }
    /// Query the harness without starting a turn or a Codex thread. Call outside
    /// database transactions; the owned discovery process is stopped on return.
    /// Pass saved/configured selections so custom proxy IDs remain editable.
    pub fn discover_models(launch: Launch, configured: &[ModelSelection]) -> ModelCatalog {
        Self::discover_models_cancellable(launch, configured, Arc::new(AtomicBool::new(false)))
    }
    pub fn discover_models_cancellable(
        launch: Launch,
        configured: &[ModelSelection],
        cancelled: Arc<AtomicBool>,
    ) -> ModelCatalog {
        Self::discover_models_until(
            launch,
            configured,
            Discovery {
                deadline: Instant::now() + Duration::from_secs(45),
                cancelled,
            },
        )
    }
    fn discover_models_until(
        mut launch: Launch,
        configured: &[ModelSelection],
        discovery: Discovery,
    ) -> ModelCatalog {
        let mut catalog = ModelCatalog {
            provider: launch.provider,
            models: Vec::new(),
            error: None,
        };
        for selection in configured {
            if !catalog.models.iter().any(|m| &m.selection == selection) {
                catalog.models.push(ModelChoice {
                    selection: selection.clone(),
                    label: selection.id.clone(),
                    configured: true,
                    advertised: false,
                    efforts: Vec::new(),
                });
            }
        }
        launch.model = None;
        launch.resume = None;
        launch.output_schema = None;
        let discovered = (|| {
            let mut client = Self::connect_recorded(launch, None, Some(discovery))?;
            let models = client.read_models();
            let stopped = client.process.stop();
            let models = models?;
            stopped?;
            Ok::<_, io::Error>(models)
        })();
        match discovered {
            Ok(models) => {
                for model in models {
                    if let Some(existing) = catalog
                        .models
                        .iter_mut()
                        .find(|m| m.selection == model.selection)
                    {
                        existing.advertised = true;
                        existing.label = model.label;
                        existing.efforts = model.efforts;
                    } else {
                        catalog.models.push(model);
                    }
                }
            }
            Err(error) => {
                catalog.error = Some(format!(
                    "{} model discovery failed: {error}. Check the installed harness and its configured entry point",
                    catalog.provider.name()
                ))
            }
        }
        catalog
    }
    fn read_models(&mut self) -> io::Result<Vec<ModelChoice>> {
        let mut choices: Vec<ModelChoice> = Vec::new();
        let mut catalog_bytes = 0;
        let mut selections: BTreeMap<ModelSelection, (usize, bool)> = BTreeMap::new();
        let deadline = Instant::now() + Duration::from_secs(45);
        let mut cursor = Value::Null;
        let mut cursors = BTreeSet::new();
        for _ in 0..100 {
            if let Some(discovery) = &self.discovery {
                discovery.check()?;
            }
            if Instant::now() >= deadline {
                return Err(io::Error::other("Model discovery exceeded its deadline"));
            }
            let response = match self.provider {
                Provider::Codex => self.rpc(
                    "model/list",
                    json!({"limit":100,"includeHidden":true,"cursor":cursor}),
                )?,
                Provider::Claude => json!({"models": self.model_catalog}),
                Provider::Pi => self.rpc("get_available_models", json!({}))?,
            };
            let key = if self.provider == Provider::Codex {
                "data"
            } else {
                "models"
            };
            let entries = response[key].as_array().ok_or_else(|| io::Error::other("Harness did not return a model catalog; upgrade to a version supporting model discovery"))?;
            for entry in entries {
                let (id, route, label) = match self.provider {
                    Provider::Codex => (
                        required(entry, "model")?,
                        None,
                        entry["displayName"].as_str(),
                    ),
                    // Resolve moving aliases before presenting a pinnable choice.
                    Provider::Claude => (
                        required(entry, "resolvedModel").map_err(|_| io::Error::other("Claude model discovery does not expose resolved model IDs; upgrade Claude Code or retain an explicitly configured exact model ID"))?,
                        None,
                        entry["displayName"].as_str(),
                    ),
                    Provider::Pi => (
                        required(entry, "id")?,
                        Some(required(entry, "provider")?),
                        entry["name"].as_str(),
                    ),
                };
                let selection = ModelSelection { id, route };
                let default_alias =
                    self.provider == Provider::Claude && entry["value"] == "default";
                if let Some((index, was_default)) = selections.get_mut(&selection) {
                    if *was_default && !default_alias {
                        let choice = &mut choices[*index];
                        catalog_bytes -= serde_json::to_vec(choice)?.len() + 1;
                        choice.label = label.unwrap_or(&selection.id).into();
                        catalog_bytes += serde_json::to_vec(choice)?.len() + 1;
                        *was_default = false;
                    }
                } else {
                    selections.insert(selection.clone(), (choices.len(), default_alias));
                    let levels = match self.provider {
                        Provider::Codex => entry["supportedReasoningEfforts"].as_array(),
                        Provider::Claude if entry["supportsEffort"] == true => {
                            entry["supportedEffortLevels"].as_array()
                        }
                        _ => None,
                    };
                    let mut efforts = Vec::new();
                    for level in levels.into_iter().flatten() {
                        let value = if self.provider == Provider::Codex {
                            level["reasoningEffort"].as_str()
                        } else {
                            level.as_str()
                        };
                        if let Some(value) = value {
                            let accepted = match self.provider {
                                Provider::Codex => [
                                    "none", "minimal", "low", "medium", "high", "xhigh", "max",
                                    "ultra",
                                ]
                                .contains(&value),
                                Provider::Claude => {
                                    ["low", "medium", "high", "xhigh", "max"].contains(&value)
                                }
                                Provider::Pi => false,
                            };
                            if accepted && !efforts.iter().any(|effort| effort == value) {
                                efforts.push(value.to_owned());
                            }
                        }
                    }
                    let choice = ModelChoice {
                        // A resolved default is an exact pin, not a moving default.
                        label: if default_alias {
                            &selection.id
                        } else {
                            label.unwrap_or(&selection.id)
                        }
                        .into(),
                        selection,
                        configured: false,
                        advertised: true,
                        efforts,
                    };
                    catalog_bytes += serde_json::to_vec(&choice)?.len() + 1;
                    choices.push(choice);
                }
                if choices.len() > 10_000 || catalog_bytes > 2 * 1024 * 1024 {
                    return Err(io::Error::other(
                        "Model catalog exceeded 10000 choices or 2 MiB",
                    ));
                }
            }
            if self.provider != Provider::Codex || response["nextCursor"].is_null() {
                return Ok(choices);
            }
            let next = required(&response, "nextCursor")?;
            if !cursors.insert(next.clone()) {
                return Err(io::Error::other(
                    "Model catalog repeated a pagination cursor",
                ));
            }
            cursor = json!(next);
        }
        Err(io::Error::other("Model catalog exceeded 100 pages"))
    }
}
