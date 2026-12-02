//! A local, allowlisted catalog. No upstream discovery or credential resolution.
use super::*;
use serde::Serialize;
use std::collections::BTreeSet;

#[derive(Serialize)]
struct Model {
    id: String,
    routes: Vec<ModelRoute>,
}

#[derive(Serialize)]
struct ModelRoute {
    target: String,
    when: String,
}

#[derive(Serialize)]
struct Api {
    id: &'static str,
    name: &'static str,
    description: &'static str,
    base_path: &'static str,
    routes: Vec<(&'static str, &'static str, &'static str)>,
    configured: bool,
    models: Vec<Model>,
}

// Destinations remain usable as direct model names even when their alias belongs
// to a different API shape. Alias names themselves must respect their scope.
fn destinations(config: &Config) -> BTreeSet<String> {
    let mut names = BTreeSet::new();
    for alias in &config.aliases {
        names.extend(alias.to.iter().cloned());
        names.extend(alias.reasoning_routes.values().map(|r| r.to.clone()));
    }
    for (source, targets) in &config.fallbacks {
        names.insert(source.clone());
        names.extend(targets.iter().cloned());
    }
    names
}

fn models(config: &Config, path: &str, supports_gemini: bool) -> Vec<Model> {
    let mut names = destinations(config);
    for (name, account) in &config.accounts {
        if let Some((ids, _)) = account.model_list() {
            names.extend(
                ids.iter()
                    .filter(|id| account.allows_model(id, path))
                    .map(|id| format!("{name}/{id}")),
            );
        }
    }
    names.extend(
        config
            .aliases
            .iter()
            .filter(|a| a.matches_shape(path))
            .map(|a| a.from.clone()),
    );
    let available = |target: &str| {
        if target.starts_with("gemini/") {
            supports_gemini && config.gemini.is_some()
        } else {
            !config.api_keys.is_empty()
        }
    };
    names
        .into_iter()
        .filter_map(|id| {
            if let Some((name, account, model)) = config.model_account(&id) {
                return account.allows_model(model, path).then(|| Model {
                    id: id.clone(),
                    routes: vec![ModelRoute {
                        target: model.into(),
                        when: name.into(),
                    }],
                });
            }
            let alias = config.alias_for(&id, path);
            let target = alias.and_then(|a| a.to.as_deref()).unwrap_or(&id);
            let mut routes = Vec::new();
            if available(target) {
                routes.push(ModelRoute {
                    target: target.to_owned(),
                    when: if alias.is_some_and(|a| !a.reasoning_routes.is_empty()) {
                        "Default".into()
                    } else {
                        String::new()
                    },
                });
            }
            if let Some(alias) = alias {
                for (effort, route) in &alias.reasoning_routes {
                    if available(&route.to) {
                        routes.push(ModelRoute {
                            target: route.to.clone(),
                            when: format!("Reasoning: {effort}"),
                        });
                    }
                }
            }
            (!routes.is_empty()).then_some(Model { id, routes })
        })
        .collect()
}

fn native_models(config: &Config) -> Vec<Model> {
    if config.gemini.is_none() {
        return Vec::new();
    }
    let mut names: BTreeSet<String> = destinations(config)
        .iter()
        .chain(config.aliases.iter().map(|a| &a.from))
        .filter_map(|s| s.strip_prefix("gemini/"))
        .map(|s| s.strip_prefix("models/").unwrap_or(s).to_owned())
        .collect();
    names.extend(
        config
            .aliases
            .iter()
            .filter(|a| {
                a.api_shape.is_none()
                    && a.to.as_deref().is_some_and(|t| t.starts_with("gemini/"))
                    && !a.from.starts_with("gemini/")
            })
            .map(|a| a.from.strip_prefix("models/").unwrap_or(&a.from).to_owned()),
    );
    names
        .into_iter()
        .filter_map(|id| {
            // Match the native handler's URL alias lookup and cross-provider rule.
            let alias = config.aliases.iter().find(|a| {
                a.api_shape.is_none() && (a.from == id || a.from == format!("models/{id}"))
            });
            let target = match alias.and_then(|a| a.to.as_deref()) {
                Some(target) => target.strip_prefix("gemini/")?,
                None => &id,
            };
            let target = target.strip_prefix("models/").unwrap_or(target).to_owned();
            Some(Model {
                id,
                routes: vec![ModelRoute {
                    target,
                    when: String::new(),
                }],
            })
        })
        .collect()
}

fn claude_models(config: &Config) -> Vec<Model> {
    config
        .routes
        .iter()
        .filter(|route| {
            route.model != "*"
                && route
                    .api_shape
                    .is_none_or(|shape| shape == config::ApiShape::Messages)
        })
        .filter_map(|route| {
            let routes: Vec<_> = (0..route.legs.len())
                .filter_map(|index| {
                    let leg = route.resolve(config, index, &route.model, None).ok()?;
                    (leg.implementation == "claude").then_some(ModelRoute {
                        target: leg.upstream_model,
                        when: leg.provider,
                    })
                })
                .collect();
            (!routes.is_empty()).then_some(Model {
                id: route.model.clone(),
                routes,
            })
        })
        .collect()
}

fn catalog(config: &Config) -> Value {
    let relay = config.mode == Mode::Client;
    let openai = !relay && !config.api_keys.is_empty();
    let listed = |shape| {
        !relay
            && config.accounts.values().any(|account| {
                account
                    .model_list()
                    .is_some_and(|(models, api)| !models.is_empty() && api == shape)
            })
    };
    let gemini = config.gemini.is_some();
    let mut apis = vec![
        Api {
            id: "claude",
            name: "Claude",
            description: "Native Messages with separate subscription logins, Console workspace logins or workload identity. Configured model routes select an account and apply its override. Other model names use the default Claude login.",
            base_path: "",
            routes: vec![
                ("POST", "/v1/messages", "Native JSON or SSE"),
                ("POST", "/v1/messages/count_tokens", "Native token counting"),
                (
                    "GET",
                    "/claude/usage",
                    "Subscription limits and reset times",
                ),
            ],
            configured: !relay
                && (config.claude.is_some()
                    || config
                        .accounts
                        .values()
                        .any(|a| a.implementation() == "claude")),
            models: claude_models(config),
        },
        Api {
            id: "responses",
            name: "Responses",
            description: "Responses requests for OpenAI and Gemini. Supports HTTP streaming, tools and reasoning. Gemini uses the Responses converter.",
            base_path: "/v1",
            routes: vec![
                ("POST", "/v1/responses", ""),
                ("POST", "/v1/responses/compact", "OpenAI models only"),
            ],
            configured: openai || gemini || listed(config::ApiShape::Responses),
            models: models(config, "/v1/responses", true),
        },
        Api {
            id: "custom-chat",
            name: "Custom Chat Completions",
            description: "Chat Completions translated through Responses. Supports OpenAI and Gemini, streaming, function tools and reasoning replay.",
            base_path: "/v1/custom",
            routes: vec![("POST", "/v1/custom/chat/completions", "")],
            configured: openai || gemini,
            models: models(config, "/v1/custom/chat/completions", true),
        },
        Api {
            id: "chat",
            name: "Chat Completions",
            description: "Chat Completions forwarded to the OpenAI upstream with your overwrite rules. The upstream model must support this API.",
            base_path: "/v1",
            routes: vec![("POST", "/v1/chat/completions", "")],
            configured: openai || listed(config::ApiShape::ChatCompletions),
            models: models(config, "/v1/chat/completions", false),
        },
        Api {
            id: "completions",
            name: "Completions",
            description: "Legacy text completions forwarded to the OpenAI upstream. The upstream model must support this API.",
            base_path: "/v1",
            routes: vec![("POST", "/v1/completions", "")],
            configured: openai,
            models: models(config, "/v1/completions", false),
        },
        Api {
            id: "gemini",
            name: "Gemini native",
            description: "Native Gemini requests and responses. Use the model name in the URL; streaming uses alt=sse. Other native Gemini paths are also forwarded.",
            base_path: "/v1beta",
            routes: vec![
                ("POST", "/v1beta/models/{model}:generateContent", ""),
                (
                    "POST",
                    "/v1beta/models/{model}:streamGenerateContent?alt=sse",
                    "",
                ),
                ("POST", "/v1beta/models/{model}:countTokens", ""),
            ],
            configured: gemini,
            models: native_models(config),
        },
    ];
    if config.bedrock.is_some() {
        apis.push(Api {
            id: "bedrock", name: "Amazon Bedrock", base_path: "/bedrock",
            description: "Explicit Bedrock inference. Use this base URL for Anthropic clients, or append /v1 for OpenAI clients. The model catalog lists regional inference profile IDs.",
            routes: vec![("GET","/bedrock/v1/models","Cached inference profiles"),("POST","/bedrock/v1/responses","OpenAI Responses"),("POST","/bedrock/v1/messages","Anthropic Messages")],
            configured: true, models: Vec::new(),
        });
    }
    let claude_default = config
        .routes
        .iter()
        .find(|r| r.model == "*" && r.api_shape == Some(config::ApiShape::Messages))
        .and_then(|r| r.legs.first())
        .and_then(|leg| {
            config
                .accounts
                .get(&leg.provider)
                .map(|a| json!({"name":leg.provider,"auth":a.auth()}))
        })
        .or_else(|| {
            config
                .claude
                .as_ref()
                .map(|p| json!({"name":"Claude","auth":p.auth}))
        });
    let account_routing: serde_json::Map<String, Value> = config
        .accounts
        .iter()
        .map(|(name, account)| {
            let mut defaults = Vec::new();
            let mut models = BTreeSet::new();
            if let Some((ids, _)) = account.model_list() {
                models.extend(ids.iter().map(|id| format!("{name}/{id}")));
            }
            let mut fallback = false;
            for route in &config.routes {
                for (index, _) in route
                    .legs
                    .iter()
                    .enumerate()
                    .filter(|(_, leg)| &leg.provider == name)
                {
                    if index > 0 {
                        fallback = true;
                    } else if route.model == "*" {
                        defaults.push(route.api_shape);
                    } else {
                        models.insert(route.model.clone());
                    }
                }
            }
            (
                name.clone(),
                json!({"defaults":defaults,"models":models,"fallback":fallback}),
            )
        })
        .collect();
    // Construct fields explicitly: Config contains credential sources and host keys.
    json!({"mode":config.mode,"relay":relay,"apis":apis,
        "routing": if relay { Value::Null } else { json!({"claude_default":claude_default,"accounts":account_routing}) }})
}

pub(super) async fn page() -> Response {
    axum::response::Html(include_str!("overview.html")).into_response()
}

pub(super) async fn script() -> Response {
    (
        [(header::CONTENT_TYPE, "text/javascript; charset=utf-8")],
        include_str!("overview.js"),
    )
        .into_response()
}

pub(super) async fn data(State(service): State<Arc<Service>>) -> Response {
    let proxy = service.snapshot();
    (
        [(header::CACHE_CONTROL, "no-store")],
        axum::Json(catalog(&proxy.config)),
    )
        .into_response()
}

#[cfg(test)]
mod tests;
