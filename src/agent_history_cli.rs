use clap::Args;
use serde_json::Value;
use std::{
    io::{self, IsTerminal, Read},
    path::PathBuf,
};

#[derive(Args)]
pub struct Options {
    /// Owning machine's stable node ID or configured server alias.
    #[arg(long, default_value = "local")]
    host: String,
    /// JSON stdin supplies provider and discovery cursor or source read fields.
    #[arg(value_parser=["list","read"])]
    action: String,
}
impl Options {
    pub fn run(&self) -> io::Result<()> {
        if io::stdin().is_terminal() {
            return Err(io::Error::other(
                "Supply provider history request JSON on stdin",
            ));
        }
        let mut bytes = vec![];
        io::stdin().take(16_385).read_to_end(&mut bytes)?;
        if bytes.len() > 16_384 {
            return Err(io::Error::other("History request exceeds 16 KiB"));
        }
        let mut request: Value = serde_json::from_slice(&bytes)?;
        let object = request
            .as_object_mut()
            .ok_or_else(|| io::Error::other("Supply a history request JSON object"))?;
        if object.keys().any(|key| {
            !matches!(
                key.as_str(),
                "provider"
                    | "cursor"
                    | "path"
                    | "device"
                    | "inode"
                    | "offset"
                    | "length"
                    | "minimum_length"
                    | "anchor"
            )
        }) {
            return Err(io::Error::other("Unknown history request field"));
        }
        object.insert("kind".into(), "agent_session".into());
        object.insert("action".into(), format!("history_{}", self.action).into());
        object.insert("host".into(), self.host.clone().into());
        let node = hey_boss::issues::identity::machine().map_err(io::Error::other)?;
        let result = if self.host == "local" || self.host == node {
            let home = std::env::var_os("HOME")
                .map(PathBuf::from)
                .ok_or_else(|| io::Error::other("HOME is missing"))?;
            let state = std::env::var_os("HEY_BOSS_FLEET_STATE")
                .map(PathBuf::from)
                .unwrap_or_else(|| home.join(".local/share/hey-boss"));
            hey_boss::agent_history::request(&home, &state, &node, &request)?
        } else {
            hey_boss::fleet::call(&request).map_err(io::Error::other)?
        };
        println!("{result}");
        Ok(())
    }
}
