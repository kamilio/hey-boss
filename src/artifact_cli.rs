use clap::{Args, Subcommand};
use hey_boss::{
    artifacts::Operation,
    issues::{self, Error, Result},
};
use serde_json::Value;
use std::{io::Read, path::PathBuf};

#[derive(Args)]
pub struct Options {
    #[arg(long, global = true)]
    project: Option<String>,
    #[arg(long, global = true)]
    host: Option<String>,
    #[arg(long, global = true)]
    agent: Option<String>,
    #[arg(long, global = true)]
    pub json: bool,
    #[arg(long, global = true)]
    request_id: Option<String>,
    /// Hey Boss web origin for copyable links.
    #[arg(long, global = true, value_parser = web_origin, default_value = "http://hey-boss.test")]
    web_base: reqwest::Url,
    #[command(subcommand)]
    action: Action,
}
#[derive(Args)]
struct Text {
    /// Markdown or HTML source, or '-' for stdin.
    #[arg(long, conflicts_with = "file")]
    body: Option<String>,
    /// Import UTF-8 Markdown or HTML; local Markdown links are rehosted. '-' reads stdin.
    #[arg(long, conflicts_with = "body")]
    file: Option<PathBuf>,
}
impl Text {
    fn read(&self) -> Result<Option<String>> {
        let mut bytes = Vec::new();
        if self.body.as_deref() == Some("-")
            || self.file.as_deref() == Some(std::path::Path::new("-"))
        {
            std::io::stdin()
                .take(issues::BODY_LIMIT as u64 + 1)
                .read_to_end(&mut bytes)?;
        } else if let Some(path) = &self.file {
            use std::os::unix::fs::OpenOptionsExt;
            let file = std::fs::OpenOptions::new()
                .read(true)
                .custom_flags(libc::O_NONBLOCK)
                .open(path)?;
            if !file.metadata()?.is_file() {
                return Err(Error::invalid("Document must be a regular file"));
            }
            file.take(issues::BODY_LIMIT as u64 + 1)
                .read_to_end(&mut bytes)?;
        } else {
            return Ok(self.body.clone());
        }
        if bytes.len() > issues::BODY_LIMIT {
            return Err(Error::invalid("Document exceeds 1 MiB"));
        }
        Ok(Some(
            String::from_utf8(bytes).map_err(|_| Error::invalid("Document must be UTF-8"))?,
        ))
    }
}
#[derive(Args)]
struct Target {
    #[arg(long)]
    issue: Option<i64>,
}
#[derive(Subcommand)]
enum Action {
    /// Execute one artifact operation read as JSON from stdin.
    Rpc,
    /// List configured Markdown publishers.
    Providers,
    /// Publish saved Markdown and remember its external link.
    Share {
        id: String,
        #[arg(long)]
        provider: String,
        /// Link an existing document and replace its content.
        #[arg(long)]
        link: Option<String>,
        /// Upload future saved edits automatically (defaults to provider config).
        #[arg(long, action = clap::ArgAction::Set)]
        auto_sync: Option<bool>,
        /// Access for a new publication (defaults to provider config).
        #[arg(long, value_parser = ["private", "organization"])]
        audience: Option<String>,
    },
    /// Upload pending changes to saved external publications.
    Sync {
        id: String,
    },
    List {
        #[arg(long)]
        query: Option<String>,
        #[arg(long)]
        archived: bool,
        #[arg(long, default_value = "0")]
        offset: usize,
    },
    View {
        id: String,
    },
    /// Export saved Markdown to stdout or a new file.
    Export {
        id: String,
        /// Write a new Markdown file; existing files are never overwritten.
        #[arg(long, conflicts_with = "json")]
        output: Option<PathBuf>,
    },
    Create {
        #[arg(long)]
        title: String,
        /// Document icon: emoji, image URL, or Notion custom emoji URI.
        #[arg(long)]
        icon: Option<String>,
        #[command(flatten)]
        text: Text,
        #[command(flatten)]
        target: Target,
    },
    /// Open the native Liquid Glass Artifact and Markdown editor on macOS.
    Open {
        /// Artifact ID to open (omit to open the library or create with --new).
        id: Option<String>,
        /// Start a new artifact in the native editor.
        #[arg(long, conflicts_with_all = ["id", "file"])]
        new: bool,
        /// Initial title for a new artifact.
        #[arg(long)]
        title: Option<String>,
        /// Local Markdown or HTML file path to open in the native editor.
        #[arg(long, conflicts_with_all = ["id", "new", "title", "issue"])]
        file: Option<PathBuf>,
        #[command(flatten)]
        target: Target,
    },
    Edit {
        id: String,
        #[arg(long)]
        title: Option<String>,
        /// Document icon; an empty value removes it.
        #[arg(long)]
        icon: Option<String>,
        #[command(flatten)]
        text: Text,
        #[arg(long, hide = true)]
        if_version: Option<i64>,
        /// Open this artifact in the native Liquid Glass editor on macOS.
        #[arg(long, conflicts_with_all = ["title", "icon", "body", "file", "if_version"])]
        native: bool,
    },
    Archive {
        id: String,
        #[arg(long, hide = true, default_value_t = 0)]
        if_version: i64,
    },
    Restore {
        id: String,
        #[arg(long, hide = true, default_value_t = 0)]
        if_version: i64,
    },
    /// Permanently delete a document, its comments, links and attached files.
    Delete {
        id: String,
        #[arg(long, hide = true, default_value_t = 0)]
        if_version: i64,
    },
    Comment {
        id: String,
        #[arg(long)]
        body: String,
        /// Override the agent comment limit of 2 lines and 300 characters.
        #[arg(long)]
        allow_long_comment: bool,
        #[arg(long)]
        quote: Option<String>,
        #[arg(long)]
        parent: Option<i64>,
    },
    Resolve {
        id: String,
        comment_id: i64,
        #[arg(long)]
        reopen: bool,
    },
    Link {
        id: String,
        #[command(flatten)]
        target: Target,
    },
    Unlink {
        id: String,
        #[command(flatten)]
        target: Target,
    },
    Links {
        #[command(flatten)]
        target: Target,
    },
}
fn web_origin(input: &str) -> std::result::Result<reqwest::Url, &'static str> {
    let invalid = "Expected an HTTP or HTTPS origin without credentials, path, query, or fragment";
    let url = reqwest::Url::parse(input).map_err(|_| invalid)?;
    if !matches!(url.scheme(), "http" | "https")
        || !url.username().is_empty()
        || url.password().is_some()
        || url.path() != "/"
        || url.query().is_some()
        || url.fragment().is_some()
    {
        return Err(invalid);
    }
    Ok(url)
}

fn add_web_url(doc: &mut Value, base: &reqwest::Url, project: &str, host: Option<&str>) {
    let Some(id) = doc["id"].as_str() else { return };
    let mut url = base.clone();
    url.set_path("/artifacts");
    url.query_pairs_mut()
        .append_pair("project", project)
        .append_pair("artifact", id);
    if let Some(host) = host {
        url.query_pairs_mut().append_pair("host", host);
    }
    let fragment = url.query().unwrap().to_owned();
    url.set_query(None);
    url.set_fragment(Some(&fragment));
    doc["url"] = Value::String(url.into());
}
pub fn run(options: &Options) -> Result<()> {
    let open_native = match &options.action {
        Action::Open {
            id,
            new,
            title,
            file,
            target,
        } => Some((id.clone(), *new, title.clone(), file.clone(), target.issue)),
        Action::Edit {
            id,
            title,
            icon,
            text,
            if_version,
            native,
        } if *native
            || (if_version.is_none()
                && title.is_none()
                && icon.is_none()
                && text.body.is_none()
                && text.file.is_none()) =>
        {
            Some((
                Some(id.clone()),
                false,
                title.clone(),
                text.file.clone(),
                None,
            ))
        }
        _ => None,
    };
    if let Some((id, new, title, file, issue)) = open_native {
        let cwd = std::env::current_dir()?.canonicalize()?;
        let machine = issues::identity::machine()?;
        let default_project = issues::identity::project(&cwd, &machine)?;
        let project = options
            .project
            .clone()
            .or_else(|| std::env::var("HEY_BOSS_ISSUE_PROJECT").ok())
            .unwrap_or(default_project.id);
        let host = options.host.clone().or_else(|| {
            std::env::var("HEY_BOSS_ISSUE_HOST")
                .ok()
                .filter(|h| !h.is_empty())
        });
        let file_path = file.map(|p| {
            if p.is_absolute() { p } else { cwd.join(p) }
                .to_string_lossy()
                .into_owned()
        });
        let value = hey_boss::notices::execute(&hey_boss::notices::Action::OpenArtifact {
            project,
            id: if new { None } else { id },
            host,
            title: title.or_else(|| new.then(|| String::from("Untitled artifact"))),
            body: None,
            issue,
            file: file_path,
            skill_session: None,
        })?;
        if options.json {
            println!("{}", serde_json::to_string(&value)?);
        } else {
            println!("Opened native Artifact & Markdown editor");
        }
        return Ok(());
    }
    let op = match &options.action {
        Action::Providers => Operation::Providers,
        Action::Share {
            id,
            provider,
            link,
            auto_sync,
            audience,
        } => Operation::Share {
            id: id.clone(),
            provider: provider.clone(),
            link: link.clone(),
            auto_sync: *auto_sync,
            audience: audience.clone(),
        },
        Action::Sync { id } => Operation::Sync { id: id.clone() },
        Action::Rpc => {
            use std::io::Read;
            let mut raw = String::new();
            std::io::stdin()
                .take(issues::WIRE_LIMIT as u64 + 1)
                .read_to_string(&mut raw)?;
            if raw.len() > issues::WIRE_LIMIT {
                return Err(issues::Error::invalid("Artifact request is too large"));
            }
            serde_json::from_str(&raw)?
        }
        Action::Open { .. } => unreachable!(),
        Action::List {
            query,
            archived,
            offset,
            ..
        } => Operation::List {
            query: query.clone(),
            archived: *archived,
            offset: *offset,
        },
        Action::View { id, .. } | Action::Export { id, .. } => Operation::View { id: id.clone() },
        Action::Create {
            title,
            icon,
            text,
            target,
        } => Operation::Create {
            title: title.clone(),
            icon: icon.clone(),
            body: text.read()?.unwrap_or_default(),
            issue: target.issue,
        },
        Action::Edit {
            id,
            title,
            icon,
            text,
            if_version,
            ..
        } => Operation::Edit {
            id: id.clone(),
            title: title.clone(),
            icon: icon.clone(),
            body: text.read()?,
            if_version: if_version.unwrap_or(0),
        },
        Action::Archive { id, if_version } | Action::Restore { id, if_version } => {
            Operation::Archive {
                id: id.clone(),
                archived: matches!(options.action, Action::Archive { .. }),
                if_version: *if_version,
            }
        }
        Action::Delete { id, if_version } => Operation::Delete {
            id: id.clone(),
            if_version: *if_version,
        },
        Action::Comment {
            id,
            body,
            quote,
            parent,
            allow_long_comment,
        } => Operation::Comment {
            id: id.clone(),
            body: body.clone(),
            allow_long_comment: *allow_long_comment,
            quote: quote.clone(),
            prefix: None,
            suffix: None,
            parent: *parent,
        },
        Action::Resolve {
            id,
            comment_id,
            reopen,
        } => Operation::Resolve {
            id: id.clone(),
            comment_id: *comment_id,
            resolved: !*reopen,
        },
        Action::Link { id, target } => Operation::Link {
            id: id.clone(),
            issue: target.issue,
        },
        Action::Unlink { id, target } => Operation::Unlink {
            id: id.clone(),
            issue: target.issue,
        },
        Action::Links { target } => Operation::Links {
            issue: target.issue,
        },
    };
    let text = match &options.action {
        Action::Create { text, .. } | Action::Edit { text, .. } => Some(text),
        _ => None,
    };
    let source = match &op {
        Operation::Create { body, .. }
        | Operation::Edit {
            body: Some(body), ..
        } => Some(body),
        _ => None,
    };
    let files = if let Some(source) = source.filter(|_| !matches!(options.action, Action::Rpc)) {
        let cwd = std::env::current_dir()?;
        let base = text
            .and_then(|text| text.file.as_deref())
            .filter(|path| *path != std::path::Path::new("-"))
            .and_then(|path| path.parent())
            .unwrap_or(&cwd);
        hey_boss::artifacts::import::collect(source, base)?
    } else {
        Vec::new()
    };
    let creating = matches!(op, Operation::Create { .. });
    let op = if files.is_empty() {
        op
    } else {
        Operation::Import {
            operation: Box::new(op),
            files,
        }
    };
    if matches!(options.action, Action::Rpc) {
        op.validate()?;
    }
    let cwd = std::env::current_dir()?.canonicalize()?;
    let machine = issues::identity::machine()?;
    let mut actor = if op.writes() {
        Some(issues::identity::resolve(
            options.agent.as_deref(),
            &machine,
            &cwd,
        )?)
    } else {
        None
    };
    if creating && let Some(actor) = actor.as_mut() {
        issues::identity::creation_context(actor);
    } else if let Some(actor) = actor.as_mut() {
        issues::identity::model_context(actor);
    }
    let request = issues::Request {
        version: 1,
        project: issues::identity::project(&cwd, &machine)?,
        project_override: options
            .project
            .clone()
            .or_else(|| std::env::var("HEY_BOSS_ISSUE_PROJECT").ok()),
        actor,
        operation: issues::Operation::Artifact { operation: op },
        request_id: options.request_id.clone(),
    };
    let host = options.host.clone().or_else(|| {
        std::env::var("HEY_BOSS_ISSUE_HOST")
            .ok()
            .filter(|h| !h.is_empty())
    });
    let mut value = crate::cli_request::execute(&request, host.as_deref(), false)?;
    if !matches!(options.action, Action::Rpc | Action::Export { .. }) {
        if let Some(project) = value["project"]["id"].as_str().map(str::to_owned) {
            if let Some(doc) = value.get_mut("artifact") {
                add_web_url(doc, &options.web_base, &project, host.as_deref());
            } else if let Some(docs) = value["artifacts"].as_array_mut() {
                for doc in docs {
                    add_web_url(doc, &options.web_base, &project, host.as_deref());
                }
            }
        }
    }
    if matches!(options.action, Action::Sync { .. }) {
        if let Some(publication) = value["artifact"]["publications"]
            .as_array()
            .and_then(|rows| rows.iter().find(|p| p["error"].is_string()))
        {
            return Err(Error::new(
                "sync_failed",
                publication["error"].as_str().unwrap(),
            ));
        }
    }
    if matches!(options.action, Action::Export { .. }) {
        let body = value["artifact"]["body"].as_str().unwrap();
        if let Action::Export {
            output: Some(path), ..
        } = &options.action
        {
            use std::io::Write;
            use std::os::unix::fs::OpenOptionsExt;
            let mut file = std::fs::OpenOptions::new()
                .write(true)
                .create_new(true)
                .mode(0o600)
                .open(path)?;
            file.write_all(body.as_bytes())?;
        } else {
            print!("{body}");
        }
    } else if options.json {
        println!("{}", serde_json::to_string(&value)?);
    } else if let Some(providers) = value["providers"].as_array() {
        for p in providers {
            println!(
                "{} · {} · {}",
                p["name"].as_str().unwrap(),
                p["audience"].as_str().unwrap(),
                if p["auto_sync"] == true {
                    "Automatic"
                } else {
                    "Manual"
                }
            );
        }
    } else if let Some(id) = value["deleted"].as_str() {
        println!("Permanently deleted {id}");
    } else if let Some(doc) = value.get("artifact") {
        println!(
            "{} · {} · revision {}{}{}\n\n{}",
            doc["id"].as_str().unwrap(),
            doc["title"].as_str().unwrap(),
            doc["version"],
            if doc["archived"] == true {
                " · archived"
            } else {
                ""
            },
            doc["url"]
                .as_str()
                .map_or_else(String::new, |url| format!("\n{url}")),
            doc["body"].as_str().unwrap()
        );
        if let Some(icon) = doc["icon"].as_str().filter(|icon| !icon.is_empty()) {
            println!("\nIcon: {icon}");
        }
        for p in doc["publications"].as_array().into_iter().flatten() {
            println!(
                "\n{} · {} · {}\n{}",
                p["provider"].as_str().unwrap(),
                if p["synced"] == true {
                    "Up to date"
                } else {
                    "Changes pending"
                },
                if p["auto_sync"] == true {
                    "Automatic"
                } else {
                    "Manual"
                },
                p["url"].as_str().unwrap_or("")
            );
            if let Some(error) = p["error"].as_str() {
                eprintln!("{error}");
            }
        }
    } else {
        for doc in value["artifacts"].as_array().unwrap() {
            println!(
                "{}  {}{}",
                doc["id"].as_str().unwrap(),
                doc["title"].as_str().unwrap(),
                if doc["archived"] == true {
                    " (archived)"
                } else {
                    ""
                }
            );
            if let Some(url) = doc["url"].as_str() {
                println!("{url}");
            }
        }
        if value["more"] == Value::Bool(true) {
            println!("More results: use --offset for the next page");
        }
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn web_url_encodes_project_and_ssh_host_in_fragment() {
        let mut doc = serde_json::json!({"id":"a-example"});
        let base = web_origin("http://hey-boss.test").unwrap();
        add_web_url(&mut doc, &base, "named:Design & QA", Some("user@remote"));
        assert_eq!(
            doc["url"],
            "http://hey-boss.test/artifacts#project=named%3ADesign+%26+QA&artifact=a-example&host=user%40remote"
        );
    }
}
