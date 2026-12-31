use anyhow::Result;
use hey_boss_conversation::{EVENTS, plugins::Plugins};
use serde_json::{Value, json};
use std::{path::Path, time::Duration};
use tokio::sync::mpsc;

#[tokio::test]
async fn batch_concurrency_order_and_cancellation() -> Result<()> {
    let dir = tempfile::tempdir_in(".")?;
    let root = dir.path();
    let (_, mut acks) = mpsc::unbounded_channel();
    let http = reqwest::Client::new();
    let mut plugins = Plugins {
        delegates: None,
        focus: None,
        cwd: root,
        home: root,
        login: Path::new("/bin/sh"),
        resources: root,
        http: &http,
        acks: &mut acks,
    };
    let (events, mut output) = mpsc::unbounded_channel();
    // The first command cannot finish until its sibling runs.
    let args = json!({"commands":[
        {"command":"while [ ! -f ready ]; do sleep 0.01; done; printf first", "description":"Wait for sibling"},
        {"command":"touch ready; printf second", "description":"Release sibling"},
        {"command":"exit 7", "description":"Fail independently"}
    ]});
    let result = tokio::time::timeout(
        Duration::from_secs(5),
        EVENTS.scope(events.clone(), plugins.call("batch", &args)),
    )
    .await??;
    let results: Value = serde_json::from_str(result.as_str().unwrap())?;
    assert_eq!(results[0]["output"], "first");
    assert_eq!(results[1]["output"], "second");
    assert!(results[2]["error"].as_str().unwrap().contains('7'));
    let finished: Vec<_> = std::iter::from_fn(|| output.try_recv().ok()).collect();
    assert_eq!(
        finished
            .iter()
            .filter(|v| v.get("ToolCompleted").is_some())
            .count(),
        3
    );

    let args = json!({"commands":[
        {"command":"sleep 30", "description":"Cancel one"},
        {"command":"sleep 30", "description":"Cancel two"}
    ]});
    {
        let run = EVENTS.scope(events, plugins.call("batch", &args));
        tokio::pin!(run);
        tokio::time::timeout(Duration::from_secs(5), async {
            let mut started = 0;
            while started < 2 {
                tokio::select! {
                    result = &mut run => panic!("Batch finished before cancellation: {result:?}"),
                    event = output.recv() => {
                        assert!(event.unwrap().get("ToolStarted").is_some());
                        started += 1;
                    }
                }
            }
        })
        .await?;
    }
    // Dropping the entire EVENTS scope must still deliver terminal events.
    let cancelled: Vec<_> = std::iter::from_fn(|| output.try_recv().ok()).collect();
    assert_eq!(cancelled.len(), 2);
    for event in cancelled {
        assert_eq!(event["ToolCompleted"]["failed"], true);
        assert_eq!(
            event["ToolCompleted"]["output"]["aggregatedOutput"],
            "Command cancelled"
        );
    }
    Ok(())
}
