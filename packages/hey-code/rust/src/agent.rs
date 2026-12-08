//! Hey Code's native bridge to the shared agent and fleet APIs.
use serde_json::{Value, json};
use std::{
    ffi::{CStr, c_char},
    io,
    path::PathBuf,
    sync::{
        Arc,
        atomic::{AtomicBool, Ordering},
    },
};

pub fn request(mut input: Value, cancelled: Arc<AtomicBool>) -> io::Result<Value> {
    let operation = input["op"]
        .as_str()
        .ok_or_else(|| io::Error::other("Missing operation"))?
        .to_owned();
    let host = input["host"].as_str().unwrap_or("local").to_owned();
    input
        .as_object_mut()
        .ok_or_else(|| io::Error::other("Expected object"))?
        .remove("op");
    if cancelled.load(Ordering::Acquire) {
        return Err(io::Error::other("Cancelled"));
    }
    match operation.as_str() {
        "targets" => return hey_boss::fleet::agent_targets().map_err(io::Error::other),
        "icon" => {
            input.as_object_mut().unwrap().remove("host");
            return hey_boss::fleet::project_icon(&host, input).map_err(io::Error::other);
        }
        "session" => return hey_boss::agent_sessions::call(&host, input),
        "models" | "title" | "history_list" | "history_read" => {}
        _ => return Err(io::Error::other("Unknown agent operation")),
    }
    input["kind"] = json!("agent_session");
    input["action"] = json!(operation);
    input["host"] = json!(host);
    let node = hey_boss::issues::identity::machine().map_err(io::Error::other)?;
    if host != "local" && host != node {
        return hey_boss::fleet::call(&input).map_err(io::Error::other);
    }
    let home =
        PathBuf::from(std::env::var_os("HOME").ok_or_else(|| io::Error::other("HOME is missing"))?);
    let state = std::env::var_os("HEY_BOSS_FLEET_STATE")
        .map(PathBuf::from)
        .unwrap_or_else(|| home.join(".local/share/hey-boss"));
    match operation.as_str() {
        "models" => hey_boss::agent_models::request_cancellable(&node, &input, cancelled),
        "title" => hey_boss::agent_titles::request(&state, &node, &input, cancelled),
        _ => hey_boss::agent_history::request(&home, &state, &node, &input),
    }
}

#[unsafe(no_mangle)]
pub extern "C" fn hc_agent_new() -> *mut Arc<AtomicBool> {
    Box::into_raw(Box::new(Arc::new(AtomicBool::new(false))))
}
/// # Safety
/// The handle must remain live until this call and any concurrent cancel finish.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn hc_agent_call(
    call: *mut Arc<AtomicBool>,
    input: *const c_char,
) -> *mut c_char {
    if call.is_null() || input.is_null() {
        return crate::response(Err("Invalid agent call".into()));
    }
    std::panic::catch_unwind(|| {
        let bytes = unsafe { CStr::from_ptr(input) }.to_bytes();
        if bytes.len() > 16 * 1024 * 1024 {
            return crate::response(Err("Request exceeds 16 MiB".into()));
        }
        crate::response(
            serde_json::from_slice(bytes)
                .map_err(Into::into)
                .and_then(|input| request(input, unsafe { &*call }.clone()).map_err(Into::into)),
        )
    })
    .unwrap_or_else(|_| crate::response(Err("Agent operation failed".into())))
}
/// # Safety
/// Use a live handle; may run concurrently with hc_agent_call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn hc_agent_cancel(call: *mut Arc<AtomicBool>) {
    if !call.is_null() {
        unsafe { &*call }.store(true, Ordering::Release);
    }
}
/// # Safety
/// Close once, after all call and cancel invocations finish.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn hc_agent_close(call: *mut Arc<AtomicBool>) {
    if !call.is_null() {
        drop(unsafe { Box::from_raw(call) });
    }
}
