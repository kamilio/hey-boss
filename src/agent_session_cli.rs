use clap::Args;
use serde_json::Value;
use std::{
    io::{self, IsTerminal, Read},
    path::PathBuf,
};

#[derive(Args)]
pub struct Options {
    /// Configured Hey Boss server, or local. Checkout paths belong to that machine.
    #[arg(long, default_value = "local")]
    host: String,
    /// Stable chat identity, reused when reconnecting or resuming.
    #[arg(long)]
    session: String,
    /// JSON stdin supplies action fields; mutations require a stable request_id.
    #[arg(value_parser = ["start", "inspect", "events", "prompt", "queue", "steer", "interrupt", "decide", "input", "goal", "stop"])]
    action: String,
}

impl Options {
    pub fn run(&self) -> io::Result<()> {
        let mut bytes = Vec::new();
        if !io::stdin().is_terminal() {
            io::stdin()
                .take(16 * 1024 * 1024 + 1)
                .read_to_end(&mut bytes)?;
            if bytes.len() > 16 * 1024 * 1024 {
                return Err(io::Error::other("Agent session request exceeds 16 MiB"));
            }
        }
        let request = self.request(&bytes)?;
        // Native chats bind to node IDs. This node's sessions do not need fleet or issue storage.
        let result = if self.host == "local"
            || (request.get("node_id").is_none()
                && hey_boss::issues::identity::machine().is_ok_and(|node| node == self.host))
        {
            let state = std::env::var_os("HEY_BOSS_FLEET_STATE")
                .map(PathBuf::from)
                .or_else(|| {
                    std::env::var_os("HOME")
                        .map(|home| PathBuf::from(home).join(".local/share/hey-boss"))
                })
                .ok_or_else(|| io::Error::other("HOME is missing"))?;
            hey_boss::agent_sessions::request(&state, &std::env::current_exe()?, &request)?
        } else {
            hey_boss::fleet::call(&request).map_err(|error| {
                if error.message == "Unknown supervisor request" {
                    io::Error::other("The running Hey Boss supervisor does not support chat sessions. Upgrade and restart it before using remote chats. Nothing was sent.")
                } else {
                    io::Error::other(error)
                }
            })?
        };
        println!("{result}");
        Ok(())
    }

    fn request(&self, bytes: &[u8]) -> io::Result<Value> {
        let mut request: Value = if bytes.iter().all(u8::is_ascii_whitespace) {
            serde_json::json!({})
        } else {
            serde_json::from_slice(bytes)?
        };
        let object = request
            .as_object_mut()
            .ok_or_else(|| io::Error::other("Supply a JSON object"))?;
        for (key, value) in [
            ("kind", "agent_session"),
            ("host", &self.host),
            ("session", &self.session),
            ("action", &self.action),
        ] {
            if object.contains_key(key) {
                return Err(io::Error::other(format!(
                    "Set {key} through command arguments, not JSON stdin"
                )));
            }
            object.insert(key.into(), value.into());
        }
        Ok(request)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn agent_session_cli_preserves_exact_identity_and_payload() {
        let options = Options {
            host: "build-server".into(),
            session: "chat:α".into(),
            action: "queue".into(),
        };
        let value = options
            .request(br#"{"request_id":"mutation-1","text":"  hello\nworld  "}"#)
            .unwrap();
        assert_eq!(
            value,
            json!({"kind":"agent_session","host":"build-server","session":"chat:α","action":"queue","request_id":"mutation-1","text":"  hello\nworld  "})
        );
        assert_eq!(options.request(b" \n").unwrap()["session"], "chat:α");
        for key in ["kind", "host", "session", "action"] {
            assert!(
                options
                    .request(json!({key:"override"}).to_string().as_bytes())
                    .is_err()
            );
        }
        for invalid in [b"[]".as_slice(), b"null", b"not-json"] {
            assert!(options.request(invalid).is_err());
        }
    }
}
