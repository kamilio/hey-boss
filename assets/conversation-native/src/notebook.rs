//! Durable JSON lines for agent messages and result replacements. Compaction changes model context,
//! not the notebook: replay the summary in place of the summarized prefix.
use anyhow::{Context, Result, ensure};
use serde_json::{Value, json};
use std::{
    collections::HashSet,
    fs::{self, File, OpenOptions},
    io::{BufRead, BufReader, ErrorKind, Write},
    os::unix::fs::DirBuilderExt,
    path::Path,
};

pub struct Notebook {
    file: File,
    pub messages: Vec<Value>,
    pub delegations: HashSet<String>,
}

impl Drop for Notebook {
    fn drop(&mut self) {
        // A concurrently spawned child can briefly inherit the descriptor before exec.
        // Release our lock now rather than waiting for every inherited descriptor to close.
        let _ = self.file.unlock();
    }
}

impl Notebook {
    pub fn open(state: &Path, fallback: &Value) -> Result<Self> {
        let path = state.with_extension("jsonl");
        let dir = path.parent().context("Missing notebook directory")?;
        let open = || OpenOptions::new().read(true).append(true).open(&path);
        let file = match open() {
            Ok(f) => f,
            Err(e) if e.kind() == ErrorKind::NotFound => {
                fs::DirBuilder::new()
                    .recursive(true)
                    .mode(0o700)
                    .create(dir)?;
                let seed = if let Some(raw) = crate::context::optional(state)? {
                    serde_json::from_str::<Value>(&raw)?
                        .get_mut("messages")
                        .context("Invalid conversation history")?
                        .take()
                } else if fallback.is_null() {
                    json!([])
                } else {
                    fallback.clone()
                };
                let mut tmp = tempfile::NamedTempFile::new_in(dir)?;
                for msg in seed.as_array().context("Invalid conversation history")? {
                    write_line(tmp.as_file_mut(), msg)?;
                }
                tmp.as_file().sync_all()?;
                match tmp.persist_noclobber(&path) {
                    Ok(_) => File::open(dir)?.sync_all()?,
                    Err(e) if e.error.kind() == ErrorKind::AlreadyExists => (),
                    Err(e) => return Err(e.into()),
                }
                open()?
            }
            Err(e) => return Err(e.into()),
        };
        file.try_lock().context("Conversation is already in use")?;
        let mut messages = Vec::new();
        let mut delegations = HashSet::new();
        let mut pending = HashSet::new();
        let mut reader = BufReader::new(&file);
        let mut line = Vec::new();
        let mut end = 0;
        loop {
            line.clear();
            if reader.read_until(b'\n', &mut line)? == 0 {
                break;
            }
            if line.last() != Some(&b'\n') {
                file.set_len(end)?;
                file.sync_data()?;
                break;
            }
            let mut entry: Value =
                serde_json::from_slice(&line).context("Invalid notebook entry")?;
            if let Some(cut) = entry.get("compact").and_then(Value::as_u64) {
                ensure!(
                    cut > 0 && cut <= messages.len() as u64,
                    "Invalid notebook compaction"
                );
                let summary = entry.get_mut("summary").context("Missing summary")?.take();
                messages.splice(..cut as usize, [summary]);
                pending = pending
                    .into_iter()
                    .filter_map(|i| (i >= cut as usize).then(|| i - cut as usize + 1))
                    .collect();
            } else if let Some(index) = entry.get("resolve").and_then(Value::as_u64) {
                ensure!(
                    index < messages.len() as u64,
                    "Invalid notebook result index"
                );
                let message = &mut messages[index as usize];
                ensure!(message["role"] == "tool", "Invalid notebook result target");
                message["content"] = entry
                    .get_mut("content")
                    .context("Missing result content")?
                    .take();
                pending.remove(&(index as usize));
            } else {
                if let Some(message) = entry.get_mut("pending") {
                    let message = message.take();
                    ensure!(message["role"] == "tool", "Invalid notebook pending result");
                    entry = message;
                    pending.insert(messages.len());
                }
                ensure!(entry["role"].is_string(), "Invalid notebook message");
                if let Some(id) = entry["delegation"].as_str() {
                    delegations.insert(id.to_owned());
                }
                messages.push(entry);
            }
            end += line.len() as u64;
        }
        let mut book = Self {
            file,
            messages,
            delegations,
        };
        // At most the last batch can still be executing at a crash. Never replay it.
        let last = book.messages.iter().rposition(|m| m["role"] != "tool");
        if let Some(i) = last
            && book.messages[i]["role"] == "assistant"
            && let Some(calls) = book.messages[i]["tool_calls"].as_array()
        {
            for call in calls {
                ensure!(
                    call["id"].is_string() && call["function"]["name"].is_string(),
                    "Invalid notebook tool call"
                );
            }
            let missing: Vec<_> = calls.iter().filter(|c| !book.messages[i+1..].iter().any(|r| r["toolCallId"] == c["id"]))
                .map(|c| json!({"role":"tool","toolCallId":c["id"],"name":c["function"]["name"],"content":"Interrupted before the result was saved. The command may have run."})).collect();
            for result in missing {
                book.push(result)?;
            }
        }
        for index in pending {
            book.resolve(index, json!({"status":"interrupted"}).to_string().into())?;
        }
        Ok(book)
    }
    pub fn push(&mut self, msg: Value) -> Result<()> {
        write_line(&mut self.file, &msg)?;
        self.file.sync_data()?;
        if let Some(id) = msg["delegation"].as_str() {
            self.delegations.insert(id.to_owned());
        }
        self.messages.push(msg);
        Ok(())
    }
    pub fn pending(&mut self, id: &str, name: &str) -> Result<usize> {
        let index = self.messages.len();
        let message = json!({"role":"tool","toolCallId":id,"name":name,"content":json!({"status":"running"}).to_string()});
        write_line(&mut self.file, &json!({"pending":message}))?;
        self.file.sync_data()?;
        self.messages.push(message);
        Ok(index)
    }
    pub fn resolve(&mut self, index: usize, content: Value) -> Result<()> {
        let message = self
            .messages
            .get_mut(index)
            .context("Invalid notebook result index")?;
        ensure!(message["role"] == "tool", "Invalid notebook result target");
        write_line(&mut self.file, &json!({"resolve":index,"content":content}))?;
        self.file.sync_data()?;
        message["content"] = content;
        Ok(())
    }
    pub fn compact(&mut self, cut: usize, summary: Value) -> Result<()> {
        ensure!(
            cut > 0 && cut <= self.messages.len(),
            "Invalid notebook compaction"
        );
        write_line(&mut self.file, &json!({"compact":cut,"summary":summary}))?;
        self.file.sync_data()?;
        self.messages.splice(..cut, [summary]);
        Ok(())
    }
}

fn write_line(file: &mut File, value: &Value) -> Result<()> {
    let mut line = serde_json::to_vec(value)?;
    line.push(b'\n');
    file.write_all(&line)?;
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn pending_results_are_replaced_in_place_and_replayed() -> Result<()> {
        let dir = tempfile::tempdir_in(std::env::current_dir()?)?;
        let state = dir.path().join("chat.json");
        let mut book = Notebook::open(&state, &Value::Null)?;
        let one = book.pending("one", "shell")?;
        let two = book.pending("two", "delegate")?;
        assert_eq!((one, two), (0, 1));
        assert_eq!(
            book.messages[one],
            json!({
                "role":"tool", "toolCallId":"one", "name":"shell",
                "content":json!({"status":"running"}).to_string()
            })
        );
        // A completed result can itself report running; only journal markers are pending.
        book.resolve(two, json!(json!({"status":"running"}).to_string()))?;
        book.resolve(one, json!({"output":"done"}))?;
        let expected = book.messages.clone();
        drop(book);

        assert_eq!(Notebook::open(&state, &Value::Null)?.messages, expected);
        assert_eq!(
            fs::read_to_string(state.with_extension("jsonl"))?
                .lines()
                .count(),
            4
        );
        Ok(())
    }

    #[test]
    fn pending_results_recover_once_even_before_later_turns() -> Result<()> {
        let dir = tempfile::tempdir_in(std::env::current_dir()?)?;
        let state = dir.path().join("chat.json");
        let mut book = Notebook::open(&state, &Value::Null)?;
        book.push(json!({"role":"assistant","tool_calls":[
            {"id":"one","function":{"name":"shell"}}
        ]}))?;
        let index = book.pending("one", "shell")?;
        book.push(json!({"role":"user","content":"next"}))?;
        drop(book);

        let book = Notebook::open(&state, &Value::Null)?;
        assert_eq!(book.messages.len(), 3);
        assert_eq!(
            book.messages[index]["content"],
            json!({"status":"interrupted"}).to_string()
        );
        let expected = book.messages.clone();
        drop(book);
        assert_eq!(Notebook::open(&state, &Value::Null)?.messages, expected);
        assert_eq!(
            fs::read_to_string(state.with_extension("jsonl"))?
                .lines()
                .count(),
            4
        );
        Ok(())
    }

    #[test]
    fn replacements_and_pending_recovery_follow_compaction_indices() -> Result<()> {
        let dir = tempfile::tempdir_in(std::env::current_dir()?)?;
        let state = dir.path().join("chat.json");
        let mut book = Notebook::open(&state, &Value::Null)?;
        let old = book.pending("old", "shell")?;
        book.resolve(old, json!("old result"))?;
        book.pending("summarized", "shell")?;
        book.push(json!({"role":"user","content":"next"}))?;
        book.pending("one", "shell")?;
        book.pending("two", "shell")?;
        book.compact(3, json!({"role":"system","content":"summary"}))?;
        book.resolve(1, json!("new result"))?;
        let mut expected = book.messages.clone();
        expected[2]["content"] = json!(json!({"status":"interrupted"}).to_string());
        drop(book);

        assert_eq!(Notebook::open(&state, &Value::Null)?.messages, expected);
        assert_eq!(Notebook::open(&state, &Value::Null)?.messages, expected);
        Ok(())
    }

    #[test]
    fn torn_replacement_recovers_pending_result() -> Result<()> {
        let dir = tempfile::tempdir_in(std::env::current_dir()?)?;
        let state = dir.path().join("chat.json");
        let mut book = Notebook::open(&state, &Value::Null)?;
        book.pending("one", "shell")?;
        book.file.write_all(b"{\"resolve\":0,\"content\":")?;
        drop(book);

        let book = Notebook::open(&state, &Value::Null)?;
        assert_eq!(book.messages.len(), 1);
        assert_eq!(
            book.messages[0]["content"],
            json!({"status":"interrupted"}).to_string()
        );
        let expected = book.messages.clone();
        drop(book);
        assert_eq!(Notebook::open(&state, &Value::Null)?.messages, expected);
        Ok(())
    }

    #[test]
    fn invalid_replacement_does_not_change_the_journal() -> Result<()> {
        let dir = tempfile::tempdir_in(std::env::current_dir()?)?;
        let state = dir.path().join("chat.json");
        let mut book = Notebook::open(&state, &json!([{"role":"user","content":"hello"}]))?;
        let before = fs::read(state.with_extension("jsonl"))?;
        assert!(book.resolve(0, json!("invalid")).is_err());
        assert!(book.resolve(1, json!("invalid")).is_err());
        assert_eq!(fs::read(state.with_extension("jsonl"))?, before);
        Ok(())
    }

    #[test]
    fn partial_tool_turn_recovers_once_after_a_torn_result() -> Result<()> {
        let dir = tempfile::tempdir_in(std::env::current_dir()?)?;
        let state = dir.path().join("chat.json");
        let seed = json!([
            {"role":"assistant","tool_calls":[
                {"id":"one","function":{"name":"shell"}},
                {"id":"two","function":{"name":"shell"}}
            ]},
            {"role":"tool","toolCallId":"one","name":"shell","content":"saved"}
        ]);
        let mut file = File::create(state.with_extension("jsonl"))?;
        for message in seed.as_array().unwrap() {
            write_line(&mut file, message)?;
        }
        file.write_all(b"{\"role\":\"tool\",\"toolCallId\":\"two\"")?;
        drop(file);

        let book = Notebook::open(&state, &Value::Null)?;
        assert_eq!(book.messages.len(), 3);
        assert_eq!(book.messages[1], seed[1]);
        assert_eq!(book.messages[2]["toolCallId"], "two");
        let recovered = book.messages.clone();
        drop(book);
        assert_eq!(Notebook::open(&state, &Value::Null)?.messages, recovered);
        Ok(())
    }

    #[test]
    fn malformed_batch_does_not_persist_recovery_results() -> Result<()> {
        let dir = tempfile::tempdir_in(std::env::current_dir()?)?;
        let state = dir.path().join("chat.json");
        let seed = json!([{"role":"assistant","tool_calls":[
            {"id":"valid","function":{"name":"shell"}},
            {"function":{"name":"shell"}}
        ]}]);
        assert!(Notebook::open(&state, &seed).is_err());
        let contents = fs::read_to_string(state.with_extension("jsonl"))?;
        assert_eq!(contents.lines().count(), 1);
        assert_eq!(serde_json::from_str::<Value>(contents.trim())?, seed[0]);
        Ok(())
    }

    #[test]
    fn user_tool_calls_do_not_generate_results() -> Result<()> {
        let dir = tempfile::tempdir_in(std::env::current_dir()?)?;
        let state = dir.path().join("chat.json");
        let seed = json!([{"role":"user","content":"hello","tool_calls":[
            {"id":"one","function":{"name":"shell"}}
        ]}]);
        assert_eq!(
            Notebook::open(&state, &seed)?.messages,
            seed.as_array().unwrap().clone()
        );
        Ok(())
    }
}
