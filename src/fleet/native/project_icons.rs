//! Lazy, bounded icon candidates from a configured checkout on its owning machine.
use super::{Result, configuration, context::Context, projects, replica::invalid};
use base64::{Engine, engine::general_purpose::STANDARD};
use regex::Regex;
use serde_json::{Value, json};
use std::{
    collections::BTreeMap,
    fs::OpenOptions,
    io::Read,
    os::unix::fs::OpenOptionsExt,
    path::{Component, Path, PathBuf},
    sync::LazyLock,
};

const IMAGE_BYTES: usize = 2 * 1024 * 1024;
const SOURCE_BYTES: usize = 128 * 1024;
const CANDIDATES: &[&str] = &[
    "favicon.svg",
    "favicon.ico",
    "favicon.png",
    "public/favicon.svg",
    "public/favicon.ico",
    "public/favicon.png",
    "app/favicon.ico",
    "app/favicon.png",
    "app/icon.svg",
    "app/icon.png",
    "app/icon.ico",
    "src/favicon.ico",
    "src/favicon.svg",
    "src/app/favicon.ico",
    "src/app/icon.svg",
    "src/app/icon.png",
    "assets/icon.svg",
    "assets/icon.png",
    "assets/logo.svg",
    "assets/logo.png",
    ".idea/icon.svg",
    "Resources/AppIcon.icns",
    "AppIcon.icns",
    "static/favicon.svg",
    "static/favicon.ico",
    "static/favicon.png",
    "app/favicon.svg",
    "src/app/favicon.svg",
    "src/app/favicon.png",
];
const SOURCES: &[&str] = &[
    "index.html",
    "public/index.html",
    "app/routes/__root.tsx",
    "src/routes/__root.tsx",
    "app/root.tsx",
    "src/root.tsx",
    "src/index.html",
];
const COUNT: usize = 1 + CANDIDATES.len() + SOURCES.len() * 2 + 1;

pub(super) fn request(ctx: &Context, request: &Value) -> Result<Value> {
    let project = request["project"]
        .as_str()
        .filter(|s| !s.is_empty() && s.len() <= 2048)
        .ok_or_else(|| invalid("Missing configured icon project"))?;
    let cwd = request["cwd"]
        .as_str()
        .filter(|s| s.len() <= 4096 && Path::new(s).is_absolute())
        .ok_or_else(|| invalid("Icon checkout must be the absolute owning-machine path"))?;
    let after = match request.get("after") {
        None => 0,
        Some(value) => value
            .as_u64()
            .filter(|n| *n <= COUNT as u64)
            .ok_or_else(|| invalid("Invalid project icon candidate cursor"))?
            as usize,
    };
    let configured = if ctx.service_role()? == "agent" {
        ctx.read_json(&ctx.state.join("fleet-agent.json"), json!({}))?["projects"].clone()
    } else if ctx.desired.exists() && configuration::is_yaml(&ctx.desired) {
        configuration::load(ctx)?["document"]["machines"]["local"]["projects"].clone()
    } else {
        ctx.read_json(&ctx.desired, json!({}))?["machines"]["local"]["projects"].clone()
    };
    let _: projects::Checkout = serde_json::from_value(configured[project].clone())?;
    let resolved = projects::project_status(
        &json!({project: &configured[project]}),
        &projects::resolved(ctx)?,
    );
    let spec = &resolved[project];
    if spec["resolved_path"].as_str() != Some(cwd) {
        return Err(invalid(
            "Icon request does not match a resolved configured checkout on this machine",
        ));
    }
    let root = Path::new(cwd).canonicalize()?;
    if !root.is_dir() {
        return Err(invalid("Configured icon checkout is unavailable"));
    }
    Ok(candidate(&ctx.home, &root, spec["icon"].as_str(), after))
}

fn candidate(home: &Path, root: &Path, icon: Option<&str>, after: usize) -> Value {
    let mut source: Option<(usize, Option<String>)> = None;
    for index in after..COUNT {
        let explicit = index == 0;
        let path = if explicit {
            icon.map(|path| {
                if path == "~" {
                    home.to_owned()
                } else if let Some(path) = path.strip_prefix("~/") {
                    home.join(path)
                } else if Path::new(path).is_absolute() {
                    PathBuf::from(path)
                } else {
                    root.join(path)
                }
            })
        } else if index <= CANDIDATES.len() {
            Some(root.join(CANDIDATES[index - 1]))
        } else if index == COUNT - 1 {
            Some(root.join("web/favicon.png"))
        } else {
            let offset = index - 1 - CANDIDATES.len();
            let source_index = offset / 2;
            if source
                .as_ref()
                .is_none_or(|(prior, _)| *prior != source_index)
            {
                let href = contained(root, &root.join(SOURCES[source_index]))
                    .and_then(|path| read(&path, SOURCE_BYTES, true))
                    .and_then(|bytes| icon_href(&String::from_utf8_lossy(&bytes)));
                source = Some((source_index, href));
            }
            source
                .as_ref()
                .and_then(|(_, href)| href.as_deref())
                .and_then(|href| {
                    let href = href.trim();
                    if href.contains(':') || href.starts_with("//") {
                        return None;
                    }
                    let relative = href.strip_prefix('/').unwrap_or(href);
                    if Path::new(relative).components().any(|part| {
                        matches!(
                            part,
                            Component::ParentDir | Component::RootDir | Component::Prefix(_)
                        )
                    }) {
                        return None;
                    }
                    Some(if offset % 2 == 0 {
                        root.join("public").join(relative)
                    } else {
                        root.join(relative)
                    })
                })
        };
        let path = path.and_then(|path| {
            if explicit {
                Some(path)
            } else {
                contained(root, &path)
            }
        });
        let Some(bytes) = path.and_then(|path| read(&path, IMAGE_BYTES, false)) else {
            continue;
        };
        let Some(extension) = image_extension(&bytes) else {
            continue;
        };
        return json!({"ok":true,"icon":{"data":STANDARD.encode(bytes),"extension":extension,"next":index+1}});
    }
    json!({"ok":true,"icon":null})
}

fn contained(root: &Path, path: &Path) -> Option<PathBuf> {
    path.canonicalize()
        .ok()
        .filter(|path| path.starts_with(root))
}

fn read(path: &Path, limit: usize, prefix: bool) -> Option<Vec<u8>> {
    let file = OpenOptions::new()
        .read(true)
        .custom_flags(libc::O_NONBLOCK | libc::O_CLOEXEC)
        .open(path)
        .ok()?;
    let meta = file.metadata().ok()?;
    if !meta.is_file() || meta.len() == 0 || (!prefix && meta.len() > limit as u64) {
        return None;
    }
    let mut bytes = Vec::with_capacity(meta.len().min(limit as u64) as usize);
    file.take(if prefix { limit } else { limit + 1 } as u64)
        .read_to_end(&mut bytes)
        .ok()?;
    (!bytes.is_empty() && bytes.len() <= limit).then_some(bytes)
}

fn image_extension(bytes: &[u8]) -> Option<&'static str> {
    if bytes.starts_with(b"\x89PNG\r\n\x1a\n") {
        Some("png")
    } else if bytes.starts_with(b"\0\0\x01\0") {
        Some("ico")
    } else if bytes.starts_with(b"icns") {
        Some("icns")
    } else if bytes.starts_with(b"\xff\xd8\xff") {
        Some("jpg")
    } else if bytes.starts_with(b"GIF87a") || bytes.starts_with(b"GIF89a") {
        Some("gif")
    } else if bytes.starts_with(b"RIFF") && bytes.get(8..12) == Some(b"WEBP") {
        Some("webp")
    } else if bytes.starts_with(b"BM") {
        Some("bmp")
    } else if bytes.starts_with(b"II*\0") || bytes.starts_with(b"MM\0*") {
        Some("tiff")
    } else {
        static SVG: LazyLock<Regex> = LazyLock::new(|| {
            Regex::new(r"(?is)^\s*(?:<\?xml[^>]*\?>\s*)?(?:(?:<!--.*?-->|<!DOCTYPE\s+svg\b[^\[>]*(?:\[[^\]]*\])?\s*>)\s*)*<svg(?:\s|/?>)").unwrap()
        });
        std::str::from_utf8(bytes)
            .ok()
            .filter(|text| SVG.is_match(text.trim_start_matches('\u{feff}')))
            .map(|_| "svg")
    }
}

fn icon_href(source: &str) -> Option<String> {
    static LINKS: LazyLock<Regex> = LazyLock::new(|| Regex::new(r"(?i)<link\b[^<>]*>").unwrap());
    static ATTRIBUTES: LazyLock<Regex> = LazyLock::new(|| {
        Regex::new(r#"([^\t\n\f\r "'<>/=]+)(?:[\t\n\f\r ]*=[\t\n\f\r ]*(?:"([^"]*)"|'([^']*)'|([^\t\n\f\r >]+)))?"#).unwrap()
    });
    for link in LINKS.find_iter(source) {
        let tag = &link.as_str()[5..link.as_str().len() - 1];
        let mut attributes = BTreeMap::new();
        for attribute in ATTRIBUTES.captures_iter(tag) {
            let value =
                (2..=4).find_map(|n| attribute.get(n).map(|value| (value.as_str(), n != 4)));
            attributes
                .entry(attribute[1].to_ascii_lowercase())
                .or_insert(value.unwrap_or(("", false)));
        }
        if !attributes.get("rel").is_some_and(|(rel, _)| {
            rel.split_ascii_whitespace()
                .any(|token| token.eq_ignore_ascii_case("icon"))
        }) {
            continue;
        }
        let Some((href, quoted)) = attributes.get("href") else {
            continue;
        };
        if !quoted && href.starts_with('{') {
            continue;
        }
        let href = href.split('?').next().unwrap();
        if !href.is_empty() {
            return Some(href.into());
        }
    }
    static REL: LazyLock<Regex> =
        LazyLock::new(|| Regex::new(r#"(?i)\brel\s*:\s*["']([^"']*)["']"#).unwrap());
    static HREF: LazyLock<Regex> =
        LazyLock::new(|| Regex::new(r#"(?i)\bhref\s*:\s*["']([^"'?]+)"#).unwrap());
    for fragment in source.split('}') {
        if REL.captures_iter(fragment).any(|rel| {
            rel[1]
                .split_ascii_whitespace()
                .any(|token| token.eq_ignore_ascii_case("icon"))
        }) {
            if let Some(href) = HREF.captures(fragment) {
                return Some(href[1].into());
            }
        }
    }
    None
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::{
        fs,
        sync::{Arc, atomic::AtomicBool},
    };

    const SVG: &[u8] = b"<svg xmlns=\"http://www.w3.org/2000/svg\" viewBox=\"0 0 16 16\"><rect width=\"16\" height=\"16\"/></svg>";
    fn directory() -> tempfile::TempDir {
        tempfile::Builder::new()
            .prefix(".hb-icon-")
            .tempdir_in(std::env::current_dir().unwrap())
            .unwrap()
    }
    fn bytes(value: &Value) -> Vec<u8> {
        STANDARD
            .decode(value["icon"]["data"].as_str().unwrap())
            .unwrap()
    }
    fn write(root: &Path, path: &str, data: &[u8]) {
        let path = root.join(path);
        fs::create_dir_all(path.parent().unwrap()).unwrap();
        fs::write(path, data).unwrap();
    }

    #[test]
    fn project_icons_accept_svg_doctype_without_reading_external_definitions() {
        for source in [
            r#"<?xml version="1.0"?><!DOCTYPE svg PUBLIC "-//W3C//DTD SVG 1.1//EN" "http://www.w3.org/Graphics/SVG/1.1/DTD/svg11.dtd"><svg xmlns="http://www.w3.org/2000/svg"/>"#,
            r#"<?xml version="1.0"?><!-- brand --><!DOCTYPE svg [<!ENTITY label "Icon">]><svg xmlns="http://www.w3.org/2000/svg"/>"#,
        ] {
            assert_eq!(image_extension(source.as_bytes()), Some("svg"));
        }
        assert_eq!(
            image_extension(b"<!DOCTYPE html><html>Not an icon</html>"),
            None
        );
    }

    #[test]
    fn project_icons_override_fallback_and_decode_continuation_are_ordered() {
        let dir = directory();
        let root = dir.path();
        let broken = b"<svg broken>";
        write(root, "custom.svg", broken);
        write(root, "favicon.svg", SVG);
        let first = candidate(root, root, Some("custom.svg"), 0);
        assert_eq!(bytes(&first), broken);
        assert_eq!(first["icon"]["extension"], "svg");
        let next = candidate(
            root,
            root,
            Some("custom.svg"),
            first["icon"]["next"].as_u64().unwrap() as usize,
        );
        assert_eq!(bytes(&next), SVG);
        assert!(next["icon"]["next"].as_u64().unwrap() > first["icon"]["next"].as_u64().unwrap());
        write(root, "custom.svg", b"private non-image text");
        assert_eq!(bytes(&candidate(root, root, Some("custom.svg"), 0)), SVG);
        assert_eq!(bytes(&candidate(root, root, Some("missing.svg"), 0)), SVG);
        assert!(candidate(root, root, None, COUNT)["icon"].is_null());
    }

    #[test]
    fn project_icons_source_declarations_match_t3_order_and_html_attributes() {
        for (source, expected) in [
            (r#"<link rel=icon href=/brand.svg>"#, Some("/brand.svg")),
            (
                r#"<link rel="icon" href="/brand.svg?v=2" href="/wrong.svg">"#,
                Some("/brand.svg"),
            ),
            (
                r#"<link rel="stylesheet" rel="icon" href="/wrong.svg">"#,
                None,
            ),
            (r#"<link rel="apple-touch-icon" href="/wrong.svg">"#, None),
            (r#"<link rel="icon" href={brand}>"#, None),
            (
                r#"{ rel: 'shortcut icon', href: '/brand.svg?v=2' }"#,
                Some("/brand.svg"),
            ),
            (
                r#"{ REL: 'shortcut icon', HREF: '/brand.svg' }"#,
                Some("/brand.svg"),
            ),
        ] {
            assert_eq!(icon_href(source).as_deref(), expected, "{source}");
        }
        let dir = directory();
        let root = dir.path();
        write(
            root,
            "index.html",
            br#"<link rel="icon" href="/brand.svg">"#,
        );
        write(root, "public/brand.svg", SVG);
        write(root, "brand.svg", b"<svg id=\"second\"/>");
        assert_eq!(bytes(&candidate(root, root, None, 0)), SVG);
        write(root, "app/favicon.png", b"\x89PNG\r\n\x1a\nfirst");
        write(root, "app/icon.svg", b"<svg id=\"later\"/>");
        assert_eq!(candidate(root, root, None, 0)["icon"]["extension"], "png");
    }

    #[test]
    fn project_icons_skip_large_files_fifo_and_discovered_symlink_escapes() {
        let dir = directory();
        let root = dir.path();
        let outside = directory();
        write(outside.path(), "outside.svg", SVG);
        std::os::unix::fs::symlink(outside.path().join("outside.svg"), root.join("favicon.svg"))
            .unwrap();
        assert!(candidate(root, root, None, 0)["icon"].is_null());
        fs::remove_file(root.join("favicon.svg")).unwrap();
        let fifo = std::ffi::CString::new(root.join("favicon.svg").as_os_str().as_encoded_bytes())
            .unwrap();
        assert_eq!(unsafe { libc::mkfifo(fifo.as_ptr(), 0o600) }, 0);
        let started = std::time::Instant::now();
        assert!(candidate(root, root, None, 0)["icon"].is_null());
        assert!(started.elapsed() < std::time::Duration::from_secs(1));
        fs::remove_file(root.join("favicon.svg")).unwrap();
        write(root, "favicon.svg", &vec![b'x'; IMAGE_BYTES + 1]);
        write(
            root,
            "index.html",
            format!(
                "{}<link rel=icon href=/brand.svg>",
                " ".repeat(SOURCE_BYTES)
            )
            .as_bytes(),
        );
        write(root, "public/brand.svg", SVG);
        assert!(candidate(root, root, None, 0)["icon"].is_null());
        write(
            root,
            "index.html",
            br#"<link rel="icon" href="https://example.com/icon.svg">"#,
        );
        assert!(candidate(root, root, None, 0)["icon"].is_null());
        write(root, "web/favicon.png", b"\x89PNG\r\n\x1a\nlast");
        assert_eq!(candidate(root, root, None, 0)["icon"]["extension"], "png");
    }

    #[test]
    fn project_icons_owner_and_local_transport_require_configured_receipts_without_sessions() {
        let dir = directory();
        let root = dir.path();
        let cwd = root.join("repo");
        fs::create_dir(&cwd).unwrap();
        let ctx = Context {
            home: root.to_owned(),
            state: root.to_owned(),
            desired: root.join("fleet.json"),
            binary: std::env::current_exe().unwrap(),
            path: root.join("issues.db"),
            node: "owner-node".into(),
            stop: Arc::new(AtomicBool::new(false)),
        };
        drop(crate::issues::Store::open(&ctx.path).unwrap());
        super::super::replica::ensure_metadata(&ctx.db().unwrap()).unwrap();
        let project = "github.com/acme/icons";
        let checkout = json!({"git":"git@github.com:acme/icons.git","path":"~/repo"});
        let key = super::super::context::hash(&json!({"id":project,"checkout":checkout}));
        let mut spec = checkout;
        spec["icon"] = json!("~/custom.svg");
        ctx.atomic_json(
            &ctx.desired,
            &json!({"machines":{"local":{"projects":{project:spec}}}}),
        )
        .unwrap();
        ctx.atomic_json(
            &ctx.state.join("project-checkouts.json"),
            &json!({project:{"key":key,"path":cwd}}),
        )
        .unwrap();
        write(root, "custom.svg", SVG);
        let query = json!({"kind":"agent_session","action":"icon","host":"owner-node","project":project,"cwd":cwd,"after":0});
        let icon = super::super::distributed::local_request(&ctx, &query).unwrap();
        assert_eq!(bytes(&icon), SVG);
        let mut wrong = query.clone();
        wrong["cwd"] = json!(root);
        assert!(request(&ctx, &wrong).is_err());
        wrong = query.clone();
        wrong["after"] = json!(COUNT + 1);
        assert!(request(&ctx, &wrong).is_err());
        wrong = query.clone();
        wrong["project"] = json!("other");
        assert!(request(&ctx, &wrong).is_err());
        assert!(!root.join("agent-sessions").exists());
        assert_eq!(
            ctx.db()
                .unwrap()
                .query_row("SELECT count(*) FROM issue_workers", [], |row| row
                    .get::<_, i64>(0))
                .unwrap(),
            0
        );
        ctx.atomic_json(
            &ctx.state.join("project-checkouts.json"),
            &json!({project:{"key":"stale","path":cwd}}),
        )
        .unwrap();
        assert!(request(&ctx, &query).is_err());
    }
}
