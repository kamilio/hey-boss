use super::{
    Result,
    context::{Context, send},
    replica::invalid,
};
use serde_json::{Value, json};
use std::{
    io::Write,
    sync::{Arc, Mutex, mpsc},
};

pub(super) fn enabled(ctx: &Context, host: &str) -> Result<bool> {
    Ok(super::configuration::load(ctx)?["runtime"]["machines"][host]["browser"] == true)
}

// Separate bounded handlers keep browser launches/frame reads off the sync and
// worker-control queues. A disconnected tunnel never terminates the service.
pub(super) fn queue<W: Write + Send + 'static>(
    ctx: Context,
    output: Arc<Mutex<W>>,
) -> mpsc::SyncSender<Value> {
    let (commands, incoming) = mpsc::sync_channel::<Value>(8);
    let incoming = Arc::new(Mutex::new(incoming));
    for _ in 0..4 {
        let (ctx, output, incoming) = (ctx.clone(), output.clone(), incoming.clone());
        std::thread::spawn(move || {
            loop {
                let message = match incoming.lock().unwrap().recv() {
                    Ok(message) => message,
                    Err(_) => break,
                };
                let result = if message["node_id"] != ctx.node {
                    Err(std::io::Error::other(
                        "Browser owning machine identity changed; nothing was executed",
                    ))
                } else {
                    crate::browser_lab::request(&ctx.state, &message)
                }
                .unwrap_or_else(|error| json!({"ok":false,"error":error.to_string()}));
                if send(
                    &mut *output.lock().unwrap(),
                    json!({"kind":"browser","id":message["id"],"result":result}),
                )
                .is_err()
                {
                    break;
                }
            }
        });
    }
    commands
}

pub(super) fn local(ctx: &Context, request: &Value) -> Result<Value> {
    if request["action"] != "list" && (request["host"] == "local" || request["node_id"] == ctx.node)
    {
        return Ok(crate::browser_lab::request(&ctx.state, request)?);
    }
    if request["host"].as_str().is_some_and(|host| host.is_empty()) {
        return Err(invalid("Missing Browser Lab host"));
    }
    Ok(super::authority::call(
        &ctx.state,
        &ctx.path,
        request.clone(),
    )?)
}
