pub fn run(options: &hey_boss::issues::Coordinate, json: bool) -> std::io::Result<()> {
    let report = match hey_boss::issues::coordinate(options) {
        Ok(report) => report,
        Err(error) => {
            if json {
                println!("{}", serde_json::json!({"ok":false,"error":error}));
            }
            return Err(std::io::Error::other(error));
        }
    };
    if json {
        println!("{}", report);
    } else {
        println!(
            "{}\n  Worktree: {}\n  Evidence: {}",
            report["owner"].as_str().unwrap(),
            report["worktree"].as_str().unwrap(),
            report["evidence"].as_str().unwrap()
        );
        if report["issue_absent"] == true {
            println!(
                "  No associated issue. Create a draft with issue create --draft --request-id, then approve its link with issue session PATH --issue NUMBER --link. The existing session or human:boss must approve the link."
            );
        } else {
            for issue in report["issues"].as_array().unwrap() {
                println!(
                    "  {} #{} · {} · {}",
                    issue["project"].as_str().unwrap(),
                    issue["number"],
                    issue["title"].as_str().unwrap(),
                    issue["association"].as_str().unwrap()
                );
            }
        }
    }
    Ok(())
}
