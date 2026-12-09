use super::*;

#[test]
#[ignore = "requires Chrome and a built hey-boss CLI"]
fn jobs_calendar_groups_states_and_navigates_civil_dates() {
    let f = fixture();
    f.init("Jobs UI QA").unwrap();
    let (_web, base) = web(&f, "Jobs UI QA");
    let mut page = Page::open("about:blank");
    page.command(
        "Page.navigate",
        json!({"url":format!("{base}/jobs#project=named%3AJobs%20UI%20QA")}),
    )
    .unwrap();
    page.wait("typeof HeyBossCalendar !== 'undefined'");
    for (call, expected) in [
        (
            "groupSummary({scheduled:21,succeeded:2,failed:1})",
            json!({"state":"failed","text":"1 failed · 2 succeeded · 21 scheduled"}),
        ),
        (
            "groupSummary({scheduled:24})",
            json!({"state":"scheduled","text":"24 scheduled"}),
        ),
        (
            "groupSummary({running:1,skipped:2})",
            json!({"state":"running","text":"1 running · 2 skipped"}),
        ),
        (
            "range('2026-12-31','month')",
            json!({"start":"2026-11-30","days":35}),
        ),
        (
            "range('2027-01-01','week')",
            json!({"start":"2026-12-28","days":7}),
        ),
        (
            "range('2026-03-08','agenda')",
            json!({"start":"2026-03-02","days":7}),
        ),
        ("shift('2026-01-31','month',1)", json!("2026-02-01")),
        ("shift('2026-12-01','month',1)", json!("2027-01-01")),
        ("shift('2026-03-08','week',1)", json!("2026-03-15")),
        (
            "dayKey(Date.parse('2026-01-01T00:30:00Z'),'America/Chicago')",
            json!("2025-12-31"),
        ),
        (
            "dayKey(Date.parse('2026-01-01T00:30:00Z'),'Asia/Tokyo')",
            json!("2026-01-01"),
        ),
    ] {
        assert_eq!(
            page.eval(&format!("HeyBossCalendar.{call}")).unwrap(),
            expected,
            "{call}"
        );
    }
}

#[test]
#[ignore = "requires Chrome and a built hey-boss CLI"]
fn job_thread_choice_persists_across_reloads() {
    let f = fixture();
    let project = "Jobs UI QA";
    f.init(project).unwrap();
    seed::seed(&f, Scenario::JobsUi, project).unwrap();
    let _supervisor = agents::supervisor(&f).unwrap();
    let (_web, base) = web(&f, project);
    let mut page = Page::open("about:blank");
    page.command("Page.enable", json!({})).unwrap();
    page.command("Page.addScriptToEvaluateOnNewDocument",json!({"source":"addEventListener('error',e=>sessionStorage.setItem('pageError',e.message));addEventListener('unhandledrejection',e=>sessionStorage.setItem('pageError',String(e.reason)))"})).unwrap();
    page.command(
        "Page.navigate",
        json!({"url":format!("{base}/jobs#project=named%3AJobs%20UI%20QA")}),
    )
    .unwrap();
    page.wait("document.querySelector('#job-new')?.disabled === false");
    page.eval("document.querySelector('#job-new').click()")
        .unwrap();
    page.wait("document.querySelector('#job-thread-mode')?.value === 'new'");
    let markdown = json!(include_str!("../../src/jobs/fixtures/original.md"));
    page.eval(&format!("document.querySelector('#job-name').value='Thread mode check'; document.querySelector('#job-model').value='fixture-model'; document.querySelector('#job-markdown').value={markdown}; document.querySelector('#job-enabled').checked=false; document.querySelector('#job-save').click()")).unwrap();
    for (revision, mode) in [(1, "new"), (2, "resume"), (3, "new")] {
        if revision > 1 {
            page.eval(&format!("document.querySelector('#job-thread-mode').value='{mode}'; document.querySelector('#job-save').click()")).unwrap();
        }
        page.wait(&format!("document.querySelector('.job-panel-subtitle')?.textContent.startsWith('Revision {revision} ·')"));
        page.eval("window.beforeJobReload = true").unwrap();
        page.command("Page.reload", json!({})).unwrap();
        page.wait("!window.beforeJobReload && document.querySelector('#job-run') !== null && document.querySelector('#job-thread-mode') !== null");
        assert_eq!(
            page.eval("document.querySelector('#job-thread-mode').value")
                .unwrap(),
            mode
        );
        if mode == "resume" {
            for width in [1280, 390] {
                page.command(
                    "Emulation.setDeviceMetricsOverride",
                    json!({"width":width,"height":900,"mobile":false,"deviceScaleFactor":1}),
                )
                .unwrap();
                page.eval(
                    "document.querySelector('#job-thread-mode').scrollIntoView({block:'center'})",
                )
                .unwrap();
                page.wait("document.documentElement.scrollWidth <= innerWidth");
                screenshot(&mut page, "out/job-thread", &width.to_string());
            }
        }
    }
    assert_eq!(
        page.eval("sessionStorage.getItem('pageError')").unwrap(),
        Value::Null
    );
}

#[test]
#[ignore = "requires Chrome and a built hey-boss CLI"]
fn legacy_job_issues_show_job_ownership_and_run_state() {
    let f = fixture();
    let project = "Quick action QA";
    f.init(project).unwrap();
    let records = controls::jobs(&f, project).unwrap();
    let records = records["records"].as_array().unwrap();
    assert_eq!(records.len(), 5);
    let (_web, base) = web(&f, project);
    let mut page = Page::open("about:blank");
    page.command("Page.enable", json!({})).unwrap();
    page.command("Page.addScriptToEvaluateOnNewDocument",json!({"source":"addEventListener('error', e => sessionStorage.setItem('pageError', e.message));addEventListener('unhandledrejection', e => sessionStorage.setItem('pageError', String(e.reason)))"})).unwrap();
    let list = format!("{base}/#project=named%3AQuick%20action%20QA");
    for width in [1440, 390] {
        page.command("Emulation.setDeviceMetricsOverride",json!({"width":width,"height":if width==390{844}else{1000},"deviceScaleFactor":1,"mobile":false})).unwrap();
        for r in records {
            let n = r["number"].as_i64().unwrap();
            let state = r["state"].as_str().unwrap();
            page.command("Page.navigate", json!({"url":format!("{list}&issue={n}")}))
                .unwrap();
            page.wait(&format!("model.detail?.issue.number === {n} && !!document.querySelector('.issue-readiness .readiness-status')"));
            assert_eq!(
                page.eval("document.querySelector('.issue-readiness h2').textContent")
                    .unwrap(),
                "Issue state"
            );
            let status = page
                .eval("document.querySelector('.issue-readiness p').textContent")
                .unwrap();
            assert_eq!(
                status,
                format!("Scheduled job · {}{}", &state[..1].to_uppercase(), &state[1..])
            );
            let sidebar = page
                .eval("document.querySelector('.issue-readiness').innerText")
                .unwrap();
            let sidebar = sidebar.as_str().unwrap();
            assert!(
                sidebar.contains("independently of worker slots")
                    && !sidebar.contains("Eligible for pickup")
                    && !sidebar.contains("Move to draft"),
                "{sidebar}"
            );
            page.wait("document.body.innerText.includes('Unicode: żółw — 日本語.') && document.documentElement.scrollWidth <= innerWidth");
            if state == "pending" {
                page.wait("!document.querySelector('.issue-assignment').innerText.includes('Agent is working') && !document.querySelector('.issue-assignment .assignment-trace')");
            }
            page.eval(
                "document.querySelector('.issue-readiness').scrollIntoView({block:'center'})",
            )
            .unwrap();
            screenshot(&mut page, "out/scheduled-jobs", &format!("{width}-{state}"));
        }
        page.command("Page.navigate", json!({"url":list})).unwrap();
        page.wait("model.issues.length > 0 && !model.detail && document.body.innerText.includes('Scheduled job')");
        screenshot(&mut page, "out/scheduled-jobs", &format!("{width}-list"));
    }
    assert_eq!(
        page.eval("renderReadiness({issue:{job_run_id:'execution',deleted_at:1}})")
            .unwrap(),
        ""
    );
    assert_eq!(
        page.eval("sessionStorage.getItem('pageError')").unwrap(),
        Value::Null
    );
}

#[path = "job_schedule.rs"]
mod schedules;

#[path = "job_placement.rs"]
mod placement;

#[test]
#[ignore = "requires Chrome and a built hey-boss CLI"]
fn directory_job_editor_saves_reopens_and_switches_triggers() {
    let f=fixture();
    let project="Jobs UI QA";
    f.init(project).unwrap();
    seed::seed(&f,Scenario::JobsUi,project).unwrap();
    let _supervisor=agents::supervisor(&f).unwrap();
    let (_web,base)=web(&f,project);
    let mut p=Page::open(&format!("{base}/jobs#project=named%3AJobs%20UI%20QA"));
    p.wait("document.querySelector('#job-new')?.disabled === false");
    p.eval("document.querySelector('#job-new').click()").unwrap();
    p.wait("!!document.querySelector('#job-trigger')");
    p.eval("window.el=id=>document.getElementById(id); window.pick=(id,value)=>{el(id).querySelector('input[value='+value+']').click();}; pick('job-trigger','file'); pick('job-kind','script'); el('job-name').value='Process arrivals'; el('job-executable').value='/usr/bin/true';").unwrap();
    assert_eq!(p.eval("el('job-clock-fields').disabled && !el('job-directory').validity.valid && !el('job-form').checkValidity()").unwrap(),true);
    p.eval("el('job-directory').value='/example/incoming';el('job-patterns').value='*.png\\n*.jpg';el('job-enabled').checked=false;").unwrap();
    p.command("Emulation.setDeviceMetricsOverride",json!({"width":1280,"height":900,"mobile":false,"deviceScaleFactor":1})).unwrap();
    p.wait("el('job-trigger').getBoundingClientRect().bottom < el('job-kind').getBoundingClientRect().top && el('job-kind').getBoundingClientRect().bottom < el('job-dialog-actions').getBoundingClientRect().top");
    screenshot(&mut p, "out/job-editor", "when-do");
    p.eval("el('job-save').click()").unwrap();
    p.wait("document.querySelector('.job-panel-subtitle')?.textContent.startsWith('Revision 1')");
    p.eval("window.previousEditor = true").unwrap();
    p.command("Page.reload",json!({})).unwrap();
    p.wait("!window.previousEditor && document.querySelector('#job-directory')?.value==='/example/incoming'");
    assert_eq!(p.eval("document.querySelector('#job-patterns').value").unwrap(),"*.png\n*.jpg");
    p.command("Emulation.setDeviceMetricsOverride",json!({"width":390,"height":800,"mobile":false,"deviceScaleFactor":1})).unwrap();
    p.wait("document.documentElement.scrollWidth<=innerWidth && document.querySelector('#job-dialog').scrollWidth<=innerWidth");
    p.eval("document.querySelector('#job-trigger input[value=schedule]').click();").unwrap();
    assert_eq!(p.eval("document.querySelector('#job-folder-fields').disabled && document.querySelector('#job-cron').checkVisibility()").unwrap(),true);
    p.eval(&format!("window.el=id=>document.getElementById(id); el('job-kind').querySelector('input[value=agent]').click(); el('job-model').value='old-model'; el('job-harness').value='hey-boss'; el('job-harness').onchange(); el('job-markdown').value={};", json!(include_str!("../../src/jobs/fixtures/original.md")))).unwrap();
    p.wait("el('job-model-status').textContent.includes('GPT-6.1 Sol') && !el('job-model').checkVisibility() && el('job-form').checkValidity()");
    p.eval("el('job-save').click()").unwrap();
    p.wait("el('job-harness')?.value==='hey-boss' && el('job-model').value==='' && document.querySelector('.job-panel-subtitle')?.textContent.startsWith('Revision 2')");
}

#[test]
#[ignore = "requires Chrome and a built hey-boss CLI"]
fn watch_job_editor_retains_on_demand_trigger_when_saving_prompt() {
    let f = fixture();
    let project = "Watch UI QA";
    f.init(project).unwrap();
    let prompt = f.root.path().join("publish.md");
    fs::write(&prompt, include_str!("../../src/jobs/watch.md")).unwrap();
    let output = f
        .command(&[
            "job",
            "create",
            "--project",
            project,
            "--id",
            "publish-docs",
            "--name",
            "Publish documents",
            "--on-demand",
            "--harness",
            "codex",
            "--instructions",
            prompt.to_str().unwrap(),
            "--json",
        ])
        .output()
        .unwrap();
    assert!(
        output.status.success(),
        "{}",
        String::from_utf8_lossy(&output.stderr)
    );
    let (_web, base) = web(&f, project);
    let mut page = Page::open(&format!(
        "{base}/jobs#project=named%3AWatch%20UI%20QA&job=publish-docs"
    ));
    page.wait("!!document.querySelector('#job-markdown')");
    assert_eq!(page.eval("document.querySelector('#job-clock-fields').disabled && document.querySelector('#job-run').hidden && document.querySelector('#job-trigger input:checked').value==='watch'").unwrap(),true);
    assert_eq!(
        page.eval("document.querySelector('#job-debounce').value")
            .unwrap(),
        "5"
    );
    assert_eq!(
        page.eval("document.querySelector('#job-debounce-unit').value")
            .unwrap(),
        "60"
    );
    assert_eq!(
        page.eval("document.querySelector('#job-auto-pull').checked")
            .unwrap(),
        false
    );
    assert_eq!(
        page.eval("document.querySelector('#job-branch').value")
            .unwrap(),
        "main"
    );
    page.eval("document.querySelector('#job-debounce').value='0'")
        .unwrap();
    assert_eq!(
        page.eval("document.querySelector('#job-form').checkValidity()")
            .unwrap(),
        false
    );
    page.eval("document.querySelector('#job-branch').value='release/docs';document.querySelector('#job-name').value='Publish notes';document.querySelector('#job-debounce').value='10';document.querySelector('#job-auto-pull').checked=true;document.querySelector('#job-save').click()").unwrap();
    page.wait(
        "document.querySelector('.job-panel-subtitle')?.textContent.startsWith('Revision 2')",
    );
    page.eval("window.beforeWatchReload=true").unwrap();
    page.command("Page.reload", json!({})).unwrap();
    page.wait(
        "!window.beforeWatchReload && document.querySelector('#job-name')?.value==='Publish notes'",
    );
    assert_eq!(
        page.eval("document.querySelector('#job-debounce').value")
            .unwrap(),
        "10"
    );
    assert_eq!(
        page.eval("document.querySelector('#job-debounce-unit').value")
            .unwrap(),
        "60"
    );
    assert_eq!(
        page.eval("document.querySelector('#job-trigger input:checked').value")
            .unwrap(),
        "watch"
    );
    assert_eq!(
        page.eval("document.querySelector('#job-auto-pull').checked")
            .unwrap(),
        true
    );
    assert_eq!(
        page.eval("document.querySelector('#job-branch').value")
            .unwrap(),
        "release/docs"
    );
    for (width, label) in [(1280, "desktop"), (390, "phone")] {
        page.command(
            "Emulation.setDeviceMetricsOverride",
            json!({"width":width,"height":900,"mobile":false,"deviceScaleFactor":1}),
        )
        .unwrap();
        page.eval("document.querySelector('#job-watch-fields').scrollIntoView({block:'center'})")
            .unwrap();
        page.wait("document.documentElement.scrollWidth<=innerWidth && document.querySelector('#job-dialog').scrollWidth<=innerWidth");
        screenshot(&mut page, "out/watch-setting", label);
    }
    let output = f
        .command(&[
            "job",
            "view",
            "publish-docs",
            "--project",
            project,
            "--json",
        ])
        .output()
        .unwrap();
    let value: Value = serde_json::from_slice(&output.stdout).unwrap();
    assert_eq!(value["job"]["snapshot"]["definition"]["on_demand"], true);
    assert_eq!(value["job"]["snapshot"]["definition"]["cron"], "");
    assert_eq!(value["job"]["revision"], 2);
    assert_eq!(value["job"]["snapshot"]["definition"]["auto_pull"], true);
    assert_eq!(
        value["job"]["snapshot"]["definition"]["debounce_seconds"],
        600
    );
}

#[test]
#[ignore = "requires a built hey-boss CLI"]
fn named_watch_cli_stops_without_scheduling_or_losing_its_prompt() {
    let f = fixture();
    let project = "Watch CLI QA";
    f.init(project).unwrap();
    let root = f.root.path();
    let git = |args: &[&str]| {
        let out = Command::new("git")
            .current_dir(root)
            .args(args)
            .output()
            .unwrap();
        assert!(
            out.status.success(),
            "{}",
            String::from_utf8_lossy(&out.stderr)
        );
    };
    git(&["init", "-b", "main"]);
    for (key, value) in [
        ("user.name", "Fixture"),
        ("user.email", "fixture@example.com"),
        ("commit.gpgsign", "false"),
        ("core.hooksPath", "/dev/null"),
    ] {
        git(&["config", key, value]);
    }
    fs::create_dir(root.join("docs")).unwrap();
    fs::write(root.join("docs/a.md"), "original\n").unwrap();
    git(&["add", "docs"]);
    git(&["commit", "-m", "Initial"]);
    let missing = f
        .command(&["job", "watch", "publish-docs", "--project", project])
        .current_dir(root.join("docs"))
        .stdin(std::process::Stdio::null())
        .output()
        .unwrap();
    assert!(!missing.status.success());
    assert!(String::from_utf8_lossy(&missing.stderr).contains("needs a prompt"));
    let absent = f
        .command(&["job", "view", "publish-docs", "--project", project])
        .output()
        .unwrap();
    assert!(!absent.status.success());
    let prompt = root.join("publish.md");
    fs::write(&prompt, include_str!("../../src/jobs/watch.md")).unwrap();
    fs::write(root.join("docs/a.md"), "existing edit\n").unwrap();
    let log = root.join("watch.log");

    let mut child = f
        .command(&[
            "job",
            "watch",
            "publish-docs",
            "--project",
            project,
            "--instructions",
            prompt.to_str().unwrap(),
            "--debounce",
            "10m",
            "--auto-pull",
        ])
        .current_dir(root.join("docs"))
        .stderr(fs::File::create(&log).unwrap())
        .spawn()
        .unwrap();
    let deadline = std::time::Instant::now() + std::time::Duration::from_secs(20);
    while !fs::read_to_string(&log)
        .unwrap()
        .contains("Auto-pull enabled")
    {
        assert!(
            child.try_wait().unwrap().is_none(),
            "{}",
            fs::read_to_string(&log).unwrap()
        );
        assert!(
            std::time::Instant::now() < deadline,
            "Watcher never started"
        );
        std::thread::sleep(std::time::Duration::from_millis(50));
    }
    assert!(
        fs::read_to_string(&log)
            .unwrap()
            .contains("600 quiet seconds")
    );
    assert!(
        fs::read_to_string(&log)
            .unwrap()
            .contains("Auto-pull enabled")
    );
    let duplicate = f
        .command(&["job", "watch", "publish-docs", "--project", project])
        .current_dir(root.join("docs"))
        .output()
        .unwrap();
    assert!(!duplicate.status.success());
    assert!(String::from_utf8_lossy(&duplicate.stderr).contains("running watch session"));
    fs::write(root.join("docs/a.md"), "new edit\n").unwrap();
    unsafe {
        libc::kill(child.id() as i32, libc::SIGINT);
    }
    assert!(child.wait().unwrap().success());
    let output = f
        .command(&[
            "job",
            "view",
            "publish-docs",
            "--project",
            project,
            "--json",
        ])
        .output()
        .unwrap();
    let value: Value = serde_json::from_slice(&output.stdout).unwrap();
    assert_eq!(value["job"]["snapshot"]["definition"]["on_demand"], true);
    assert!(value["job"]["last_run"].is_null());
    assert!(
        !value["job"]["snapshot"]["instruction_digest"]
            .as_str()
            .unwrap()
            .is_empty()
    );
    assert_eq!(
        fs::read_to_string(root.join("docs/a.md")).unwrap(),
        "new edit\n"
    );
    assert!(
        value["job"]["snapshot"]["definition"]
            .get("debounce_seconds")
            .is_none(),
        "A one-run override must not become the saved setting"
    );
    assert!(
        value["job"]["snapshot"]["definition"]
            .get("auto_pull")
            .is_none()
    );
    let saved = f
        .command(&[
            "job",
            "edit",
            "publish-docs",
            "--project",
            project,
            "--if-revision",
            "1",
            "--name",
            "Publish docs",
            "--on-demand",
            "--harness",
            "codex",
            "--debounce",
            "7m",
            "--branch",
            "main",
            "--auto-pull",
        ])
        .output()
        .unwrap();
    assert!(
        saved.status.success(),
        "{}",
        String::from_utf8_lossy(&saved.stderr)
    );
    for (override_value, seconds) in [(None, 420), (Some("10m"), 600)] {
        let mut command = f.command(&["job", "watch", "publish-docs", "--project", project]);
        if let Some(value) = override_value {
            command.args(["--debounce", value]);
        }
        let mut child = command
            .current_dir(root.join("docs"))
            .stdin(std::process::Stdio::null())
            .stderr(fs::File::create(&log).unwrap())
            .spawn()
            .unwrap();
        let deadline = std::time::Instant::now() + std::time::Duration::from_secs(20);
        while !fs::read_to_string(&log)
            .unwrap()
            .contains("Auto-pull enabled")
        {
            assert!(
                child.try_wait().unwrap().is_none(),
                "{}",
                fs::read_to_string(&log).unwrap()
            );
            assert!(
                std::time::Instant::now() < deadline,
                "Watcher never started"
            );
            std::thread::sleep(std::time::Duration::from_millis(50));
        }
        assert!(
            fs::read_to_string(&log)
                .unwrap()
                .contains(&format!("{seconds} quiet seconds"))
        );
        assert!(
            fs::read_to_string(&log)
                .unwrap()
                .contains("Auto-pull enabled")
        );
        unsafe {
            libc::kill(child.id() as i32, libc::SIGINT);
        }
        assert!(child.wait().unwrap().success());
    }
    let output = f
        .command(&[
            "job",
            "view",
            "publish-docs",
            "--project",
            project,
            "--json",
        ])
        .output()
        .unwrap();
    let value: Value = serde_json::from_slice(&output.stdout).unwrap();
    assert_eq!(
        value["job"]["snapshot"]["definition"]["debounce_seconds"],
        420
    );
    assert_eq!(value["job"]["snapshot"]["definition"]["auto_pull"], true);

    // Force a transport failure in a real watcher, independent of GitHub access.
    fs::write(root.join(".git/info/exclude"), "*\n").unwrap();
    git(&["commit", "-am", "Save edits"]);
    git(&["clone", ".", "upstream"]);
    fs::write(root.join("upstream/docs/a.md"), "upstream update\n").unwrap();
    git(&[
        "-C",
        "upstream",
        "-c",
        "user.name=Fixture",
        "-c",
        "user.email=fixture@example.com",
        "-c",
        "commit.gpgsign=false",
        "-c",
        "core.hooksPath=/dev/null",
        "commit",
        "-am",
        "Upstream update",
    ]);
    git(&["remote", "add", "elsewhere", "ssh://git@unreachable/repo"]);
    git(&["config", "branch.main.remote", "elsewhere"]);
    git(&["config", "branch.main.merge", "refs/heads/main"]);
    git(&[
        "config",
        "core.sshCommand",
        "sh -c 'echo \"kex_exchange_identification: read: Connection reset by peer\" >&2; exit 255'",
    ]);
    let mut watcher = Service(
        f.command(&["job", "watch", "publish-docs", "--project", project])
            .current_dir(root.join("docs"))
            .stdin(std::process::Stdio::null())
            .stderr(fs::File::create(&log).unwrap())
            .spawn()
            .unwrap(),
    );
    for message in [
        "Auto-pull failed; still watching, retrying in five minutes",
        "Updated main from upstream with rebase.",
    ] {
        let deadline = std::time::Instant::now() + std::time::Duration::from_secs(320);
        while !fs::read_to_string(&log).unwrap().contains(message) {
            assert!(
                watcher.0.try_wait().unwrap().is_none(),
                "{}",
                fs::read_to_string(&log).unwrap()
            );
            assert!(
                std::time::Instant::now() < deadline,
                "{}",
                fs::read_to_string(&log).unwrap()
            );
            std::thread::sleep(std::time::Duration::from_millis(50));
        }
        assert!(watcher.0.try_wait().unwrap().is_none());
        git(&[
            "remote",
            "set-url",
            "elsewhere",
            root.join("upstream").to_str().unwrap(),
        ]);
    }
    assert!(
        fs::read_to_string(&log)
            .unwrap()
            .contains("Connection reset by peer")
    );
    assert_eq!(
        fs::read_to_string(root.join("docs/a.md")).unwrap(),
        "upstream update\n"
    );
    unsafe {
        libc::kill(watcher.0.id() as i32, libc::SIGINT);
    }
    assert!(watcher.0.wait().unwrap().success());
}

#[test]
#[ignore = "requires a built hey-boss CLI"]
fn watch_cli_switches_and_announces_session_branch_without_changing_saved_branch() {
    let f = fixture();
    let project = "Watch branch QA";
    f.init(project).unwrap();
    let root = f.root.path().join("checkout");
    fs::create_dir(&root).unwrap();
    let git = |args: &[&str]| hey_boss::jobs::watch::git(&root, args).unwrap();
    git(&["init", "-b", "main"]);
    for (key, value) in [
        ("user.name", "Fixture"),
        ("user.email", "fixture@example.com"),
        ("commit.gpgsign", "false"),
        ("core.hooksPath", "/dev/null"),
    ] {
        git(&["config", key, value]);
    }
    fs::write(root.join("note.md"), "initial\n").unwrap();
    git(&["add", "note.md"]);
    git(&["commit", "-m", "Initial"]);
    git(&["branch", "release/docs"]);
    fs::write(root.join("note.md"), "local edit\n").unwrap();
    let prompt = f.root.path().join("prompt.md");
    fs::write(&prompt, include_str!("../../src/jobs/watch.md")).unwrap();
    let output = f
        .command(&[
            "job",
            "create",
            "--id",
            "docs",
            "--project",
            project,
            "--name",
            "Docs",
            "--on-demand",
            "--branch",
            "main",
            "--harness",
            "codex",
            "--instructions",
            prompt.to_str().unwrap(),
        ])
        .output()
        .unwrap();
    assert!(
        output.status.success(),
        "{}",
        String::from_utf8_lossy(&output.stderr)
    );
    let log = f.root.path().join("watch.log");
    let mut watcher = Service(
        f.command(&[
            "job",
            "watch",
            "docs",
            "--project",
            project,
            "--branch",
            "release/docs",
        ])
        .current_dir(&root)
        .stdin(std::process::Stdio::null())
        .stderr(fs::File::create(&log).unwrap())
        .spawn()
        .unwrap(),
    );
    let deadline = std::time::Instant::now() + std::time::Duration::from_secs(20);
    while !fs::read_to_string(&log).unwrap().contains("Watching docs") {
        assert!(
            watcher.0.try_wait().unwrap().is_none(),
            "{}",
            fs::read_to_string(&log).unwrap()
        );
        assert!(
            std::time::Instant::now() < deadline,
            "Watcher never started"
        );
        std::thread::sleep(std::time::Duration::from_millis(50));
    }
    assert!(
        fs::read_to_string(&log)
            .unwrap()
            .contains("Switched from main to release/docs.")
    );
    assert_eq!(git(&["symbolic-ref", "--short", "HEAD"]), "release/docs");
    assert_eq!(
        fs::read_to_string(root.join("note.md")).unwrap(),
        "local edit\n"
    );
    unsafe {
        libc::kill(watcher.0.id() as i32, libc::SIGINT);
    }
    assert!(watcher.0.wait().unwrap().success());
    let output = f
        .command(&["job", "view", "docs", "--project", project, "--json"])
        .output()
        .unwrap();
    let value: Value = serde_json::from_slice(&output.stdout).unwrap();
    assert_eq!(value["job"]["snapshot"]["definition"]["branch"], "main");
}
