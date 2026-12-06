use super::*;

fn viewer(web: &Web, source: &str) -> Reply {
    let mut url = reqwest::Url::parse("http://localhost/api/viewer").unwrap();
    url.query_pairs_mut().append_pair("url", source);
    web.http(
        "GET",
        &format!("{}?{}", url.path(), url.query().unwrap()),
        &[],
        b"",
    )
}

#[test]
fn viewer_reads_existing_resources_without_writes_and_rejects_other_routes() {
    let web = Web::start();
    web.ok(json!({"action":"create","title":"Viewer issue","body":"# Read only\n\n<script>alert(1)</script>","labels":[]}));
    let artifact = web.ok(json!({"action":"artifact","operation":{"command":"create","title":"Viewer document","body":"**Document body**"}}));
    let id = artifact["artifact"]["id"].as_str().unwrap();
    let issue = format!("http://hey-boss.test/#project={}&issue=1", web.project);
    let document = format!(
        "http://hey-boss.test/artifacts#project={}&artifact={id}",
        web.project
    );
    let before = web.ok(json!({"action":"view","number":1}));
    let result = viewer(&web, &issue);
    assert_eq!(result.status, 200);
    assert_eq!(result.json()["issue"]["title"], "Viewer issue");
    assert!(
        !result.json()["issue"]["body_html"]
            .as_str()
            .unwrap()
            .contains("<script>")
    );
    let result = viewer(&web, &document);
    assert_eq!(result.status, 200);
    assert!(
        result.json()["artifact"]["body_html"]
            .as_str()
            .unwrap()
            .contains("<strong>Document body</strong>")
    );
    assert_eq!(web.ok(json!({"action":"view","number":1})), before);
    assert_eq!(
        viewer(&web, &issue.replace("issue=1", "issue=999")).status,
        404
    );
    for source in [
        "http://localhost/secrets",
        "http://localhost/",
        "http://localhost/pages",
        "file:///etc/passwd",
    ] {
        assert_eq!(viewer(&web, source).status, 400, "{source}");
    }
    assert_eq!(web.http("POST", "/api/viewer", &[], b"{}").status, 404);
    assert_eq!(
        web.http(
            "GET",
            "/api/viewer?url=http%3A%2F%2Flocalhost%2F",
            &[("Sec-Fetch-Site", "cross-site")],
            b""
        )
        .status,
        403
    );
    let shell = web.http(
        "GET",
        "/viewer",
        &[
            ("Sec-Fetch-Site", "cross-site"),
            ("Sec-Fetch-Mode", "navigate"),
            ("Sec-Fetch-Dest", "document"),
        ],
        b"",
    );
    assert_eq!(shell.status, 200);
    assert!(String::from_utf8(shell.body).unwrap().contains("Read only"));
}

#[test]
fn viewer_uses_published_content_capabilities_and_checks_files_and_deletion() {
    let web = Web::start();
    let site = web.root.join("site");
    fs::create_dir_all(site.join("charts")).unwrap();
    fs::write(site.join("index.html"), "<h1>Report</h1>").unwrap();
    fs::write(site.join("charts/a+b.html"), "<h1>Chart</h1>").unwrap();
    let database = web.root.join("issues.db");
    hey_boss::pages::publish(&database, &site, "report").unwrap();
    let source = "http://hey-boss.test/pages/report/charts/a%2Bb.html?theme=dark#section";
    let result = viewer(&web, source);
    assert_eq!(
        result.status,
        200,
        "{}",
        String::from_utf8_lossy(&result.body)
    );
    let value = result.json();
    let content = value["content_url"].as_str().unwrap();
    assert!(content.starts_with("/page-content/"));
    assert!(content.ends_with("/charts/a+b.html?theme=dark#section"));
    let response = web.http("GET", content.split('#').next().unwrap(), &[], b"");
    assert_eq!(response.status, 200);
    assert_eq!(response.body, b"<h1>Chart</h1>");
    assert_eq!(
        viewer(&web, "http://localhost/pages/report/missing.html").status,
        404
    );
    hey_boss::pages::delete(&database, "report").unwrap();
    assert_eq!(viewer(&web, source).status, 404);
    assert_eq!(
        web.http("GET", content.split('#').next().unwrap(), &[], b"")
            .status,
        404
    );
}
