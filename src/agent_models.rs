//! Owner-local model discovery. Persistent fleet handlers return immediately;
//! standalone callers await discovery without needing a supervisor.
use crate::agent_runtime::{
    AgentSession, Launch, ModelCatalog, ModelChoice, ModelSelection, Provider,
};
use serde_json::{Value, json};
use std::{
    io,
    path::PathBuf,
    sync::atomic::{AtomicBool, Ordering},
    sync::{Arc, LazyLock, Mutex},
    time::{Duration, Instant},
};

const CAPACITY: usize = 32;
const CONCURRENT: usize = 2;
static CACHE: LazyLock<Arc<Mutex<Vec<Entry>>>> = LazyLock::new(|| Arc::new(Mutex::new(Vec::new())));

#[cfg(test)]
mod tests;

#[derive(Clone, PartialEq, Eq)]
struct Key {
    node: String,
    cwd: PathBuf,
    provider: Provider,
}
struct Entry {
    key: Key,
    catalog: Option<ModelCatalog>,
    touched: Instant,
    completed: Option<Instant>,
    task: Option<std::thread::JoinHandle<()>>,
}

/// Drain only model-discovery tasks when a persistent fleet process exits.
pub(crate) struct Shutdown(pub(crate) Arc<AtomicBool>);
impl Drop for Shutdown {
    fn drop(&mut self) {
        self.0.store(true, Ordering::Release);
        let tasks: Vec<_> = CACHE
            .lock()
            .unwrap()
            .drain(..)
            .filter_map(|entry| entry.task)
            .collect();
        for task in tasks {
            let _ = task.join();
        }
    }
}

fn identifier(value: &str) -> bool {
    !value.is_empty()
        && value.len() <= 512
        && !value.starts_with('-')
        && !value.chars().any(|c| c.is_whitespace() || c.is_control())
}

fn parse(node: &str, value: &Value) -> io::Result<(Key, Launch, Vec<ModelSelection>)> {
    if node.is_empty()
        || value
            .get("node_id")
            .is_some_and(|id| id.as_str() != Some(node))
    {
        return Err(io::Error::other(
            "Model discovery owning machine identity changed; nothing was executed",
        ));
    }
    let provider: Provider = serde_json::from_value(value["provider"].clone())?;
    let cwd = PathBuf::from(
        value["cwd"]
            .as_str()
            .ok_or_else(|| io::Error::other("Missing model discovery cwd"))?,
    );
    if !cwd.is_absolute() || !cwd.is_dir() {
        return Err(io::Error::other(
            "Model discovery requires an absolute directory on its owning machine",
        ));
    }
    let cwd = cwd.canonicalize()?;
    let configured: Vec<ModelSelection> = value
        .get("configured")
        .map(|v| serde_json::from_value(v.clone()))
        .transpose()?
        .unwrap_or_default();
    if configured.len() > 128
        || configured.iter().any(|m| {
            !identifier(&m.id)
                || m.route.as_ref().is_some_and(|r| !identifier(r))
                || (provider == Provider::Pi) != m.route.is_some()
        })
    {
        return Err(io::Error::other("Invalid configured model selections"));
    }
    Ok((
        Key {
            node: node.into(),
            cwd: cwd.clone(),
            provider,
        },
        Launch {
            provider,
            cwd,
            binary: None,
            model: None,
            resume: None,
            codex_execution: Default::default(),
            env: Default::default(),
            output_schema: None,
        },
        configured,
    ))
}

fn response(key: &Key, catalog: Option<ModelCatalog>, configured: &[ModelSelection]) -> Value {
    let catalog = catalog.map(|mut catalog| {
        let mut models = Vec::new();
        for selection in configured {
            if !models
                .iter()
                .any(|m: &ModelChoice| &m.selection == selection)
            {
                models.push(ModelChoice {
                    selection: selection.clone(),
                    label: selection.id.clone(),
                    configured: true,
                    advertised: false,
                    efforts: Vec::new(),
                });
            }
        }
        for model in catalog.models {
            if let Some(existing) = models.iter_mut().find(|m| m.selection == model.selection) {
                existing.advertised = model.advertised;
                existing.label = model.label;
                existing.efforts = model.efforts;
            } else {
                models.push(model);
            }
        }
        catalog.models = models;
        catalog
    });
    json!({"ok":true,"node_id":key.node,"cwd":key.cwd,"provider":key.provider,"pending":catalog.is_none(),"catalog":catalog})
}

/// Used by short-lived local CLI paths: a background task would die on return.
pub fn request(node: &str, value: &Value) -> io::Result<Value> {
    request_cancellable(node, value, Arc::new(AtomicBool::new(false)))
}

pub fn request_cancellable(
    node: &str,
    value: &Value,
    cancelled: Arc<AtomicBool>,
) -> io::Result<Value> {
    let (key, launch, configured) = parse(node, value)?;
    Ok(response(
        &key,
        Some(AgentSession::discover_models_cancellable(
            launch,
            &[],
            cancelled,
        )),
        &configured,
    ))
}

/// Only persistent supervisor/companion handlers use the bounded cache.
pub fn cached_request(node: &str, value: &Value, stopped: Arc<AtomicBool>) -> io::Result<Value> {
    let (key, launch, configured) = parse(node, value)?;
    cached(
        &CACHE,
        key,
        launch,
        &configured,
        stopped,
        value["refresh"] == true,
    )
}

fn cached(
    cache: &Arc<Mutex<Vec<Entry>>>,
    key: Key,
    launch: Launch,
    configured: &[ModelSelection],
    cancelled: Arc<AtomicBool>,
    refresh: bool,
) -> io::Result<Value> {
    let mut entries = cache.lock().unwrap();
    if cancelled.load(Ordering::Acquire) {
        return Err(io::Error::other("Model discovery owner is shutting down"));
    }
    let now = Instant::now();
    entries.retain(|entry| {
        !(refresh && entry.key == key && entry.completed.is_some())
            && entry.completed.is_none_or(|completed| {
                completed.elapsed()
                    < Duration::from_secs(
                        if entry.catalog.as_ref().is_some_and(|c| c.error.is_some()) {
                            15
                        } else {
                            300
                        },
                    )
            })
    });
    if let Some(entry) = entries.iter_mut().find(|e| e.key == key) {
        entry.touched = now;
        let catalog = entry.catalog.clone();
        drop(entries);
        return Ok(response(&key, catalog, configured));
    }
    if entries.iter().filter(|e| e.catalog.is_none()).count() >= CONCURRENT {
        return Err(io::Error::other(
            "Model discovery is busy on this machine; retry shortly",
        ));
    }
    if entries.len() >= CAPACITY {
        let oldest = entries
            .iter()
            .enumerate()
            .filter(|(_, e)| e.catalog.is_some())
            .min_by_key(|(_, e)| e.touched)
            .map(|(i, _)| i)
            .unwrap();
        entries.remove(oldest);
    }
    entries.push(Entry {
        key: key.clone(),
        catalog: None,
        touched: now,
        completed: None,
        task: None,
    });
    let running_cache = cache.clone();
    let owned = key.clone();
    let task = std::thread::Builder::new()
        .name("agent-models".into())
        .spawn(move || {
            let catalog = AgentSession::discover_models_cancellable(launch, &[], cancelled);
            let mut entries = running_cache.lock().unwrap();
            if let Some(entry) = entries.iter_mut().find(|e| e.key == owned) {
                entry.catalog = Some(catalog);
                entry.completed = Some(Instant::now());
            }
        });
    match task {
        Ok(task) => entries.last_mut().unwrap().task = Some(task),
        Err(error) => {
            entries.pop();
            return Err(error);
        }
    }
    Ok(response(&key, None, configured))
}
