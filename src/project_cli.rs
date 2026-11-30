//! Explicit project onboarding and configured checkout icons.
use clap::{Args, Subcommand};
use hey_boss::issues::{self, Error, Operation, Request, Result};
use serde_json::{Value, json};
use std::io::{self, IsTerminal, Write};

#[derive(Args)]
pub struct Options {
    #[command(subcommand)]
    action: Action,
    /// Print structured results. Project init requires explicit choices and --yes.
    #[arg(long, global = true)]
    pub json: bool,
}

#[derive(Subcommand)]
enum Action {
    /// Set a configured checkout's icon, or restore automatic favicon discovery.
    Icon {
        /// File path on the owning machine; relative paths start at its checkout.
        #[arg(required_unless_present = "reset", conflicts_with = "reset")]
        path: Option<String>,
        /// Restore automatic favicon discovery and the project initials fallback.
        #[arg(long)]
        reset: bool,
        /// Configured fleet machine; paths are resolved only on that machine.
        #[arg(long, default_value = "local")]
        host: String,
        /// Repository ID, such as github.com/acme/project; defaults to this Git checkout.
        #[arg(long)]
        project: Option<String>,
    },
    /// Choose a project's workflow and review its default prompts.
    #[command(
        after_help = "Run inside a checkout to detect its project, or name a separate project with --project.\nCustom identities are saved in the checkout root's .hey-boss file. Ordinary projects need no file.\nExisting custom prompts are preserved. Ctrl-C or q cancels before saving.\nFor scripts: --yes --prs <true|false> --worktree <true|false>."
    )]
    Init {
        /// Project name or full ID; defaults to this checkout.
        #[arg(long)]
        project: Option<String>,
        /// Authoritative SSH host (also HEY_BOSS_ISSUE_HOST).
        #[arg(long)]
        host: Option<String>,
        /// Deliver changes through pull requests.
        #[arg(long, action = clap::ArgAction::Set)]
        prs: Option<bool>,
        /// Allow dedicated Git worktrees for tasks.
        #[arg(long, action = clap::ArgAction::Set)]
        worktree: Option<bool>,
        /// Allow draft issues; defaults to the saved choice, or true for a new project.
        #[arg(long, action = clap::ArgAction::Set)]
        drafts: Option<bool>,
        /// Allow artifacts; defaults to the saved choice, or true for a new project.
        #[arg(long, action = clap::ArgAction::Set)]
        artifacts: Option<bool>,
        /// Save explicit choices without interactive review.
        #[arg(long, short = 'y')]
        yes: bool,
    },
}

pub fn run(options: &Options) -> Result<()> {
    if let Action::Icon {
        path,
        reset,
        host,
        project,
    } = &options.action
    {
        let project = match project {
            Some(project) => project.clone(),
            None => hey_boss::agents::git_repository_info(
                &std::env::current_dir()?.to_string_lossy(),
            )
            .and_then(|repository| repository.origin)
            .ok_or_else(|| {
                Error::invalid(
                    "Run inside a Git checkout with an origin, or pass --project <repository-id>",
                )
            })?,
        };
        let current = hey_boss::fleet::call(&json!({"kind":"configuration"}))?;
        if !current["document"]["machines"][host]["projects"][&project].is_object() {
            return Err(Error::invalid("Project is not configured on this machine"));
        }
        let saved = hey_boss::fleet::call(
            &json!({"kind":"configuration","revision":current["revision"],"save":true,
            "machine_update":{"action":"project-icon","host":host,"project":project,"icon":path}}),
        )?;
        if options.json {
            println!(
                "{}",
                json!({"ok":true,"host":host,"project":project,"icon":path,"revision":saved["revision"]})
            );
        } else {
            println!(
                "Project icon {} · {project} on {host}",
                if *reset { "reset" } else { "saved" }
            );
        }
        return Ok(());
    }
    let Action::Init {
        project,
        host,
        prs,
        worktree,
        drafts,
        artifacts,
        yes,
    } = &options.action
    else {
        unreachable!()
    };
    let interactive =
        !yes && !options.json && io::stdin().is_terminal() && io::stdout().is_terminal();
    if !interactive && (!yes || prs.is_none() || worktree.is_none()) {
        return Err(Error::invalid(
            "Run project init in a terminal, or pass --yes --prs <true|false> --worktree <true|false>",
        ));
    }
    let cwd = std::env::current_dir()?.canonicalize()?;
    let machine = issues::identity::machine()?;
    let binding = issues::identity::CheckoutBinding::prepare(&cwd, &machine)?;
    let mut request = Request {
        version: 1,
        project: issues::identity::project(&cwd, &machine)?,
        project_override: project.clone().or_else(|| {
            std::env::var("HEY_BOSS_ISSUE_PROJECT")
                .ok()
                .filter(|v| !v.is_empty())
        }),
        actor: Some(issues::identity::resolve(
            Some("human:boss"),
            &machine,
            &cwd,
        )?),
        operation: Operation::ProjectInit { settings: None },
        request_id: None,
    };
    if interactive && request.project_override.is_none() {
        println!();
        line("Project setup · Name");
        line("Enter keeps the detected project. A different name creates a separate project.");
        line("Type q to cancel.");
        let Some(name) = project_name(&request.project.name)? else {
            return cancelled();
        };
        if name != request.project.name {
            request.project_override = Some(name);
        }
    }
    let bind_checkout = request.project_override.is_some();
    let host = host.clone().or_else(|| {
        std::env::var("HEY_BOSS_ISSUE_HOST")
            .ok()
            .filter(|v| !v.is_empty())
    });
    let current = crate::cli_request::execute(&request, host.as_deref(), false)?;
    // Pin the resolved destination for the write, including name aliases.
    request.project = serde_json::from_value(current["project"].clone())?;
    request.project_override = Some(request.project.id.clone());
    let existing = current["version"].as_i64().unwrap_or(0) > 0;
    let mut prs = prs.unwrap_or(current["prs_enabled"] == true);
    let mut worktree = worktree.unwrap_or(current["worktree_enabled"] == true);
    let mut drafts = drafts.unwrap_or(current["drafts_enabled"] == true);
    let mut artifacts = artifacts.unwrap_or(current["artifacts_enabled"] != false);
    if interactive {
        println!();
        line(&format!("Project setup · {}", request.project.name));
        line(&request.project.id);
        line(if binding.is_custom(&request.project) {
            "Checkout identity: local .hey-boss file."
        } else {
            "Checkout identity: repository default; no local file needed."
        });
        if let Some(host) = &host {
            line(&format!("Store: {host}"));
        }
        line(if existing {
            "Existing settings loaded. Custom prompts will be kept."
        } else {
            "Initialize this project to show it in Builder."
        });
        line("Enter keeps the shown choice. Type q to cancel.");
        println!();
        line("1 / 4 · Delivery");
        line("Use pull requests for review, or commit and push to main.");
        let Some(selected) = choice("Use pull requests?", prs)? else {
            return cancelled();
        };
        prs = selected;
        println!();
        line("2 / 4 · Workspace");
        line("Allow a separate Git worktree per task, or use the existing checkout.");
        let Some(selected) = choice("Use worktrees?", worktree)? else {
            return cancelled();
        };
        worktree = selected;
        println!();
        line("3 / 4 · Project resources");
        line(
            "Keep work as drafts until it is ready for agents. Turning this off preserves existing drafts.",
        );
        let Some(selected) = choice("Allow draft issues?", drafts)? else {
            return cancelled();
        };
        drafts = selected;
        let Some(selected) = choice("Allow artifacts?", artifacts)? else {
            return cancelled();
        };
        artifacts = selected;
        println!();
        line("4 / 4 · Prompts and review");
        outline(&current, prs, worktree, false);
        println!();
        line(&format!(
            "Pull requests: {} · Worktrees: {} · Drafts: {}",
            enabled(prs),
            enabled(worktree),
            enabled(drafts)
        ));
        line(&format!("Artifacts: {}", enabled(artifacts)));
        line("Workers are configured separately; saving does not start one.");
        loop {
            match answer("Save project? [Y/n/p = all prompts] ")?.as_deref() {
                Some("" | "y" | "yes") => break,
                Some("n" | "no" | "q" | "quit") | None => return cancelled(),
                Some("p") => outline(&current, prs, worktree, true),
                _ => line("Enter y to save, n to cancel, or p to read all prompts."),
            }
        }
    }
    request.operation = serde_json::from_value(json!({
        "action":"project_init", "settings": { "prs_enabled":prs, "worktree_enabled":worktree,
        "drafts_enabled":drafts, "artifacts_enabled":artifacts, "if_version":current["version"] },
    }))?;
    let result = crate::cli_request::execute(&request, host.as_deref(), false)?;
    if bind_checkout {
        binding.save(&request.project)?;
    }
    if options.json {
        println!("{}", serde_json::to_string(&result)?);
    } else {
        println!();
        line(&format!("Project saved · {}", request.project.name));
        line(&format!(
            "Pull requests: {} · Worktrees: {} · Drafts: {}",
            enabled(prs),
            enabled(worktree),
            enabled(drafts)
        ));
        line(&format!("Artifacts: {}", enabled(artifacts)));
        line("Review configuration and prompts in Builder → Project settings.");
        line("Run hey-boss project init again to change these choices.");
    }
    Ok(())
}

fn enabled(value: bool) -> &'static str {
    if value { "yes" } else { "no" }
}
fn project_name(default: &str) -> Result<Option<String>> {
    loop {
        print!("Project name [{default}]: ");
        io::stdout().flush()?;
        let mut value = String::new();
        if io::stdin().read_line(&mut value)? == 0 {
            return Ok(None);
        }
        let value = value.trim();
        if value.eq_ignore_ascii_case("q") || value.eq_ignore_ascii_case("quit") {
            return Ok(None);
        }
        if value.is_empty() {
            return Ok(Some(default.into()));
        }
        match issues::identifier(value, "Project name", 512) {
            Ok(()) => return Ok(Some(value.into())),
            Err(error) => line(&error.message),
        }
    }
}
fn cancelled() -> Result<()> {
    println!("\nCancelled. Project settings were not changed.");
    Ok(())
}
fn answer(label: &str) -> Result<Option<String>> {
    print!("{label}");
    io::stdout().flush()?;
    let mut value = String::new();
    if io::stdin().read_line(&mut value)? == 0 {
        return Ok(None);
    }
    Ok(Some(value.trim().to_ascii_lowercase()))
}
fn choice(label: &str, default: bool) -> Result<Option<bool>> {
    loop {
        match answer(&format!(
            "{label} {} ",
            if default { "[Y/n]" } else { "[y/N]" }
        ))?
        .as_deref()
        {
            Some("") => return Ok(Some(default)),
            Some("y" | "yes") => return Ok(Some(true)),
            Some("n" | "no") => return Ok(Some(false)),
            Some("q" | "quit") | None => return Ok(None),
            _ => line("Enter y or n, or q to cancel."),
        }
    }
}
fn outline(settings: &Value, prs: bool, worktree: bool, all: bool) {
    println!();
    line(if settings["prompt"] == issues::worker::DEFAULT_PROMPT {
        "Implementation (default)"
    } else {
        "Implementation (custom)"
    });
    line(settings["prompt"].as_str().unwrap_or_default());
    let workspace = if worktree { "worktree" } else { "checkout" };
    let delivery = if prs { "prs" } else { "main" };
    if let Some(sections) = settings["prompt_sections"].as_array() {
        for section in sections {
            let key = section["key"].as_str().unwrap_or_default();
            if !all && ![workspace, delivery, "plan"].contains(&key) {
                continue;
            }
            let custom = settings["prompt_overrides"][key].as_str();
            println!();
            line(&format!(
                "{}{}",
                section["title"].as_str().unwrap_or(key),
                if custom.is_some() {
                    " (custom)"
                } else {
                    " (default)"
                }
            ));
            line(
                custom
                    .or_else(|| settings["prompt_defaults"][key].as_str())
                    .unwrap_or_default(),
            );
        }
    }
}

// Keep previews readable in a narrow terminal and neutralize control characters
// in user-controlled names and saved prompts without modifying their stored text.
fn line(text: &str) {
    let width = crossterm::terminal::size()
        .map(|(cols, _)| usize::from(cols).saturating_sub(1).max(10))
        .unwrap_or(79);
    for paragraph in text.lines() {
        let mut used = 0;
        let mut wrapped = String::new();
        for word in paragraph.split_whitespace() {
            let word: String = word.chars().filter(|c| !c.is_control()).collect();
            let length = word.chars().count();
            if used > 0 && used + 1 + length > width {
                wrapped.push('\n');
                used = 0;
            }
            if used > 0 {
                wrapped.push(' ');
                used += 1;
            }
            for character in word.chars() {
                if used == width {
                    wrapped.push('\n');
                    used = 0;
                }
                wrapped.push(character);
                used += 1;
            }
        }
        println!("{wrapped}");
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use clap::FromArgMatches;
    #[test]
    fn project_icons_cli_requires_path_or_reset_and_preserves_owner_paths() {
        let parse = |args: &[&str]| {
            let matches =
                Options::augment_args(clap::Command::new("project")).try_get_matches_from(args)?;
            Options::from_arg_matches(&matches)
        };
        assert!(parse(&["project", "icon"]).is_err());
        assert!(parse(&["project", "icon", "assets/brand.svg", "--reset"]).is_err());
        let selected = parse(&[
            "project",
            "icon",
            "~/Icons/brand.svg",
            "--host",
            "devbox",
            "--project",
            "github.com/acme/project",
            "--json",
        ])
        .unwrap();
        assert!(selected.json);
        assert!(
            matches!(selected.action,Action::Icon {path:Some(path),reset:false,host,project:Some(project)} if path=="~/Icons/brand.svg" && host=="devbox" && project=="github.com/acme/project")
        );
        let reset = parse(&["project", "icon", "--reset"]).unwrap();
        assert!(
            matches!(reset.action,Action::Icon {path:None,reset:true,host,project:None} if host=="local")
        );
    }
}
