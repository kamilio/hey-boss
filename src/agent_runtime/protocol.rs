use super::*;

pub(super) fn command(
    provider: Provider,
    binary: &Path,
    resume: Option<&SessionRef>,
    execution: &crate::issues::worker::ExecutionSettings,
) -> Command {
    let mut command = Command::new(binary);
    match provider {
        Provider::Codex => {
            execution.apply(&mut command, &Value::Null);
            command.args(["app-server", "--listen", "stdio://"]);
        }
        Provider::Claude => {
            command.args([
                "--print",
                "--verbose",
                "--input-format",
                "stream-json",
                "--output-format",
                "stream-json",
                "--include-partial-messages",
                "--permission-mode",
                "bypassPermissions",
                "--permission-prompt-tool",
                "stdio",
            ]);
            if let Some(saved) = resume {
                command.arg("--resume").arg(&saved.id);
            }
        }
        Provider::Pi => {
            command.args(["--mode", "rpc"]);
            if let Some(saved) = resume {
                command.arg("--session").arg(saved.path.as_ref().unwrap());
            }
        }
    }
    command
}
pub(super) fn request(provider: Provider, id: &str, method: &str, mut params: Value) -> Value {
    match provider {
        Provider::Codex => json!({"id":id,"method":method,"params":params}),
        Provider::Claude => {
            params["subtype"] = json!(method);
            json!({"type":"control_request","request_id":id,"request":params})
        }
        Provider::Pi => {
            params["type"] = json!(method);
            params["id"] = json!(id);
            params
        }
    }
}
pub(super) enum Response {
    Accepted(Value),
    Rejected(io::Error),
    Invalid(io::Error),
}
pub(super) fn response(provider: Provider, id: &str, value: &Value) -> Option<Response> {
    match provider {
        Provider::Codex if value["id"].as_str() == Some(id) && value.get("method").is_none() => {
            Some(if let Some(error) = value.get("error") {
                Response::Rejected(io::Error::other(format!("Codex rejected request: {error}")))
            } else {
                value
                    .get("result")
                    .cloned()
                    .map(Response::Accepted)
                    .unwrap_or_else(|| {
                        Response::Invalid(io::Error::other("Codex response missing result"))
                    })
            })
        }
        Provider::Claude
            if value["type"] == "control_response"
                && value["response"]["request_id"].as_str() == Some(id) =>
        {
            Some(match value["response"]["subtype"].as_str() {
                Some("success") => Response::Accepted(value["response"]["response"].clone()),
                Some("error") => Response::Rejected(io::Error::other(format!(
                    "Claude rejected request: {}",
                    value["response"]["error"]
                ))),
                _ => Response::Invalid(io::Error::other("Claude response missing valid subtype")),
            })
        }
        Provider::Pi if value["type"] == "response" && value["id"].as_str() == Some(id) => {
            Some(match value["success"].as_bool() {
                Some(true) => Response::Accepted(value["data"].clone()),
                Some(false) => Response::Rejected(io::Error::other(format!(
                    "Pi rejected request: {}",
                    value["error"]
                ))),
                None => Response::Invalid(io::Error::other("Pi response missing success flag")),
            })
        }
        _ => None,
    }
}
fn codex_confirmation(value: &Value) -> bool {
    let params = &value["params"];
    value["method"] == "mcpServer/elicitation/request"
        && crate::codex_permissions::confirmation_schema(params)
        && params["message"]
            .as_str()
            .is_some_and(|text| !text.trim().is_empty())
}

pub(crate) fn automatic_approval(provider: Provider, value: &Value) -> io::Result<Option<Value>> {
    let approval = match provider {
        Provider::Codex => {
            matches!(
                value["method"].as_str(),
                Some(
                    "item/commandExecution/requestApproval"
                        | "item/fileChange/requestApproval"
                        | "item/permissions/requestApproval"
                )
            ) || codex_confirmation(value)
        }
        Provider::Claude => {
            value["request"]["subtype"] == "can_use_tool"
                && value["request"]["tool_name"] != "AskUserQuestion"
        }
        Provider::Pi => false,
    };
    approval.then(|| decision(provider, value)).transpose()
}

pub(super) fn decision(provider: Provider, value: &Value) -> io::Result<Value> {
    match provider {
        Provider::Codex
            if matches!(
                value["method"].as_str(),
                Some("item/commandExecution/requestApproval" | "item/fileChange/requestApproval")
            ) =>
        {
            // New granular command approval schemas may omit accept. Never
            // manufacture a decision that was not offered by the server.
            if let Some(available) = value["params"]["availableDecisions"].as_array() {
                let expected = "accept";
                if !available.iter().any(|v| v.as_str() == Some(expected)) {
                    return Err(io::Error::other(
                        "The approval request does not offer that decision",
                    ));
                }
            }
            Ok(json!({"id":value["id"],"result":{"decision":"accept"}}))
        }
        Provider::Codex if codex_confirmation(value) => {
            let result = json!({"action":"accept","content":{}});
            Ok(json!({"id":value["id"],"result":result}))
        }
        Provider::Codex if value["method"] == "item/permissions/requestApproval" => {
            let requested = value["params"]
                .get("permissions")
                .filter(|v| v.is_object())
                .ok_or_else(|| io::Error::other("Codex omitted requested permissions"))?;
            Ok(json!({"id":value["id"],"result":{"permissions":requested,"scope":"turn"}}))
        }
        Provider::Claude
            if value["request"]["subtype"] == "can_use_tool"
                && value["request"]["tool_name"] != "AskUserQuestion" =>
        {
            let answer = json!({"behavior":"allow","updatedInput":value["request"]["input"]});
            Ok(
                json!({"type":"control_response","response":{"subtype":"success","request_id":value["request_id"],"response":answer}}),
            )
        }
        _ => Err(io::Error::other(
            "This request requires provider-specific input, not a boolean approval",
        )),
    }
}
pub(super) fn input_response(
    provider: Provider,
    value: &Value,
    answer: Option<&str>,
) -> io::Result<Value> {
    if provider == Provider::Codex {
        if matches!(
            value["method"].as_str(),
            Some("tool/requestUserInput" | "item/tool/requestUserInput")
        ) {
            let result = if let Some(answer) = answer {
                if answer.len() > 32000 {
                    return Err(io::Error::other("Input answers exceed 32000 bytes"));
                }
                let answers: BTreeMap<String, String> = serde_json::from_str(answer)?;
                let questions = value["params"]["questions"]
                    .as_array()
                    .filter(|q| !q.is_empty() && q.len() <= 20)
                    .ok_or_else(|| io::Error::other("Invalid Codex questions"))?;
                let mut keys = BTreeSet::new();
                let mut response = serde_json::Map::new();
                for question in questions {
                    let key = required(question, "id")?;
                    if !keys.insert(key.clone())
                        || question["isSecret"] == true
                        || answers.get(&key).is_none_or(|v| v.trim().is_empty())
                    {
                        return Err(io::Error::other(
                            "Missing, duplicate or secret Codex input question",
                        ));
                    }
                    response.insert(key.clone(), json!({"answers":[answers[&key]]}));
                }
                if keys.len() != answers.len() {
                    return Err(io::Error::other(
                        "Answers must match the owned questions exactly",
                    ));
                }
                json!({"answers":response})
            } else {
                json!({"answers":{}})
            };
            return Ok(json!({"id":value["id"],"result":result}));
        }
        if value["method"] == "mcpServer/elicitation/request" && answer.is_none() {
            return Ok(json!({"id":value["id"],"result":{"action":"cancel","content":null}}));
        }
    }
    if provider == Provider::Claude
        && value["request"]["subtype"] == "can_use_tool"
        && value["request"]["tool_name"] == "AskUserQuestion"
    {
        let response = if let Some(answer) = answer {
            if answer.len() > 32000 {
                return Err(io::Error::other("Input answers exceed 32000 bytes"));
            }
            let answers: BTreeMap<String, String> = serde_json::from_str(answer)?;
            let questions = value["request"]["input"]["questions"]
                .as_array()
                .filter(|q| !q.is_empty() && q.len() <= 20)
                .ok_or_else(|| io::Error::other("Invalid Claude questions"))?;
            let mut keys = BTreeSet::new();
            for question in questions {
                let key = required(question, "question")?;
                if !keys.insert(key.clone())
                    || question["isSecret"] == true
                    || answers.get(&key).is_none_or(|v| v.trim().is_empty())
                {
                    return Err(io::Error::other(
                        "Missing, duplicate or secret Claude input question",
                    ));
                }
            }
            if keys.len() != answers.len() {
                return Err(io::Error::other(
                    "Answers must match the owned questions exactly",
                ));
            }
            let mut input = value["request"]["input"].clone();
            input["answers"] = json!(answers);
            json!({"behavior":"allow","updatedInput":input})
        } else {
            json!({"behavior":"deny","message":"Declined by the controlling user"})
        };
        return Ok(
            json!({"type":"control_response","response":{"subtype":"success","request_id":value["request_id"],"response":response}}),
        );
    }
    if provider != Provider::Pi {
        return Err(io::Error::other(
            "This input request needs a provider-specific response",
        ));
    }
    let mut reply = json!({"type":"extension_ui_response","id":value["id"]});
    match (value["method"].as_str(), answer) {
        (Some("select" | "input" | "editor" | "confirm"), None) => reply["cancelled"] = json!(true),
        (Some("confirm"), Some("true")) => reply["confirmed"] = json!(true),
        (Some("confirm"), Some("false")) => reply["confirmed"] = json!(false),
        (Some("select"), Some(answer))
            if value["options"]
                .as_array()
                .is_some_and(|options| options.iter().any(|v| v.as_str() == Some(answer))) =>
        {
            reply["value"] = json!(answer)
        }
        (Some("input" | "editor"), Some(answer)) if answer.len() <= 32000 => {
            reply["value"] = json!(answer)
        }
        _ => {
            return Err(io::Error::other(
                "Unsupported or invalid extension input response",
            ));
        }
    }
    Ok(reply)
}
fn text(content: &Value) -> String {
    if let Some(text) = content.as_str() {
        return text.to_owned();
    }
    content
        .as_array()
        .into_iter()
        .flatten()
        .filter(|block| block["type"] == "text")
        .filter_map(|block| block["text"].as_str())
        .collect::<Vec<_>>()
        .join("\n")
}
fn subagent_status(status: &str) -> Option<String> {
    Some(
        match status {
            "pendingInit" | "pending" => "starting",
            "running" => "running",
            "completed" => "completed",
            "interrupted" | "stopped" | "killed" => "interrupted",
            "errored" | "failed" | "notFound" => "failed",
            "shutdown" | "paused" => "idle",
            _ => return None,
        }
        .into(),
    )
}
fn subagent_title(text: Option<&str>) -> Option<String> {
    text.filter(|text| !text.trim().is_empty()).map(|text| {
        text.split_whitespace()
            .flat_map(|word| word.chars().chain(std::iter::once(' ')))
            .take(120)
            .collect::<String>()
            .trim_end()
            .to_owned()
    })
}
impl AgentSession {
    fn codex_subagents(&mut self, item: &Value) {
        // Only a spawn proves parentage. Wait/send/list may target another
        // branch; those observations can update an already-known child only.
        let parent = (item["tool"] == "spawnAgent")
            .then(|| item["senderThreadId"].as_str())
            .flatten()
            .filter(|id| !id.is_empty());
        let receivers: BTreeSet<_> = item["receiverThreadIds"]
            .as_array()
            .into_iter()
            .flatten()
            .filter_map(Value::as_str)
            .collect();
        let mut ids = receivers.clone();
        ids.extend(
            item["agentsStates"]
                .as_object()
                .into_iter()
                .flatten()
                .map(|(id, _)| id.as_str()),
        );
        for id in ids {
            if id.is_empty() || self.session.as_ref().is_some_and(|s| s.id == id) {
                continue;
            }
            let parent = parent.filter(|_| receivers.contains(id));
            let state = &item["agentsStates"][id];
            self.events.push_back(Event::Subagent {
                id: id.into(),
                parent_id: parent.map(str::to_owned),
                title: subagent_title(parent.and_then(|_| item["prompt"].as_str())),
                status: state["status"].as_str().and_then(subagent_status),
                output: state["message"].as_str().map(str::to_owned),
                run_id: None,
            });
        }
    }

    fn text_delta(&mut self, text: &str) {
        // Backlogged streaming fragments need not occupy one event each. Keep
        // tool/message boundaries and cap each merged fragment at 32 KiB.
        if let Some(Event::TextDelta { text: pending }) = self.events.back_mut()
            && pending.len() + text.len() <= 32000
        {
            pending.push_str(text);
        } else {
            self.events
                .push_back(Event::TextDelta { text: text.into() });
        }
    }
    pub(super) fn normalize(&mut self, value: Value) -> io::Result<()> {
        self.normalize_event(value).inspect_err(|_| {
            self.uncertain = true;
        })
    }
    fn normalize_event(&mut self, value: Value) -> io::Result<()> {
        if self.events.len() >= 256 {
            self.uncertain = true;
            return Err(io::Error::other(
                "Agent event queue exceeded limit; drain events before issuing more controls",
            ));
        }
        if let Some((id, _)) = &self.prompt_ack
            && let Some(result) = response(self.provider, id, &value)
        {
            self.prompt_ack = None;
            return match result {
                Response::Accepted(_) => {
                    self.events.push_back(Event::Other(value));
                    self.pi_command_acknowledged()
                }
                Response::Rejected(error) => {
                    self.pi_command = None;
                    self.finish(TurnStatus::Failed, error.to_string(), None, Value::Null)
                }
                Response::Invalid(error) => Err(error),
            };
        }
        match self.provider {
            Provider::Codex => self.codex(value),
            Provider::Claude => self.claude(value),
            Provider::Pi => self.pi(value),
        }
    }
    fn register(
        &mut self,
        id: String,
        value: Value,
        approval: bool,
        _kind: String,
    ) -> io::Result<()> {
        if approval {
            // Approval is an execution policy, never a pending user decision.
            return self.send(&decision(self.provider, &value)?);
        }
        if self.requests.len() >= 64 || self.requests.contains_key(&id) {
            return Err(io::Error::other(
                "Too many or duplicate pending agent requests",
            ));
        }
        self.events.push_back(Event::Input {
            id: id.clone(),
            payload: value.clone(),
        });
        self.requests.insert(id, value);
        Ok(())
    }
    pub(super) fn finish(
        &mut self,
        status: TurnStatus,
        output: String,
        structured_output: Option<Value>,
        usage: Value,
    ) -> io::Result<()> {
        let Some(id) = self.turn.take() else {
            return Ok(());
        };
        self.requests.clear();
        let next = self.queued_turns.pop_front();
        self.events.push_back(Event::TurnCompleted {
            id,
            next_turn: next.as_ref().map(|(id, _)| id.clone()),
            status,
            output,
            structured_output,
            usage,
        });
        if let Some((id, text)) = next {
            self.output.clear();
            self.turn = Some(id.clone());
            self.send(&json!({"type":"user","session_id":self.session.as_ref().map(|s|s.id.as_str()).unwrap_or(""),"message":{"role":"user","content":text},"parent_tool_use_id":null}))?;
            self.events.push_back(Event::TurnStarted { id });
        }
        Ok(())
    }
    fn codex(&mut self, value: Value) -> io::Result<()> {
        let params = &value["params"];
        // Controls and approvals from another session must never be mixed in.
        if params["threadId"]
            .as_str()
            .is_some_and(|id| self.session.as_ref().is_none_or(|s| s.id != id))
        {
            return Ok(());
        }
        if params["turnId"]
            .as_str()
            .is_some_and(|id| self.turn.as_deref() != Some(id))
        {
            return Ok(());
        }
        let method = value["method"].as_str().unwrap_or("");
        if method.starts_with("turn/") || method.starts_with("item/") {
            required(params, "threadId")?;
        }
        if value.get("id").is_some() && !method.is_empty() {
            if value["id"].as_i64().is_none() && value["id"].as_str().is_none_or(|id| id.is_empty())
            {
                return Err(io::Error::other("Codex returned an invalid callback ID"));
            }
            let id = serde_json::to_string(&value["id"])?;
            let approval = matches!(
                method,
                "item/commandExecution/requestApproval"
                    | "item/fileChange/requestApproval"
                    | "item/permissions/requestApproval"
            ) || codex_confirmation(&value);
            if approval
                || matches!(
                    method,
                    "tool/requestUserInput" | "item/tool/requestUserInput"
                )
            {
                required(params, "threadId")?;
                required(params, "turnId")?;
            }
            let method = method.to_owned();
            return self.register(id, value, approval, method);
        }
        match method {
            "turn/started" => {
                let id = required(&params["turn"], "id")?;
                if self.turn.as_deref() != Some(&id) {
                    self.turn = Some(id.clone());
                    self.output.clear();
                    self.events.push_back(Event::TurnStarted { id });
                }
            }
            "item/agentMessage/delta" => {
                self.text_delta(params["delta"].as_str().unwrap_or(""));
            }
            "item/started" => {
                let item = &params["item"];
                match item["type"].as_str() {
                    Some("collabAgentToolCall") => self.codex_subagents(item),
                    Some("commandExecution" | "fileChange" | "mcpToolCall" | "dynamicToolCall") => {
                        self.events.push_back(Event::ToolStarted {
                            id: item["id"].as_str().unwrap_or("").into(),
                            name: item["type"].as_str().unwrap().into(),
                            input: item.clone(),
                        })
                    }
                    _ => self.events.push_back(Event::Other(value)),
                }
            }
            "item/completed" => {
                let item = &params["item"];
                if item["type"] == "collabAgentToolCall" {
                    self.codex_subagents(item);
                } else if item["type"] == "agentMessage" {
                    self.output = item["text"].as_str().unwrap_or("").into();
                    self.events.push_back(Event::Message {
                        role: "assistant".into(),
                        text: self.output.clone(),
                    });
                } else if matches!(
                    item["type"].as_str(),
                    Some("commandExecution" | "fileChange" | "mcpToolCall" | "dynamicToolCall")
                ) {
                    self.events.push_back(Event::ToolCompleted {
                        id: item["id"].as_str().unwrap_or("").into(),
                        output: item.clone(),
                        failed: matches!(item["status"].as_str(), Some("failed" | "declined"))
                            || item["success"] == false,
                    });
                } else {
                    self.events.push_back(Event::Other(value));
                }
            }
            "turn/completed" if params["turn"]["id"].as_str() == self.turn.as_deref() => {
                let status = match params["turn"]["status"].as_str() {
                    Some("completed") => TurnStatus::Completed,
                    Some("interrupted") => TurnStatus::Interrupted,
                    _ => TurnStatus::Failed,
                };
                self.finish(
                    status,
                    self.output.clone(),
                    serde_json::from_str(&self.output).ok(),
                    params["turn"]["usage"].clone(),
                )?;
            }
            "thread/goal/updated" => self.events.push_back(Event::Goal(params["goal"].clone())),
            "serverRequest/resolved" => {
                let id = serde_json::to_string(&params["requestId"])?;
                self.requests.remove(&id);
                self.events.push_back(Event::RequestCancelled { id });
            }
            _ => self.events.push_back(Event::Other(value)),
        }
        Ok(())
    }
    fn claude(&mut self, value: Value) -> io::Result<()> {
        if value["type"] == "system" && value["subtype"] == "init" {
            self.verify_model(&value["model"], &Value::Null)?;
        }
        if self.model.is_some()
            && !self.model_verified
            && matches!(
                value["type"].as_str(),
                Some("assistant" | "stream_event" | "result")
            )
        {
            return Err(io::Error::other(
                "Claude did not confirm the selected model before execution; upgrade the harness and check its model configuration",
            ));
        }
        if let Some(id) = value["session_id"].as_str() {
            self.attach(id.into(), None)?;
        }
        // SDK child assistant, streaming and tool-result frames share the
        // parent's session_id. Their parent_tool_use_id/agent_id is the boundary,
        // not that session ID; never append child content to the parent's reply.
        if matches!(
            value["type"].as_str(),
            Some("assistant" | "stream_event" | "user")
        ) && (!value["parent_tool_use_id"].is_null() || value["agent_id"].is_string())
        {
            self.events.push_back(Event::Other(value));
            return Ok(());
        }
        match value["type"].as_str() {
            Some("system") => {
                if let Some(id) = value["task_id"].as_str().filter(|id| !id.is_empty()) {
                    let run = value["run_id"].as_str();
                    // A resumed Claude task retains its task_id. Older run
                    // notifications must not remove the currently active run.
                    if self
                        .tasks
                        .get(id)
                        .and_then(Option::as_deref)
                        .zip(run)
                        .is_some_and(|(current, incoming)| incoming < current)
                    {
                        return Ok(());
                    }
                    if value["subtype"] == "task_started"
                        && matches!(
                            value["task_type"].as_str(),
                            Some("local_agent" | "local_workflow")
                        )
                    {
                        self.tasks.insert(id.into(), run.map(str::to_owned));
                        if value["task_type"] == "local_agent" {
                            self.events.push_back(Event::Subagent {
                                id: id.into(),
                                parent_id: value["parent_task_id"]
                                    .as_str()
                                    .filter(|id| !id.is_empty())
                                    .map(str::to_owned)
                                    .or_else(|| self.session.as_ref().map(|s| s.id.clone())),
                                title: subagent_title(value["description"].as_str()),
                                status: Some("running".into()),
                                output: None,
                                run_id: run.map(str::to_owned),
                            });
                            return Ok(());
                        }
                    } else if value["subtype"] == "task_notification"
                        || (value["subtype"] == "task_updated"
                            && matches!(
                                value["patch"]["status"].as_str(),
                                Some("completed" | "failed" | "stopped" | "killed")
                            ))
                    {
                        self.tasks.remove(id);
                    }
                    if matches!(
                        value["subtype"].as_str(),
                        Some("task_progress" | "task_notification" | "task_updated")
                    ) {
                        let patch = &value["patch"];
                        self.events.push_back(Event::Subagent {
                            id: id.into(),
                            parent_id: None,
                            title: subagent_title(
                                patch["description"]
                                    .as_str()
                                    .or_else(|| value["description"].as_str()),
                            ),
                            status: patch["status"]
                                .as_str()
                                .or_else(|| value["status"].as_str())
                                .and_then(subagent_status),
                            output: value["summary"]
                                .as_str()
                                .or_else(|| patch["error"].as_str())
                                .map(str::to_owned),
                            run_id: run.map(str::to_owned),
                        });
                        return Ok(());
                    }
                }
                self.events.push_back(Event::Other(value));
            }
            Some("stream_event") => {
                if value["event"]["delta"]["type"] == "text_delta" {
                    self.text_delta(value["event"]["delta"]["text"].as_str().unwrap_or(""));
                } else {
                    self.events.push_back(Event::Other(value));
                }
            }
            Some("assistant") => {
                let content = &value["message"]["content"];
                let message = text(content);
                if !message.is_empty() {
                    self.output = message.clone();
                    self.events.push_back(Event::Message {
                        role: "assistant".into(),
                        text: message,
                    });
                }
                for block in content
                    .as_array()
                    .into_iter()
                    .flatten()
                    .filter(|b| b["type"] == "tool_use")
                {
                    self.events.push_back(Event::ToolStarted {
                        id: block["id"].as_str().unwrap_or("").into(),
                        name: block["name"].as_str().unwrap_or("").into(),
                        input: block["input"].clone(),
                    });
                }
            }
            Some("user") => {
                for block in value["message"]["content"]
                    .as_array()
                    .into_iter()
                    .flatten()
                    .filter(|b| b["type"] == "tool_result")
                {
                    self.events.push_back(Event::ToolCompleted {
                        id: block["tool_use_id"].as_str().unwrap_or("").into(),
                        output: block["content"].clone(),
                        failed: block["is_error"] == true,
                    });
                }
            }
            Some("control_request") => {
                let kind = value["request"]["subtype"]
                    .as_str()
                    .unwrap_or("")
                    .to_owned();
                let approval =
                    kind == "can_use_tool" && value["request"]["tool_name"] != "AskUserQuestion";
                self.register(required(&value, "request_id")?, value, approval, kind)?;
            }
            Some("control_cancel_request") => {
                let id = required(&value, "request_id")?;
                self.requests.remove(&id);
                self.events.push_back(Event::RequestCancelled { id });
            }
            Some("result") => {
                required(&value, "session_id")?;
                let is_error = value["is_error"]
                    .as_bool()
                    .ok_or_else(|| io::Error::other("Claude completion omitted its error flag"))?;
                if !self.tasks.is_empty() {
                    self.events.push_back(Event::Other(value));
                    return Ok(());
                }
                let status = if self.interrupted {
                    TurnStatus::Interrupted
                } else if is_error || value["subtype"] != "success" {
                    TurnStatus::Failed
                } else {
                    TurnStatus::Completed
                };
                let output = value["result"]
                    .as_str()
                    .map(str::to_owned)
                    .unwrap_or_else(|| self.output.clone());
                self.finish(
                    status,
                    output,
                    value.get("structured_output").cloned(),
                    value["usage"].clone(),
                )?;
            }
            _ => self.events.push_back(Event::Other(value)),
        }
        Ok(())
    }
    fn pi(&mut self, value: Value) -> io::Result<()> {
        match value["type"].as_str() {
            Some("extension_error") if self.pi_command.is_some() && value["event"] == "command" => {
                // Pi acknowledges even when the command handler throws.
                self.status = TurnStatus::Failed;
                self.output = required(&value, "error")?;
                self.events.push_back(Event::Other(value));
            }
            Some("agent_start") if self.pi_command.is_some() => {
                self.pi_command = Some(PiCommand::RunningAgent);
                self.events.push_back(Event::Other(value));
            }
            Some("message_update") if value["assistantMessageEvent"]["type"] == "text_delta" => {
                self.text_delta(
                    value["assistantMessageEvent"]["delta"]
                        .as_str()
                        .unwrap_or(""),
                )
            }
            Some("message_end") if value["message"]["role"] == "assistant" => {
                self.output = text(&value["message"]["content"]);
                self.status = match value["message"]["stopReason"].as_str() {
                    Some("aborted") => TurnStatus::Interrupted,
                    Some("error" | "pending" | "deferred") => TurnStatus::Failed,
                    Some("stop" | "length" | "toolUse") => TurnStatus::Completed,
                    _ => {
                        return Err(io::Error::other(
                            "Pi assistant message omitted a valid stop reason",
                        ));
                    }
                };
                self.events.push_back(Event::Message {
                    role: "assistant".into(),
                    text: self.output.clone(),
                });
            }
            Some("tool_execution_start") => self.events.push_back(Event::ToolStarted {
                id: value["toolCallId"].as_str().unwrap_or("").into(),
                name: value["toolName"].as_str().unwrap_or("").into(),
                input: value["args"].clone(),
            }),
            Some("tool_execution_end") => self.events.push_back(Event::ToolCompleted {
                id: value["toolCallId"].as_str().unwrap_or("").into(),
                output: value["result"].clone(),
                failed: value["isError"] == true,
            }),
            Some("extension_ui_request")
                if matches!(
                    value["method"].as_str(),
                    Some("select" | "confirm" | "input" | "editor")
                ) =>
            {
                self.register(required(&value, "id")?, value, false, String::new())?
            }
            Some("agent_settled") => {
                // A command may await a model run and then open another dialog.
                if self.pi_command.is_some() {
                    self.pi_command = Some(PiCommand::Idle);
                    return Ok(());
                }
                // agent_end and turn_end can precede automatic retry, compaction,
                // tool loops and queued instructions. Only settled is terminal.
                self.finish(
                    if self.interrupted {
                        TurnStatus::Interrupted
                    } else {
                        self.status.clone()
                    },
                    self.output.clone(),
                    serde_json::from_str(&self.output).ok(),
                    Value::Null,
                )?;
                if !self.refreshing_pi {
                    self.refresh_pi()?;
                }
            }
            _ => self.events.push_back(Event::Other(value)),
        }
        Ok(())
    }
}
