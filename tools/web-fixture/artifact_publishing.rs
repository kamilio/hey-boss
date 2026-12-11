use super::*;
use std::os::unix::fs::PermissionsExt;

#[test]
#[ignore = "requires Chrome and a built hey-boss CLI"]
fn artifact_publishing_share_open_and_sync() {
    let f = installed_fixture();
    f.init("Publishing QA").unwrap();
    let root = f.root.path();
    let script = root.join("publisher.sh");
    fs::write(&script, "#!/bin/sh\nif test -f \"$(dirname \"$0\")/fail\"; then echo 'Notion unavailable' >&2; exit 1; fi\nprintf '{\"id\":\"remote\",\"url\":\"https://example.com/plan\",\"version\":\"1\"}'\n").unwrap();
    fs::set_permissions(&script, fs::Permissions::from_mode(0o700)).unwrap();
    let notion = json!({"content":"artifact","auto_sync":false,"audience":"organization","command":script,"create":["create","{source}","{audience}"],"read":["read","{id}"],"update":["update","{source}","{audience}"],"fields":{"id":"/id","url":"/url","version":"/version"}});
    let mut claude = notion.clone();
    claude["create"] = json!(["create", "{source}", "--share", "org"]);
    claude["update"] = json!([
        "update",
        "{id}",
        "{source}",
        "--base-version",
        "{version}",
        "--share",
        "org"
    ]);
    fs::write(
        root.join("publishing.yaml"),
        json!({"notion":notion,"claude-markdown":claude}).to_string(),
    )
    .unwrap();
    let created = run(f.command(&[
        "artifact",
        "create",
        "--project",
        "Publishing QA",
        "--title",
        "A plan worth sharing",
        "--body",
        "A focused document with a stable link.",
        "--json",
    ]))
    .unwrap();
    let id = created["artifact"]["id"].as_str().unwrap();
    let (_server, base) = web(&f, "Publishing QA");
    let mut p = Page::open(&format!(
        "{base}/artifacts#project=named%3APublishing+QA&artifact={id}"
    ));
    p.wait("document.querySelector('#artifact-reading')!==null");
    assert_eq!(p.eval("document.querySelector('#artifact-share')!==null && document.querySelector('#artifact-sync')===null").unwrap(), true);
    p.eval("document.querySelector('#artifact-share').click()")
        .unwrap();
    p.wait("document.querySelector('.artifact-share-dialog select option[value=notion]')!==null && !document.querySelector('.artifact-share-dialog [type=submit]').disabled");
    p.eval("document.querySelector('[name=provider]').value='notion'; document.querySelector('[name=provider]').dispatchEvent(new Event('change'))").unwrap();
    assert_eq!(p.eval("!document.querySelector('[data-access]').hidden && document.querySelector('[name=audience]').value==='organization'").unwrap(), true);
    for width in [1440, 390, 320] {
        p.command(
            "Emulation.setDeviceMetricsOverride",
            json!({"width":width,"height":900,"deviceScaleFactor":1,"mobile":false}),
        )
        .unwrap();
        assert_eq!(p.eval("document.documentElement.scrollWidth<=innerWidth+1 && document.querySelector('.artifact-share-dialog').getBoundingClientRect().right<=innerWidth").unwrap(), true);
        screenshot(&mut p, ".artifact-share-check", &format!("dialog-{width}"));
    }
    p.eval("document.querySelector('.artifact-share-dialog [data-cancel]').click()")
        .unwrap();
    p.wait("!document.querySelector('.artifact-share-dialog')");
    p.eval("document.querySelector('#artifact-share').click()")
        .unwrap();
    p.wait("document.querySelector('.artifact-share-dialog select option[value=notion]')!==null && !document.querySelector('.artifact-share-dialog [type=submit]').disabled");
    p.eval("document.querySelector('[name=provider]').value='notion'; document.querySelector('[name=provider]').dispatchEvent(new Event('change'))").unwrap();
    p.eval("document.querySelector('.artifact-share-dialog form').requestSubmit()")
        .unwrap();
    p.wait(
        "document.querySelector('.artifact-open')?.getAttribute('aria-label')==='Open in Notion'",
    );
    assert_eq!(p.eval("document.querySelector('.artifact-open').target==='_blank' && document.querySelector('.artifact-open').rel.includes('noopener')").unwrap(), true);
    assert_eq!(p.eval("document.querySelector('#artifact-sync').title.includes('Manual · Up to date') && !document.querySelector('#artifact-share') && !document.querySelector('.artifact-publications') && document.querySelectorAll('.artifact-document-heading #artifact-sync').length===1").unwrap(),true);
    p.eval("document.querySelector('.artifact-menu').open=true; document.querySelector('#artifact-share-more').click()").unwrap();
    p.wait("document.querySelector('[name=provider]')?.value==='claude-markdown' && !document.querySelector('.artifact-share-dialog [type=submit]').disabled");
    assert_eq!(p.eval("document.querySelector('[name=provider] option:checked').textContent==='Claude' && document.querySelector('[data-access]').hidden && !document.querySelector('[name=auto]').checked && !document.querySelector('.artifact-menu').open").unwrap(), true);
    p.eval("document.querySelector('.artifact-share-dialog form').requestSubmit()")
        .unwrap();
    p.wait("document.querySelectorAll('.artifact-open').length===2");
    assert_eq!(
        p.eval(
            "[...document.querySelectorAll('.artifact-open')].map(a=>a.getAttribute('aria-label'))"
        )
        .unwrap(),
        json!(["Open in Claude", "Open in Notion"])
    );
    assert_eq!(p.eval("document.querySelector('#artifact-sync').title.includes('claude-markdown: Manual · Up to date') && document.querySelector('#artifact-sync').title.includes('notion: Manual · Up to date')").unwrap(), true);
    run(f.command(&[
        "artifact",
        "edit",
        id,
        "--project",
        "Publishing QA",
        "--body",
        "A new revision.",
        "--json",
    ]))
    .unwrap();
    p.command("Page.reload", json!({})).unwrap();
    p.wait("document.querySelector('#artifact-sync')?.title.includes('Changes pending')");
    fs::write(root.join("fail"), "").unwrap();
    p.eval("document.querySelector('#artifact-sync').click()")
        .unwrap();
    p.wait("document.querySelector('.artifact-publication-error')?.textContent.includes('Notion unavailable')");
    assert_eq!(
        p.eval("document.querySelector('.artifact-open').getAttribute('href')")
            .unwrap(),
        "https://example.com/plan"
    );
    fs::remove_file(root.join("fail")).unwrap();
    p.eval("document.querySelector('#artifact-sync').click()")
        .unwrap();
    p.wait("document.querySelector('#artifact-sync').title.includes('Up to date') && !document.querySelector('.artifact-publication-error')");
    for width in [1440, 390, 320] {
        p.command(
            "Emulation.setDeviceMetricsOverride",
            json!({"width":width,"height":900,"deviceScaleFactor":1,"mobile":false}),
        )
        .unwrap();
        assert_eq!(
            p.eval("document.documentElement.scrollWidth<=innerWidth+1")
                .unwrap(),
            true
        );
        screenshot(&mut p, ".artifact-share-check", &format!("sync-{width}"));
    }
}
