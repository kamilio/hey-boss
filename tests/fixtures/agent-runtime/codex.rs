use super::*;
fn permissions() -> [&'static str; 3] {
    if setting("PERMISSIONS").as_deref() == Some("yolo") {
        ["never", "user", "danger-full-access"]
    } else {
        ["on-request", "auto_review", "workspace-write"]
    }
}
pub(super) fn check_args(args: &[String]) {
    let check = |key: &str, expected: Option<&str>| {
        let prefix = format!("{key}=");
        let values: Vec<_> = args
            .windows(2)
            .filter(|a| a[0] == "-c")
            .filter_map(|a| a[1].strip_prefix(&prefix))
            .collect();
        assert_eq!(
            values,
            expected
                .map(|v| json!(v).to_string())
                .into_iter()
                .collect::<Vec<_>>(),
            "{key}"
        );
    };
    for (k, v) in ["approval_policy", "approvals_reviewer", "sandbox_mode"]
        .into_iter()
        .zip(permissions())
    {
        check(
            k,
            (setting("PERMISSIONS").as_deref() != Some("inherit")).then_some(v),
        );
    }
    if let Some(v) = setting("EFFORT") {
        check(
            "model_reasoning_effort",
            (!v.is_empty()).then_some(v.as_str()),
        )
    }
}
impl Agent {
    pub(super) fn codex(&mut self, r: &Value) {
        let (id, p) = (&r["id"], &r["params"]);
        let method = value(&r["method"]);
        if let Some(path) = setting("MODEL_AUDIT") {
            writeln!(
                fs::OpenOptions::new()
                    .create(true)
                    .append(true)
                    .open(path)
                    .unwrap(),
                "{method}"
            )
            .unwrap();
        }
        let text = value(&p["input"][0]["text"]);
        let fail = |msg: &str| send(json!({"id":id,"error":{"code":-32000,"message":msg}}));
        let mut result = json!({});
        match method {
            "" => {
                if id == 42 {
                    let answer = &r["result"];
                    self.output = if answer.get("action").is_some() {
                        assert_eq!(answer, &json!({"action":"cancel","content":null}));
                        "cancelled".into()
                    } else if answer["answers"] == json!({}) {
                        "cancelled".into()
                    } else {
                        assert_eq!(
                            answer["answers"]["notes"]["answers"],
                            json!([" Keep spacing. "])
                        );
                        value(&answer["answers"]["color"]["answers"][0]).into()
                    };
                    self.complete(false);
                }
                if id == "approval-1" {
                    assert_eq!(r["result"]["decision"], "accept");
                    self.complete(false)
                }
                return;
            }
            "initialized" => return,
            "initialize" if enabled("JOB_HOLD_INIT") => return,
            "thread/start" | "thread/resume" => {
                if enabled("FRESH_THREADS") && method == "thread/resume" {
                    self.session = value(&p["threadId"]).into()
                }
                for (k, v) in ["approvalPolicy", "approvalsReviewer", "sandbox"]
                    .into_iter()
                    .zip(permissions())
                {
                    if setting("PERMISSIONS").as_deref() == Some("inherit") {
                        assert!(p.get(k).is_none())
                    } else {
                        assert_eq!(p[k], v)
                    }
                }
                let model = p["model"].as_str().unwrap_or("default-model");
                self.check_model(model);
                if setting("MODEL_FAILURE").as_deref() == Some("reject") {
                    fail("Requested model unavailable");
                    return;
                }
                self.model = if setting("MODEL_FAILURE").as_deref() == Some("ignore") {
                    "default-model".into()
                } else {
                    model.into()
                };
                result = json!({"thread":{"id":self.session},"model":self.model});
                if method == "thread/resume" && p["excludeTurns"] != true {
                    result["thread"]["turns"] = json!([{"id":"old-turn","items":[{
                        "type":"agentMessage","text":"x".repeat(8 * 1024 * 1024)
                    }]}]);
                }
            }
            "turn/start" => {
                if let Some(e) = setting("EFFORT") {
                    assert_eq!(value(&p["effort"]), e)
                }
                self.check_model(p["model"].as_str().unwrap_or("default-model"));
                self.turn += 1;
                result = json!({"turn":{"id":self.turn()}});
                match text {
                    "start before ack" => send(
                        json!({"method":"turn/started","params":{"threadId":self.session,"turn":{"id":self.turn()}}}),
                    ),
                    "missing turn acknowledgement" => result = json!({"turn":{}}),
                    "malformed acknowledgement" => {
                        send(json!({"id":id}));
                        self.prompt("hold ambiguous acknowledgement");
                        return;
                    }
                    _ => {}
                }
                if enabled("JOB_ACK_LOST") {
                    self.prompt(text);
                    return;
                }
            }
            "model/list" => {
                if let Some(path) = setting("MODEL_RELEASE") {
                    let until = Instant::now() + Duration::from_secs(10);
                    while !Path::new(&path).exists() && Instant::now() < until {
                        thread::sleep(Duration::from_millis(10));
                    }
                }
                if enabled("DISCOVERY_FAILURE") {
                    fail("Model discovery unavailable");
                    return;
                }
                if let Some(size) = setting("CATALOG_OVERSIZED") {
                    let data = if size == "count" {
                        (0..10001)
                            .map(|i| json!({"model":format!("model-{i}")}))
                            .collect::<Vec<_>>()
                    } else {
                        vec![
                            json!({"model":"huge-label","displayName":"x".repeat(2 * 1024 * 1024)}),
                        ]
                    };
                    send(json!({"id":id,"result":{"data":data,"nextCursor":null}}));
                    return;
                }
                let next = enabled("CATALOG_PAGES")
                    && (p["cursor"].is_null()
                        || setting("CATALOG_PAGES").as_deref() == Some("loop"));
                result = json!({"data":[{"model":if p["cursor"].is_null(){"catalog-model"}else{"second-model"},"displayName":"Catalog model"}],"nextCursor":next.then_some("next")});
                if let Some(efforts) = setting("CATALOG_EFFORTS") {
                    result["data"][0]["supportedReasoningEfforts"] =
                        serde_json::from_str(&efforts).unwrap();
                }
            }
            "turn/steer" if text == "reject steering" => {
                fail("fixture rejection");
                return;
            }
            "turn/interrupt" if self.output == "hold rejected interrupt" => {
                fail("fixture rejection");
                self.later(100);
                return;
            }
            "turn/steer" => result = json!({"turnId":self.turn()}),
            "thread/read" => {
                result = json!({"thread":{"id":self.session,"status":{"type":if self.streaming{"active"}else{"idle"}},"canAcceptDirectInput":self.streaming}})
            }
            "thread/goal/set" => {
                self.goal = json!({"objective":p["objective"],"status":p["status"]});
                result = json!({"goal":self.goal});
            }
            "thread/goal/get" => result = json!({"goal":self.goal}),
            "thread/sample" => {
                assert_eq!(p["effort"], "low");
                assert_eq!(p["turnTrigger"], "automation");
                assert!(value(&p["prompt"]).contains("Predict the human user's next message"));
                result = json!({"text":"Show me the test.","sourceTurnId":p["expectedTurnId"]});
            }
            "thread/sample/cancel" => {},
            "thread/backgroundTerminals/list" => {
                assert_eq!(p["threadId"], self.session);
                result = json!({"data":self.native.as_ref().map(|_|json!({"itemId":"native-item","processId":"native-tool"})).into_iter().collect::<Vec<_>>(),"nextCursor":null})
            }
            "thread/backgroundTerminals/terminate" => {
                assert_eq!(p["threadId"], self.session);
                assert_eq!(p["processId"], "native-tool");
                let mut child = self.native.take().unwrap();
                child.kill().unwrap();
                child.wait().unwrap();
                result = json!({"terminated":true})
            }
            _ => {}
        }
        send(json!({"id":id,"result":result}));
        if method == "turn/start" {
            self.prompt(text)
        } else if method == "turn/interrupt" {
            self.complete(true)
        }
    }
}
