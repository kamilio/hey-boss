//! JSON lines between the native conversation window and its owned Codex thread.
use hey_boss::agent_runtime::{AgentSession, Event, Launch, Provider, SessionRef, TurnStatus};
use serde::Deserialize;
use std::io::{self, BufRead, Write};
use std::sync::mpsc;
use std::time::Duration;

#[derive(Deserialize)]
#[serde(untagged, deny_unknown_fields)]
enum Input {
    Turn { turn: String },
    Suggest { suggest: String },
}

pub fn run(provider: Provider, resume: Option<String>) -> io::Result<()> {
    let (tx, rx) = mpsc::sync_channel(4);
    std::thread::spawn(move || {
        for line in io::stdin().lock().lines() {
            if tx.send(line).is_err() {
                break;
            }
        }
    });
    let launch = Launch {
        provider,
        cwd: std::env::current_dir()?,
        binary: None,
        model: None,
        resume: resume.map(|id| SessionRef {
            provider,
            id,
            path: None,
            model: None,
        }),
        env: Default::default(),
        output_schema: None,
        codex_execution: Default::default(),
    };
    let mut session = AgentSession::launch_with_codex_config(
        launch,
        (provider == Provider::Codex).then(|| serde_json::json!({"model_verbosity":"low"})),
    )?;
    let mut out = io::stdout().lock();
    let mut active = false;
    let mut pending_session = None;
    let mut completed_turn: Option<String> = None;
    let mut suggestion: Option<(String, std::time::Instant)> = None;
    loop {
        if suggestion
            .as_ref()
            .is_some_and(|(_, deadline)| std::time::Instant::now() >= *deadline)
        {
            let (id, _) = suggestion.take().unwrap();
            let _ = session.cancel_suggestion(&format!("suggestion-{id}"));
            serde_json::to_writer(
                &mut out,
                &serde_json::json!({"Suggestion":{"message":id,"text":""}}),
            )?;
            writeln!(out)?;
            out.flush()?;
        }
        let input = if active || suggestion.is_some() {
            rx.try_recv()
        } else {
            rx.recv().map_err(|_| mpsc::TryRecvError::Disconnected)
        };
        match input {
            Ok(line) => match serde_json::from_str::<Input>(&line?)? {
                Input::Turn { turn } => {
                    if let Some((id, _)) = suggestion.take() {
                        let _ = session.cancel_suggestion(&format!("suggestion-{id}"));
                    }
                    completed_turn = None;
                    if let Some(active_turn) = session.state().turn {
                        session.steer(&active_turn, &turn)?;
                    } else {
                        session.prompt(&turn, None)?;
                    }
                    active = true;
                    pending_session = session.state().session;
                }
                Input::Suggest { suggest } => {
                    if !active && let Some(turn) = &completed_turn {
                        if session
                            .suggest_next_message(turn, &format!("suggestion-{suggest}"))
                            .is_ok()
                        {
                            suggestion = Some((
                                suggest,
                                std::time::Instant::now() + Duration::from_secs(30),
                            ));
                        }
                    }
                }
            },
            Err(mpsc::TryRecvError::Disconnected) => {
                if active {
                    let _ = session.interrupt();
                }
                return session.stop();
            }
            Err(mpsc::TryRecvError::Empty) => {}
        }
        if let Some(event) = session.receive(Duration::from_millis(40))? {
            if let Event::Other(value) = &event
                && let Some((id, _)) = &suggestion
                && value["id"].as_str() == Some(format!("suggestion-{id}").as_str())
            {
                let text = value["result"]["text"]
                    .as_str()
                    .map(str::trim)
                    .filter(|text| {
                        !text.is_empty()
                            && text.chars().count() <= 240
                            && !text.chars().any(char::is_control)
                    })
                    .unwrap_or_default();
                serde_json::to_writer(
                    &mut out,
                    &serde_json::json!({"Suggestion":{"message":id,"text":text}}),
                )?;
                writeln!(out)?;
                out.flush()?;
                suggestion = None;
                continue;
            }
            let recorded = matches!(&event, Event::Other(v) if v["method"] == "item/completed" && v["params"]["item"]["type"] == "userMessage");
            match event {
                Event::TurnCompleted {
                    ref status, ref id, ..
                } => {
                    active = false;
                    if status == &TurnStatus::Completed {
                        completed_turn = Some(id.clone());
                    }
                    if status != &TurnStatus::Completed {
                        pending_session = None;
                    }
                }
                Event::TextDelta { .. }
                | Event::Message { .. }
                | Event::Approval { .. }
                | Event::RequestCancelled { .. }
                | Event::ToolStarted { .. }
                | Event::ToolCompleted { .. } => {}
                Event::Input { .. } => {
                    return Err(io::Error::other(
                        "This tool requires an interactive input that voice chat cannot provide.",
                    ));
                }
                _ if recorded => {}
                _ => continue,
            }
            // A thread ID from turn/start can still point at an empty rollout.
            // A user item or actual reply/tool output proves this turn started.
            if let Some(reference) = pending_session.take() {
                let mut notice = serde_json::to_value(Event::Session(reference))?;
                notice["Session"]["accepted"] = true.into();
                serde_json::to_writer(&mut out, &notice)?;
                writeln!(out)?;
            }
            if !recorded {
                serde_json::to_writer(&mut out, &event)?;
                writeln!(out)?;
            }
            out.flush()?;
        }
    }
}
