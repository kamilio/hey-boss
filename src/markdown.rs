mod native;
mod safe_html;
pub use native::render_native_document;
// CommonMark/GFM parsing with controlled HTML and native document presentations.
use linkify::{LinkFinder, LinkKind};
use pulldown_cmark::{
    CodeBlockKind, Event, Options, Parser, Tag, TagEnd, TextMergeWithOffset, html,
};

fn safe_destination(value: &str) -> bool {
    let value = value.trim();
    if value.chars().any(char::is_control) {
        return false;
    }
    let Some((scheme, _)) = value.split_once(':') else {
        return true;
    };
    if scheme.contains(['/', '#', '?']) {
        return true;
    }
    matches!(
        scheme.to_ascii_lowercase().as_str(),
        "https" | "http" | "file" | "mailto"
    )
}

pub fn render_document(source: &str) -> String {
    render(source, false)
}
/// Render with parser-derived source line anchors for native document review.
pub fn render_review_document(source: &str) -> String {
    render(source, true)
}
/// Controlled Markdown HTML for embedding in an existing document.
pub fn render_fragment(source: &str) -> String {
    if is_html_document(source) {
        return html_preview_source(source);
    }
    render_body(source, false, true)
}

fn html_preview_source(source: &str) -> String {
    format!(
        "<pre tabindex=\"0\"><code class=\"language-html-render\">{}</code></pre>\n",
        crate::syntax::escape(source)
    )
}

pub(crate) fn is_html_document(source: &str) -> bool {
    let source = source.trim_start_matches('\u{feff}').trim_start();
    ["<!doctype html", "<html", "<head", "<body"]
        .iter()
        .any(|prefix| {
            source
                .get(..prefix.len())
                .is_some_and(|start| start.eq_ignore_ascii_case(prefix))
                && source
                    .as_bytes()
                    .get(prefix.len())
                    .is_some_and(|b| b.is_ascii_whitespace() || *b == b'>')
        })
}

#[derive(serde::Serialize)]
pub(super) struct WebDocument {
    document: String,
    frame: &'static str,
    policy: &'static str,
}

fn needs_web_reader(source: &str) -> bool {
    is_html_document(source)
        || Parser::new_ext(source, parser_options()).any(|event| match event {
            Event::Html(_) | Event::InlineHtml(_) => true,
            Event::Start(Tag::CodeBlock(CodeBlockKind::Fenced(info))) => {
                info.split_whitespace().eq(["html", "render"])
                    || matches!(info.split_whitespace().next(), Some("falstad" | "circuit"))
            }
            _ => false,
        })
}

fn web_document(source: &str) -> WebDocument {
    use base64::Engine;
    use sha2::{Digest, Sha256};
    let script = format!("{}\n{}",
        include_str!("issues/web/html-preview.js"), include_str!("../assets/circuit-preview/circuits.js"));
    let hash = base64::engine::general_purpose::STANDARD.encode(Sha256::digest(script.as_bytes()));
    let document = render("", false)
        .replace("default-src 'none'; style-src 'unsafe-inline'; img-src https: http: data:; base-uri 'none'; form-action 'none'", &format!("default-src 'none'; script-src 'sha256-{hash}'; style-src 'unsafe-inline'; img-src hey-boss-preview: data:; frame-src hey-boss-preview: https: http:; base-uri 'none'; form-action 'none'"))
        .replace("</style></head>", &format!("{}\n:root{{--text:var(--fg);--solid:var(--bg);--accent:var(--link);--hover:var(--code);--danger:#b64559}}\n</style><script>{script}</script></head>", include_str!("issues/web/html-preview.css")))
        .replace("<article></article>", &format!("<article class=\"markdown\">{}</article>", render_fragment(source)));
    WebDocument {
        document,
        frame: include_str!("issues/web/html-preview.html"),
        policy: include_str!("issues/web/html-preview.csp").trim(),
    }
}
/// Share the reader's dialect with document selection matching.
pub(crate) fn parser_options() -> Options {
    Options::ENABLE_TABLES
        | Options::ENABLE_STRIKETHROUGH
        | Options::ENABLE_TASKLISTS
        | Options::ENABLE_FOOTNOTES
        | Options::ENABLE_GFM
        | Options::ENABLE_YAML_STYLE_METADATA_BLOCKS
}
fn render_body(source: &str, source_map: bool, embedded: bool) -> String {
    let options = parser_options();
    let source = source.strip_prefix('\u{feff}').unwrap_or(source);
    let line_starts: Vec<usize> = std::iter::once(0)
        .chain(source.match_indices('\n').map(|(i, _)| i + 1))
        .collect();
    let line_at = |offset: usize| line_starts.partition_point(|start| *start <= offset).max(1);
    let mut has_html = false;
    let mut events: Vec<_> = TextMergeWithOffset::new(Parser::new_ext(source, options).into_offset_iter()).map(
        |(event, range)| {
            let event = match event {
                Event::Html(text) | Event::InlineHtml(text) if embedded => {
                    has_html = true;
                    Event::Html(text)
                }
                // Native text/review exports retain their literal HTML dialect.
                Event::Html(text) | Event::InlineHtml(text) => {
                    let escaped = crate::syntax::escape(&text);
                    Event::Html(if source_map {
                        let start = line_at(range.start);
                        let end = line_at(range.end.saturating_sub(1));
                        format!("<span data-source-start=\"{start}\" data-source-end=\"{end}\">{escaped}</span>").into()
                    } else {
                        escaped.into()
                    })
                }
                Event::Start(mut tag) => {
                    match &mut tag {
                        Tag::Link { dest_url, .. } | Tag::Image { dest_url, .. }
                            if !safe_destination(dest_url) =>
                        {
                            *dest_url = "".into();
                        }
                        _ => {}
                    }
                    Event::Start(tag)
                }
                other => other,
            };
            (event, range)
        },
    ).collect();
    let mut list_sizes = Vec::new();
    let mut list_stack = Vec::new();
    let mut item_stack = Vec::new();
    let mut nested_items = std::collections::HashSet::new();
    for (index, (event, _)) in events.iter().enumerate() {
        match event {
            Event::Start(Tag::List(_)) => {
                if let Some(&item) = item_stack.last() {
                    nested_items.insert(item);
                }
                list_stack.push(list_sizes.len());
                list_sizes.push(0usize);
            }
            Event::Start(Tag::Item) => {
                item_stack.push(index);
                if let Some(&list) = list_stack.last() {
                    list_sizes[list] += 1;
                }
            }
            Event::End(TagEnd::List(_)) => {
                if let Some(list) = list_stack.pop()
                    && let Some(&parent) = list_stack.last()
                {
                    list_sizes[parent] += list_sizes[list];
                }
            }
            Event::End(TagEnd::Item) => {
                item_stack.pop();
            }
            _ => {}
        }
    }
    for index in 0..events.len() {
        let Event::TaskListMarker(checked) = events[index].0 else {
            continue;
        };
        let item = if index > 1 && matches!(events[index - 1].0, Event::Start(Tag::Paragraph)) {
            index - 2
        } else {
            index - 1
        };
        if matches!(events[item].0, Event::Start(Tag::Item)) && !nested_items.contains(&item) {
            events[item].0 = Event::Html("<li class=\"markdown-task\">".into());
        }
        let mut label = String::new();
        for (event, _) in &events[index + 1..] {
            match event {
                Event::End(TagEnd::Paragraph | TagEnd::Item) | Event::Start(Tag::List(_)) => break,
                Event::Text(text) | Event::Code(text) => {
                    label.push_str(&crate::syntax::escape(text))
                }
                Event::Html(text) if !source_map => {
                    if embedded {
                        label.push_str(&crate::syntax::escape(text));
                    } else {
                        label.push_str(text);
                    }
                }
                Event::SoftBreak | Event::HardBreak => label.push(' '),
                _ => {}
            }
        }
        let label = if label.trim().is_empty() {
            "Task"
        } else {
            label.trim()
        };
        events[index].0 = Event::Html(
            format!(
                "<input disabled=\"\" type=\"checkbox\"{} aria-label=\"{label}\"{} />",
                if checked { " checked=\"\"" } else { "" },
                if embedded {
                    format!(" data-task-line=\"{}\"", line_at(events[index].1.start))
                } else {
                    String::new()
                }
            )
            .into(),
        );
    }
    let mut styled = Vec::new();
    let mut events = events.into_iter().peekable();
    let mut image_depth = 0;
    let mut literal_depth = 0;
    let mut finder = LinkFinder::new();
    let mut list_index = 0;
    finder.url_must_have_scheme(false);
    while let Some((event, range)) = events.next() {
        if matches!(event, Event::Start(Tag::Image { .. })) {
            image_depth += 1;
        }
        if matches!(event, Event::End(TagEnd::Image)) {
            image_depth -= 1;
        }
        match &event {
            Event::Start(Tag::Link { .. } | Tag::CodeBlock(CodeBlockKind::Indented)) => {
                literal_depth += 1;
            }
            Event::End(TagEnd::Link | TagEnd::CodeBlock) => literal_depth -= 1,
            _ => {}
        }
        if embedded && let Event::Start(Tag::List(start)) = &event {
            // Decorate parser-owned lists before mixing in author HTML.
            let class = if list_sizes[list_index] <= 120 {
                " class=\"markdown-short-list\""
            } else {
                ""
            };
            list_index += 1;
            styled.push(Event::Html(
                match start {
                    Some(1) => format!("<ol{class}>\n"),
                    Some(start) => format!("<ol{class} start=\"{start}\">\n"),
                    None => format!("<ul{class}>\n"),
                }
                .into(),
            ));
        } else if let Event::Start(Tag::CodeBlock(CodeBlockKind::Fenced(info))) = &event {
            let language = info.split_whitespace().next().unwrap_or("");
            let mut code = String::new();
            let mut code_events = Vec::new();
            let mut code_start = range.start;
            let mut saw_code = false;
            for (next, code_range) in events.by_ref() {
                if matches!(next, Event::End(TagEnd::CodeBlock)) {
                    break;
                }
                if let Event::Text(text) = &next {
                    if !saw_code {
                        code_start = code_range.start;
                        saw_code = true;
                    }
                    code.push_str(text);
                }
                code_events.push(next);
            }
            if embedded && info.split_whitespace().eq(["html", "render"]) {
                styled.push(Event::Html(html_preview_source(&code).into()));
            } else if source_map {
                let mut highlighted = String::new();
                for (index, line) in code.split_inclusive('\n').enumerate() {
                    let number = line_at(code_start) + index;
                    let text = crate::syntax::highlight(line, language)
                        .unwrap_or_else(|| crate::syntax::escape(line));
                    highlighted.push_str(&format!("<span data-source-start=\"{number}\" data-source-end=\"{number}\">{text}</span>"));
                }
                styled.push(Event::Html(
                    format!(
                        "<pre><code class=\"language-{}\">{highlighted}</code></pre>\n",
                        crate::syntax::escape(language)
                    )
                    .into(),
                ));
            } else if let Some(highlighted) = crate::syntax::highlight(&code, language) {
                styled.push(Event::Html(
                    format!(
                        "<pre><code class=\"language-{}\">{highlighted}</code></pre>\n",
                        crate::syntax::escape(language)
                    )
                    .into(),
                ));
            } else {
                styled.push(event);
                styled.extend(code_events);
                styled.push(Event::End(TagEnd::CodeBlock));
            }
        } else if image_depth == 0
            && let Event::Text(text) = &event
        {
            let linked = (literal_depth == 0)
                .then(|| autolink_text(text, &finder))
                .flatten();
            if source_map {
                let start = line_at(range.start);
                let end = line_at(range.end.saturating_sub(1));
                styled.push(Event::Html(
                    format!(
                        "<span data-source-start=\"{start}\" data-source-end=\"{end}\">{}</span>",
                        linked.unwrap_or_else(|| crate::syntax::escape(text))
                    )
                    .into(),
                ));
            } else if let Some(linked) = linked {
                styled.push(Event::Html(linked.into()));
            } else {
                styled.push(event);
            }
        } else {
            styled.push(event);
        }
    }
    let mut body = String::new();
    html::push_html(&mut body, styled.into_iter());
    if embedded {
        for alignment in ["left", "center", "right"] {
            body = body.replace(
                &format!(" style=\"text-align: {alignment}\""),
                &format!(" class=\"markdown-align-{alignment}\""),
            );
        }
        body = body.replace("<pre>", "<pre tabindex=\"0\">");
        // Sanitize the complete tree, so HTML spanning Markdown paragraphs stays
        // balanced. Plain Markdown avoids the extra HTML parse entirely.
        if has_html {
            body = safe_html::clean(&body);
        }
    }
    body
}

/// Link prose only, after Markdown parsing, so code and explicit link labels stay
/// literal. Linkify handles punctuation, balanced parentheses and Unicode.
fn autolink_text(text: &str, finder: &LinkFinder) -> Option<String> {
    let mut html = String::new();
    let mut end = 0;
    for link in finder.links(text) {
        let label = link.as_str();
        let lower = label.to_ascii_lowercase();
        let destination = match link.kind() {
            LinkKind::Email => format!("mailto:{label}"),
            LinkKind::Url if lower.starts_with("www.") => format!("https://{label}"),
            LinkKind::Url if lower.starts_with("https://") || lower.starts_with("http://") => {
                label.to_owned()
            }
            _ => continue,
        };
        if !safe_destination(&destination) {
            continue;
        }
        html.push_str(&crate::syntax::escape(&text[end..link.start()]));
        html.push_str(&format!(
            "<a href=\"{}\">{}</a>",
            crate::syntax::escape(&destination),
            crate::syntax::escape(label)
        ));
        end = link.end();
    }
    if end == 0 {
        return None;
    }
    html.push_str(&crate::syntax::escape(&text[end..]));
    Some(html)
}
fn render(source: &str, source_map: bool) -> String {
    let body = render_body(source, source_map, false);
    format!(
        r#"<!doctype html><html><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<meta http-equiv="Content-Security-Policy" content="default-src 'none'; style-src 'unsafe-inline'; img-src https: http: data:; base-uri 'none'; form-action 'none'">
<style>
:root {{ color-scheme: light dark; --bg:#fff; --fg:#202124; --muted:#63666b; --line:#e3e5e8; --code:#f4f5f7; --link:#0068d9; }}
@media(prefers-color-scheme:dark) {{ :root {{ --bg:#1e1f22; --fg:#eceef1; --muted:#a6aab2; --line:#393b40; --code:#282a2f; --link:#78b5ff; }} }}
* {{ box-sizing:border-box; }} body {{ margin:0; background:var(--bg); color:var(--fg); font:16px/1.6 -apple-system,BlinkMacSystemFont,sans-serif; overflow-wrap:anywhere; }}
article {{ max-width:800px; margin:auto; padding:40px 40px 64px; }}
h1,h2,h3,h4,h5,h6 {{ line-height:1.25; letter-spacing:-.025em; margin:1.6em 0 .65em; font-weight:650; }}
h1 {{ font-size:32px; }} h2 {{ font-size:24px; }} h3 {{ font-size:20px; }} h4,h5,h6 {{ font-size:16px; }} article>:first-child {{ margin-top:0; }}
p,ul,ol,blockquote,pre,table {{ margin:0 0 1.15em; }} li>p {{ margin:.35em 0; }} ul,ol {{ padding-left:1.65em; }} li>ul,li>ol {{ margin:.3em 0; }} li+li {{ margin-top:.2em; }}
a {{ color:var(--link); text-decoration:none; }} a:hover {{ text-decoration:underline; }} a:focus-visible {{ outline:2px solid var(--link); outline-offset:3px; border-radius:3px; }}
code,pre {{ font-family:ui-monospace,SFMono-Regular,Menlo,monospace; font-size:13px; }} code {{ background:var(--code); padding:.15em .35em; border-radius:4px; }}
pre {{ background:var(--code); padding:16px; border:1px solid var(--line); border-radius:10px; overflow-x:auto; overflow-wrap:normal; line-height:1.55; }} .token-comment {{ color:var(--muted); font-style:italic; }} .token-keyword {{ color:#9950a6; }} .token-string {{ color:#9a402c; }} .token-number,.token-constant {{ color:#256b9c; }} .token-key,.token-type {{ color:#6e558f; }} .token-insert {{ color:#287a45; }} .token-delete {{ color:#b43d43; }}
@media(prefers-color-scheme:dark) {{ .token-keyword {{ color:#dba4e1; }} .token-string {{ color:#e7ad91; }} .token-number,.token-constant {{ color:#89c0ef; }} .token-key,.token-type {{ color:#c4b2e4; }} .token-insert {{ color:#9fd4ac; }} .token-delete {{ color:#efa4a9; }} }}
pre code {{ background:none; padding:0; white-space:pre; }}
blockquote {{ border-left:3px solid var(--line); padding:.2em 0 .2em 16px; color:var(--muted); }} blockquote>:last-child {{ margin-bottom:0; }}
blockquote[class^=markdown-alert] {{ border-radius:8px; padding:12px 16px; color:var(--fg); background:var(--code); }}
blockquote[class^=markdown-alert]::before {{ display:block; font-weight:650; margin-bottom:6px; }}
.markdown-alert-note {{ border-color:#448aff; }} .markdown-alert-note::before {{ content:"Note"; color:#448aff; }}
.markdown-alert-tip {{ border-color:#36a565; }} .markdown-alert-tip::before {{ content:"Tip"; color:#36a565; }}
.markdown-alert-important {{ border-color:#9970dd; }} .markdown-alert-important::before {{ content:"Important"; color:#9970dd; }}
.markdown-alert-warning {{ border-color:#c18313; }} .markdown-alert-warning::before {{ content:"Warning"; color:#c18313; }}
.markdown-alert-caution {{ border-color:#e05555; }} .markdown-alert-caution::before {{ content:"Caution"; color:#e05555; }}
table {{ border-collapse:collapse; display:block; max-width:100%; overflow-x:auto; overflow-wrap:normal; font-size:14px; }} th,td {{ padding:9px 13px; border:1px solid var(--line); vertical-align:top; }} th {{ background:var(--code); text-align:left; font-weight:600; }} th code,td code {{ white-space:nowrap; }}
hr {{ border:0; border-top:1px solid var(--line); margin:28px 0; }} img {{ max-width:100%; height:auto; border-radius:8px; }} input[type=checkbox] {{ accent-color:var(--link); margin-right:.45em; }}
.footnote-definition {{ font-size:13px; color:var(--muted); }} .footnote-definition-label {{ float:left; margin-right:.6em; }}
@media(max-width:500px) {{ article {{ padding:24px 22px 48px; }} h1 {{ font-size:26px; }} }}
</style></head><body><article>{body}</article></body></html>"#
    )
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn falstad_files_and_fences_use_the_live_native_reader() {
        let path = std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("tests/fixtures/rc.falstad");
        let (source, attachment) = crate::document::read_file(&path).unwrap();
        assert!(attachment.is_none());
        for text in [source, "```circuit\nr 0 0 80 0 0 1000\n```".to_owned()] {
            let document: serde_json::Value = serde_json::from_str(&render_native_document(&text)).unwrap();
            let html = document["web"]["document"].as_str().unwrap();
            assert!(html.contains("HeyBossCircuits"));
            assert!(html.contains("script-src 'sha256-"));
            assert!(!html.contains("https://falstad.com"));
        }
    }
    #[test]
    fn native_links_stay_literal_in_code_and_deep_documents_remain_readable() {
        let source = "Visit https://example.com and agent@example.com.\n\n`https://code.example.com` [unsafe](javascript:alert)";
        let document = render_native_document(source);
        assert!(document.contains("\"url\":\"https://example.com\""));
        assert!(document.contains("\"url\":\"mailto:agent@example.com\""));
        assert!(!document.contains("\"url\":\"https://code.example.com\""));
        assert!(!document.contains("javascript:"));
        let nested = format!("{}Deep document 🌍", "> ".repeat(200));
        let result: serde_json::Value =
            serde_json::from_str(&render_native_document(&nested)).unwrap();
        assert_eq!(result["type"], "code");
        assert_eq!(result["value"], nested);
    }
    #[test]
    fn native_document_preserves_structures_and_exact_source_lines() {
        let source = "---\ntitle: Hidden\n---\n\n# Heading 🌍\n\n- [x] **Done**\n  - Nested\n\n| Name | Value |\n|---|---:|\n| a | 2 |\n\n> [!WARNING]\n> Be careful\n\n```rust\nlet first = true;\nlet second = 2;\n```\n\n[link](https://example.com)\n\n<script>literal</script>";
        let document: serde_json::Value =
            serde_json::from_str(&render_native_document(source)).unwrap();
        fn collect<'a>(
            node: &'a serde_json::Value,
            kind: &str,
            out: &mut Vec<&'a serde_json::Value>,
        ) {
            if node["type"] == kind {
                out.push(node);
            }
            if let Some(children) = node["children"].as_array() {
                for child in children {
                    collect(child, kind, out);
                }
            }
        }
        for kind in [
            "heading",
            "list",
            "listItem",
            "table",
            "tableRow",
            "tableCell",
            "alert",
            "code",
            "link",
            "html",
            "strong",
            "task",
        ] {
            let mut nodes = vec![];
            collect(&document, kind, &mut nodes);
            assert!(!nodes.is_empty(), "Missing {kind}");
        }
        let mut code = vec![];
        collect(&document, "code", &mut code);
        assert_eq!(code[0]["lineStart"], 18);
        assert_eq!(code[0]["value"], "let first = true;\nlet second = 2;\n");
        let joined: String = code[0]["tokens"]
            .as_array()
            .unwrap()
            .iter()
            .map(|token| token["value"].as_str().unwrap())
            .collect();
        assert_eq!(joined, code[0]["value"].as_str().unwrap());
        assert!(
            code[0]["tokens"]
                .as_array()
                .unwrap()
                .iter()
                .any(|token| token["kind"] == "keyword")
        );
    }
    #[test]
    fn bare_links_handle_pr_urls_punctuation_entities_and_unicode() {
        let html = render_fragment(
            "PRs:\n- https://github.com/example-org/demo2/pull/14920\n- https://github.com/example-org/demo2/pull/14921\n\nSee (https://example.com/a_(b)). https://example.com/?a=1&amp;b=2, **www.example.com** or agent@example.com. 日本語 https://example.com/日本語.\n\nA filename: report.md",
        );
        for destination in [
            "https://github.com/example-org/demo2/pull/14920",
            "https://github.com/example-org/demo2/pull/14921",
            "https://example.com/a_(b)",
            "https://example.com/?a=1&amp;b=2",
            "https://www.example.com",
            "mailto:agent@example.com",
            "https://example.com/日本語",
        ] {
            assert!(html.contains(&format!("href=\"{destination}\"")), "{html}");
        }
        assert!(html.contains("</a>)."), "{html}");
        assert!(!html.contains("href=\"https://report.md"));
    }

    #[test]
    fn autolinks_preserve_code_existing_links_images_and_script_safety() {
        let html = render_fragment(
            "`https://inline.example.com`\n\n```text\nhttps://fenced.example.com\n```\n\n    https://indented.example.com\n\n[https://label.example.com](https://destination.example.com)\n\n<https://automatic.example.com>\n\n![https://alt.example.com](https://image.example.com/a.png)\n\n<script>https://script.example.com</script>\n\njavascript://evil.example.com data:text/html,test [bad](javascript:alert(1))\n\nhttps://example.com/?q=\" onmouseover=\"alert(1)\"",
        );
        assert_eq!(html.matches("<a ").count(), 4, "{html}");
        for literal in ["inline", "fenced", "indented", "label", "alt", "script"] {
            assert!(
                !html.contains(&format!("href=\"https://{literal}.example.com")),
                "{html}"
            );
        }
        assert!(html.contains("alt=\"https://alt.example.com\""), "{html}");
        assert!(!html.contains("href=\"javascript:"));
        assert!(!html.contains("<script>"));
        assert!(
            !html
                .split('<')
                .filter_map(|part| part.split_once('>'))
                .any(|(tag, _)| tag.contains(" onmouseover=")),
            "{html}"
        );
    }

    #[test]
    fn fragment_table_alignment_works_without_inline_styles() {
        let html = render_fragment("| Left | Center | Right |\n|:---|:---:|---:|\n| a | b | c |");
        for alignment in ["left", "center", "right"] {
            assert_eq!(
                html.matches(&format!("class=\"markdown-align-{alignment}\""))
                    .count(),
                2,
                "{html}"
            );
        }
        assert!(!html.contains("style="));
    }

    #[test]
    fn fragment_tasks_have_names_and_code_can_scroll_with_the_keyboard() {
        let html = render_fragment(
            "- [x] Keep **context** and `code`\n- [ ] Review <script>literally</script>\n\n```unknown\nwide code\n```\n\n    indented code\n",
        );
        assert!(
            html.contains("aria-label=\"Keep context and code\""),
            "{html}"
        );
        assert_eq!(
            html.matches("<li class=\"markdown-task\">").count(),
            2,
            "{html}"
        );
        assert!(
            html.contains("aria-label=\"Review &lt;script&gt;literally&lt;/script&gt;\""),
            "{html}"
        );
        assert_eq!(html.matches("<pre tabindex=\"0\">").count(), 2, "{html}");
        assert!(
            html.contains("disabled=\"\" type=\"checkbox\" checked=\"\""),
            "{html}"
        );
        let nested = render_fragment("- [ ] Parent \"quoted\"\n  - [x] Child\n");
        assert!(
            nested.contains("aria-label=\"Parent &quot;quoted&quot;\""),
            "{nested}"
        );
        assert!(nested.contains("aria-label=\"Child\""), "{nested}");
        let review = render_review_document("- [x] <b>literal</b> and context\n");
        assert!(!review.contains("aria-label=\"<span"), "{review}");
    }

    #[test]
    fn fragment_list_containment_leaves_long_nested_outlines_measurable() {
        let mut source = "- [x] Parent\n".to_owned();
        for index in 0..150 {
            source.push_str(&format!("  - [x] Child {index}\n"));
        }
        let html = render_fragment(&source);
        assert!(!html.contains("markdown-short-list"), "{html}");
        assert_eq!(
            html.matches("<li class=\"markdown-task\">").count(),
            150,
            "{html}"
        );
        assert!(html.contains("aria-label=\"Parent\""), "{html}");
        assert!(
            render_fragment("3. First\n4. Second\n")
                .contains("<ol class=\"markdown-short-list\" start=\"3\">")
        );
        assert!(render_document("3. First\n4. Second\n").contains("<ol start=\"3\">"));
    }

    #[test]
    fn review_source_map_tracks_multiline_markdown_and_code_without_enabling_html() {
        let source = "# Heading\n\nSelected **paragraph**.\nNext line 🌍.\n\n```rust\nlet first = true;\nlet second = false;\n```\n\n![diagram](https://example.com/image.png)";
        let html = render_review_document(source);
        for line in [3, 4, 7, 8] {
            assert!(html.contains(&format!("data-source-start=\"{line}\"")));
        }
        assert!(html.contains("alt=\"diagram\""));
        assert!(html.contains("token-keyword"));
        assert!(!html.contains("<script>"));
        let raw = render_review_document("# Review\n\n<script>literal</script>");
        assert!(raw.contains("data-source-start=\"3\""));
        assert!(raw.contains("&lt;script&gt;literal&lt;/script&gt;"));
    }
    #[test]
    fn renders_nested_lists_tables_tasks_and_fenced_code() {
        let html = render_document(
            "# Report\n\n- parent\n  - **child**\n\n| A | B |\n|---|---|\n| one | two |\n\n- [x] done\n\n```rust\nlet x = \"<tag>\";\n```\n\n~~old~~",
        );
        for expected in [
            "<h1>Report</h1>",
            "<strong>child</strong>",
            "<table>",
            "type=\"checkbox\"",
            "language-rust",
            "&lt;tag&gt;",
            "<del>old</del>",
        ] {
            assert!(html.contains(expected), "{expected}");
        }
    }
    #[test]
    fn raw_html_is_literal_and_document_blocks_scripts() {
        let html = render_document(
            "<script>alert('x')</script>\n\n<img src=x onerror=alert(1)>\n\n[link](https://example.com)",
        );
        assert!(!html.contains("<script>"));
        assert!(!html.contains("<img src=x"));
        assert!(html.contains("&lt;script&gt;"));
        assert!(html.contains("default-src 'none'"));
        assert!(html.contains("href=\"https://example.com\""));
    }
}
