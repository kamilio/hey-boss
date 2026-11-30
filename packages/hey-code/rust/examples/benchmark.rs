//! Reproducible disk-backed stress fixture; writes only to the supplied new path.
use hey_code_core::Store;
use serde_json::json;
use std::{path::Path, time::Instant};
fn main() -> Result<(), Box<dyn std::error::Error>> {
    let path = std::env::args()
        .nth(1)
        .ok_or("Pass a new fixture database path")?;
    if Path::new(&path).exists() {
        return Err("Fixture path already exists".into());
    }
    let mut store = Store::open(Path::new(&path))?;
    let start = Instant::now();
    store.call(&json!({"op":"write","projects":(0..1000).map(|i|json!({"id":format!("p{i}"),"title":format!("Project {i:04}"),"path":format!("/work/p{i}"),"environment":"Fixture"})).collect::<Vec<_>>()}))?;
    for batch in 0..50 {
        store.call(&json!({"op":"write","threads":(0..1000).map(|i|{let n=batch*1000+i;json!({"id":format!("t{n}"),"projectId":format!("p{}",if n<10000 {0} else {n/50}),"title":format!("Conversation {n:05}"),"provider":if n%2==0{"codex"}else{"claude"},"status":"completed","updatedAt":n})}).collect::<Vec<_>>()}))?;
    }
    for batch in 0..100 {
        store.call(&json!({"op":"write","messages":(0..1000).map(|i|json!({"threadId":"t0","id":format!("m{}",batch*1000+i),"kind":"assistant","text":"A long-running conversation with persisted tool activity and replies. ".repeat(8) + if batch == 99 && i == 999 { "terminalcheckpoint" } else { "" }})).collect::<Vec<_>>()}))?;
    }
    for batch in 0..10 {
        store.call(&json!({"op":"write","threads":(0..1000).map(|i|{let n=batch*1000+i;json!({"id":format!("child{n}"),"projectId":"p0","parentId":"t0","title":format!("Worker {n:05}"),"provider":"claude","status":"completed","updatedAt":n})}).collect::<Vec<_>>()}))?;
    }
    for i in 0..80 {
        store.call(&json!({"op":"write","messages":[{"threadId":"t1","id":format!("large{i}"),"kind":"tool","text":"x".repeat(1024*1024)}]}))?;
    }
    let import_ms = start.elapsed().as_secs_f64() * 1000.;
    let requests = [
        (
            "workspace_projects",
            json!({"op":"projects","workspace":true}),
        ),
        (
            "workspace_threads",
            json!({"op":"threads","workspace":true,"projectId":"p0"}),
        ),
        ("command_palette_recent", json!({"op":"searchThreads"})),
        (
            "command_palette_titles",
            json!({"op":"searchThreads","query":"Conversation"}),
        ),
        (
            "command_palette_messages",
            json!({"op":"searchThreads","query":"persisted"}),
        ),
        (
            "command_palette_project",
            json!({"op":"searchThreads","query":"Project 0999"}),
        ),
        (
            "command_palette_missing",
            json!({"op":"searchThreads","query":"missingtoken"}),
        ),
        (
            "command_palette_deep_titles",
            json!({"op":"searchThreads","query":"Conversation","afterTime":1000,"afterId":"t1000"}),
        ),
        (
            "scoped_titles",
            json!({"op":"searchThreads","query":"Conversation","projectId":"p999"}),
        ),
        (
            "scoped_title_prefix",
            json!({"op":"searchThreads","query":"Conversation 4","projectId":"p999"}),
        ),
        (
            "scoped_project",
            json!({"op":"searchThreads","query":"Project","projectId":"p999"}),
        ),
        (
            "scoped_outside_messages",
            json!({"op":"searchThreads","query":"persisted","projectId":"p999"}),
        ),
        (
            "scoped_local_messages",
            json!({"op":"searchThreads","query":"persisted","projectId":"p0"}),
        ),
        (
            "scoped_rare_message",
            json!({"op":"searchThreads","query":"terminalcheckpoint","projectId":"p0"}),
        ),
        (
            "scoped_missing",
            json!({"op":"searchThreads","query":"missingtoken","projectId":"p0"}),
        ),
        (
            "scoped_deep_titles",
            json!({"op":"searchThreads","query":"Conversation 4","projectId":"p999","afterTime":49970,"afterId":"t49970"}),
        ),
        ("parent_metadata", json!({"op":"thread","id":"t0"})),
        ("subagent_page", json!({"op":"subagents","parentId":"t0"})),
        (
            "subagent_search",
            json!({"op":"subagents","parentId":"t0","query":"Worker 000"}),
        ),
        (
            "subagent_common_word",
            json!({"op":"subagents","parentId":"t0","query":"Worker"}),
        ),
        (
            "subagent_missing",
            json!({"op":"subagents","parentId":"t0","query":"missingtoken"}),
        ),
        ("latest", json!({"op":"messages","threadId":"t0"})),
        (
            "large_output_page",
            json!({"op":"messages","threadId":"t1"}),
        ),
        (
            "early_history",
            json!({"op":"messages","threadId":"t0","before":1000}),
        ),
        ("projects", json!({"op":"projects"})),
        ("project_search", json!({"op":"projects","query":"099"})),
        (
            "catalog_thread_search",
            json!({"op":"projects","threadQuery":"Conversation 499"}),
        ),
        (
            "catalog_common_word",
            json!({"op":"projects","threadQuery":"Conversation"}),
        ),
        ("threads", json!({"op":"threads","projectId":"p999"})),
        (
            "thread_search",
            json!({"op":"threads","projectId":"p999","query":"Conversation 499"}),
        ),
        (
            "thread_common_word",
            json!({"op":"threads","projectId":"p999","query":"Conversation"}),
        ),
        (
            "large_project_common",
            json!({"op":"threads","projectId":"p0","query":"Conversation"}),
        ),
        (
            "large_project_rare",
            json!({"op":"threads","projectId":"p0","query":"Conversation 00000"}),
        ),
        (
            "large_project_missing",
            json!({"op":"threads","projectId":"p0","query":"No such title"}),
        ),
    ];
    let mut results = json!({"projectCount":1000,"conversationCount":50000,"largestProjectConversations":10000,"subagentCount":10000,"messageCount":100080,"largestConversationMessages":100000,"largeOutputMessages":80,"largeOutputMessageBytes":1048576,"importMs":import_ms,"fixture":path});
    for (name, request) in requests {
        let mut times = Vec::new();
        let mut rows = 0;
        let mut bytes = 0;
        for _ in 0..100 {
            let start = Instant::now();
            let value = store.call(&request)?;
            let encoded = serde_json::to_vec(&value)?;
            times.push(start.elapsed().as_secs_f64() * 1000.);
            rows = value["items"]
                .as_array()
                .or_else(|| value["subagents"].as_array())
                .map_or(0, Vec::len);
            bytes = encoded.len();
        }
        let first = times[0];
        times.sort_by(f64::total_cmp);
        results[name] = json!({"firstMs":first,"p50Ms":times[50],"p95Ms":times[95],"rows":rows,"responseBytes":bytes});
    }
    println!("{}", serde_json::to_string_pretty(&results)?);
    Ok(())
}
