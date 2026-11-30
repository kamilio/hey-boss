use clap::Args;
use serde_json::Value;
use std::{
    io::{self, Read},
    path::PathBuf,
    sync::{
        Arc,
        atomic::{AtomicBool, Ordering},
    },
};

#[derive(Args)]
pub struct Options {
    /// Owning machine's stable node ID or configured server alias.
    #[arg(long, default_value = "local")]
    host: String,
}
impl Options {
    pub fn run(&self) -> io::Result<()> {
        let mut bytes = Vec::new();
        io::stdin().take(65537).read_to_end(&mut bytes)?;
        if bytes.len() > 65536 {
            return Err(io::Error::other("Title request exceeds 64 KiB"));
        }
        let mut request: Value = serde_json::from_slice(&bytes)?;
        let object = request
            .as_object_mut()
            .ok_or_else(|| io::Error::other("Supply title request JSON"))?;
        if object
            .keys()
            .any(|key| !["threadId", "text", "projectTitle"].contains(&key.as_str()))
        {
            return Err(io::Error::other("Unknown title request field"));
        }
        object.insert("kind".into(), "agent_session".into());
        object.insert("action".into(), "title".into());
        object.insert("host".into(), self.host.clone().into());
        let node = hey_boss::issues::identity::machine().map_err(io::Error::other)?;
        let result = if self.host == "local" || self.host == node {
            let state = std::env::var_os("HEY_BOSS_FLEET_STATE")
                .map(PathBuf::from)
                .or_else(|| {
                    std::env::var_os("HOME")
                        .map(|home| PathBuf::from(home).join(".local/share/hey-boss"))
                })
                .ok_or_else(|| io::Error::other("HOME is missing"))?;
            let cancelled = Arc::new(AtomicBool::new(false));
            let signal = cancelled.clone();
            ctrlc::set_handler(move || {
                signal.store(true, Ordering::Release);
            })
            .map_err(io::Error::other)?;
            hey_boss::agent_titles::request(&state, &node, &request, cancelled)?
        } else {
            hey_boss::fleet::call(&request).map_err(io::Error::other)?
        };
        println!("{result}");
        Ok(())
    }
}
