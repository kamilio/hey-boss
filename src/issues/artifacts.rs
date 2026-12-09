use super::{body, get_issue};
use crate::artifacts::Operation;
use crate::database::Connection;
use crate::issues::{Error, Project, Result};
use rusqlite::{OptionalExtension, params};
use serde_json::{Value, json};
use std::io::Read;

pub(super) const SCHEMA: &str = "
CREATE TABLE IF NOT EXISTS artifacts(project_id TEXT NOT NULL REFERENCES projects(id),id TEXT NOT NULL,title TEXT NOT NULL,body TEXT NOT NULL,version INTEGER NOT NULL DEFAULT 1,archived INTEGER NOT NULL DEFAULT 0,created_at INTEGER NOT NULL,updated_at INTEGER NOT NULL,PRIMARY KEY(project_id,id));
CREATE INDEX IF NOT EXISTS artifacts_recent ON artifacts(project_id,archived,updated_at DESC,id);
CREATE TABLE IF NOT EXISTS artifact_comments(id INTEGER PRIMARY KEY AUTOINCREMENT,project_id TEXT NOT NULL,artifact_id TEXT NOT NULL,parent INTEGER REFERENCES artifact_comments(id),author TEXT NOT NULL,body TEXT NOT NULL,quote TEXT,prefix TEXT,suffix TEXT,resolved INTEGER NOT NULL DEFAULT 0,created_at INTEGER NOT NULL,FOREIGN KEY(project_id,artifact_id) REFERENCES artifacts(project_id,id));
CREATE INDEX IF NOT EXISTS artifact_comment_document ON artifact_comments(project_id,artifact_id,id);
CREATE TABLE IF NOT EXISTS artifact_links(project_id TEXT NOT NULL,artifact_id TEXT NOT NULL,kind TEXT NOT NULL,target TEXT NOT NULL,created_at INTEGER NOT NULL,PRIMARY KEY(project_id,artifact_id,kind,target),FOREIGN KEY(project_id,artifact_id) REFERENCES artifacts(project_id,id));
CREATE INDEX IF NOT EXISTS artifact_link_target ON artifact_links(project_id,kind,target);
";
pub(super) fn migrate(db: &Connection) -> Result<()> {
    if !db.query_row(
        "SELECT EXISTS(SELECT 1 FROM pragma_table_info('artifacts') WHERE name='icon')",
        [],
        |r| r.get::<_, bool>(0),
    )? {
        let tx = crate::database::Transaction::new_unchecked(
            db,
            rusqlite::TransactionBehavior::Immediate,
        )?;
        if !tx.query_row(
            "SELECT EXISTS(SELECT 1 FROM pragma_table_info('artifacts') WHERE name='icon')",
            [],
            |r| r.get::<_, bool>(0),
        )? {
            tx.execute_batch("ALTER TABLE artifacts ADD COLUMN icon TEXT NOT NULL DEFAULT '';")?;
        }
        tx.commit()?;
    }
    Ok(())
}
fn row(r: &crate::database::Row<'_>) -> rusqlite::Result<Value> {
    Ok(
        json!({"id":r.get::<_,String>(0)?,"title":r.get::<_,String>(1)?,"body":r.get::<_,String>(2)?,"version":r.get::<_,i64>(3)?,"archived":r.get::<_,bool>(4)?,"created_at":r.get::<_,i64>(5)?,"updated_at":r.get::<_,i64>(6)?,"icon":r.get::<_,String>(7)?}),
    )
}

// The list query supplies only a small prefix, never a whole document. Parse it
// as Markdown so links, formatting and front matter don't leak into the excerpt.
fn preview(source: &str, title: &str) -> String {
    use pulldown_cmark::{Event, Parser, Tag, TagEnd};
    let mut text = String::new();
    let mut heading = String::new();
    let mut in_heading = false;
    let mut skip = false;
    for event in Parser::new_ext(source, crate::markdown::parser_options()) {
        match event {
            Event::Start(Tag::MetadataBlock(_) | Tag::CodeBlock(_)) => skip = true,
            Event::End(TagEnd::MetadataBlock(_) | TagEnd::CodeBlock) => skip = false,
            _ if skip => continue,
            Event::Start(Tag::Heading { .. }) => {
                in_heading = true;
                heading.clear();
            }
            Event::End(TagEnd::Heading(_)) => {
                if !heading.trim().eq_ignore_ascii_case(title.trim()) {
                    text.push_str(&heading);
                    text.push(' ');
                }
                in_heading = false;
            }
            Event::Text(value) | Event::Code(value) => {
                if in_heading {
                    heading.push_str(&value);
                } else {
                    text.push_str(&value);
                }
            }
            Event::SoftBreak
            | Event::HardBreak
            | Event::End(TagEnd::Paragraph | TagEnd::Item | TagEnd::TableCell) => text.push(' '),
            _ => {}
        }
    }
    let text = text.split_whitespace().collect::<Vec<_>>().join(" ");
    if text.chars().count() <= 240 {
        return text;
    }
    let mut short: String = text.chars().take(240).collect();
    if let Some(boundary) = short.rfind(char::is_whitespace)
        && short[boundary..].chars().count() < 30
    {
        short.truncate(boundary);
    }
    short.push('…');
    short
}
pub(super) fn get(db: &Connection, p: &str, id: &str) -> Result<Value> {
    let mut artifact = db.query_row("SELECT id,title,body,version,archived,created_at,updated_at,icon FROM artifacts WHERE project_id=?1 AND id=?2",params![p,id],row).optional()?.ok_or_else(||Error::new("not_found","Artifact not found in this project"))?;
    let origin: Option<String> = db.query_row(
        "SELECT origin FROM artifacts WHERE project_id=?1 AND id=?2",
        params![p, id],
        |r| r.get(0),
    )?;
    artifact["origin"] = origin
        .map(|s| serde_json::from_str(&s))
        .transpose()?
        .unwrap_or(Value::Null);
    Ok(artifact)
}
fn target(
    db: &Connection,
    p: &Project,
    issue: Option<i64>,
    check: bool,
) -> Result<(String, String)> {
    if let Some(n) = issue {
        if check {
            get_issue(db, &p.id, n, false)?;
        }
        return Ok(("issue".into(), n.to_string()));
    }
    Err(Error::invalid("Specify an issue number"))
}
pub(super) fn links(db: &Connection, p: &Project, issue: Option<i64>) -> Result<Value> {
    let (kind, target) = target(db, p, issue, false)?;
    let mut stmt=db.prepare("SELECT a.id,a.title,'',a.version,a.archived,a.created_at,a.updated_at,a.icon FROM artifact_links l JOIN artifacts a ON a.project_id=l.project_id AND a.id=l.artifact_id WHERE l.project_id=?1 AND l.kind=?2 AND l.target=?3 ORDER BY a.updated_at DESC,a.id LIMIT 1001")?;
    let mut rows = stmt
        .query_map(params![p.id, kind, target], row)?
        .collect::<rusqlite::Result<Vec<_>>>()?;
    let more = rows.len() > 1000;
    rows.truncate(1000);
    Ok(json!({"ok":true,"project":p,"artifacts":rows,"more":more}))
}

pub(super) fn view(db: &Connection, p: &Project, id: &str) -> Result<Value> {
    let mut artifact = get(db, &p.id, id)?;
    let source = artifact["body"].as_str().unwrap();
    let rendered = crate::markdown::render_fragment(source).replace(
        "src=\"/attachments/f-",
        "data-attachment-src=\"/attachments/f-",
    );
    let mut stmt=db.prepare("SELECT id,parent,author,body,quote,prefix,suffix,resolved,created_at FROM artifact_comments WHERE project_id=?1 AND artifact_id=?2 ORDER BY id LIMIT 1001")?;
    let mut comments=stmt.query_map(params![p.id,id],|r|Ok(json!({"id":r.get::<_,i64>(0)?,"parent":r.get::<_,Option<i64>>(1)?,"author":r.get::<_,String>(2)?,"body":r.get::<_,String>(3)?,"quote":r.get::<_,Option<String>>(4)?,"prefix":r.get::<_,Option<String>>(5)?,"suffix":r.get::<_,Option<String>>(6)?,"resolved":r.get::<_,bool>(7)?,"created_at":r.get::<_,i64>(8)?})))?.collect::<rusqlite::Result<Vec<_>>>()?;
    let plain = rendered_text(&rendered);
    for c in &mut comments {
        c["outdated"] = json!(c["quote"].as_str().is_some_and(|q| !anchor_matches(
            &plain,
            q,
            c["prefix"].as_str().unwrap_or(""),
            c["suffix"].as_str().unwrap_or("")
        )));
        c["body_html"] = json!(crate::markdown::render_fragment(
            c["body"].as_str().unwrap()
        ));
    }
    let more = comments.len() > 1000;
    comments.truncate(1000);
    let mut stmt=db.prepare("SELECT l.kind,l.target,(SELECT title FROM issues WHERE project_id=l.project_id AND number=CAST(l.target AS INTEGER)) FROM artifact_links l WHERE l.project_id=?1 AND l.artifact_id=?2 AND l.kind='issue' ORDER BY l.created_at LIMIT 1000")?;
    let backlinks=stmt.query_map(params![p.id,id],|r|Ok(json!({"kind":r.get::<_,String>(0)?,"target":r.get::<_,String>(1)?,"title":r.get::<_,Option<String>>(2)?})))?.collect::<rusqlite::Result<Vec<_>>>()?;
    artifact["body_html"] = json!(rendered);
    artifact["publications"] = super::artifact_publishing::list(db, &p.id, id, &artifact)?;
    let result = json!({"ok":true,"project":p,"artifact":artifact,"comments":comments,"more_comments":more,"backlinks":backlinks});
    if serde_json::to_vec(&result)?.len() > crate::issues::WIRE_LIMIT - 65536 {
        return Err(Error::invalid(
            "Rendered artifact exceeds the response budget; shorten the document or comment",
        ));
    }
    Ok(result)
}
// The browser anchors against the rendered reading surface, not Markdown syntax.
fn rendered_text(html: &str) -> String {
    let mut text = String::new();
    let mut tag = false;
    let mut quote = None;
    // This is our escaped renderer output. Match DOM text without inventing
    // separators between adjacent cells or dropping generated footnote numbers.
    for c in html.chars() {
        if tag {
            if quote == Some(c) {
                quote = None;
            } else if quote.is_none() {
                match c {
                    '\'' | '"' => quote = Some(c),
                    '>' => tag = false,
                    _ => {}
                }
            }
        } else if c == '<' {
            tag = true;
        } else {
            text.push(c);
        }
    }
    html_escape::decode_html_entities(&text)
        .split_whitespace()
        .collect::<Vec<_>>()
        .join(" ")
}
fn anchor_matches(text: &str, quote: &str, prefix: &str, suffix: &str) -> bool {
    let normalize = |s: &str| s.split_whitespace().collect::<Vec<_>>().join(" ");
    let quote = normalize(quote);
    let prefix = normalize(prefix);
    let suffix = normalize(suffix);
    text.match_indices(&quote).any(|(i, q)| {
        text[..i].trim_end().ends_with(&prefix)
            && text[i + q.len()..].trim_start().starts_with(&suffix)
    })
}
pub(super) fn execute(
    db: &Connection,
    p: &Project,
    op: &Operation,
    actor: Option<&crate::issues::Actor>,
    now: i64,
) -> Result<Value> {
    let author = actor.map(|a| a.id.as_str()).unwrap_or("");
    match op {
        Operation::Preview { body } => {
            return Ok(
                json!({"ok":true,"html":crate::markdown::render_fragment(body).replace("src=\"/attachments/f-", "data-attachment-src=\"/attachments/f-"),"local_files":crate::artifacts::import::local_destinations(body)?}),
            );
        }
        Operation::List {
            query,
            archived,
            offset,
        } => {
            let mut stmt=db.prepare("SELECT id,title,'',version,archived,created_at,updated_at,icon,substr(body,1,4096) FROM artifacts WHERE project_id=?1 AND archived=?2 AND (?3='' OR instr(lower(title),lower(?3))>0 OR instr(lower(body),lower(?3))>0) ORDER BY updated_at DESC,id LIMIT 51 OFFSET ?4")?;
            let mut rows = stmt
                .query_map(
                    params![
                        p.id,
                        archived,
                        query.as_deref().unwrap_or(""),
                        *offset as i64
                    ],
                    |r| {
                        let mut value = row(r)?;
                        value["preview"] = json!(preview(
                            &r.get::<_, String>(8)?,
                            value["title"].as_str().unwrap()
                        ));
                        Ok(value)
                    },
                )?
                .collect::<rusqlite::Result<Vec<_>>>()?;
            let more = rows.len() > 50;
            rows.truncate(50);
            return Ok(json!({"ok":true,"project":p,"artifacts":rows,"more":more}));
        }
        Operation::Links { issue } => return links(db, p, *issue),
        Operation::Create {
            title,
            icon,
            body: text,
            issue,
        } => {
            crate::issues::project_features::Feature::Artifacts.require(db, p)?;
            let mut bytes = [0u8; 16];
            std::fs::File::open("/dev/urandom")?.read_exact(&mut bytes)?;
            let id = format!(
                "a-{}",
                bytes.iter().map(|b| format!("{b:02x}")).collect::<String>()
            );
            let origin = actor
                .map(|a| crate::issues::provenance::capture(db, a, now))
                .transpose()?;
            db.execute("INSERT INTO artifacts(project_id,id,title,body,created_at,updated_at,origin,icon) VALUES(?1,?2,?3,?4,?5,?5,?6,?7)",params![p.id,id,title,text,now,origin,icon.as_deref().unwrap_or("")])?;
            if issue.is_some() {
                let (kind, target) = target(db, p, *issue, true)?;
                db.execute(
                    "INSERT INTO artifact_links VALUES(?1,?2,?3,?4,?5)",
                    params![p.id, id, kind, target, now],
                )?;
            }
            return view(db, p, &id);
        }
        _ => {}
    }
    let id = match op {
        Operation::View { id }
        | Operation::Edit { id, .. }
        | Operation::Archive { id, .. }
        | Operation::Delete { id, .. }
        | Operation::Comment { id, .. }
        | Operation::Resolve { id, .. }
        | Operation::Link { id, .. }
        | Operation::Unlink { id, .. } => id,
        _ => unreachable!(),
    };
    let artifact = get(db, &p.id, id)?;
    match op {
        Operation::Delete { if_version, .. } => {
            if artifact["version"] != *if_version {
                return Err(Error::conflict("Artifact changed; reload before deleting"));
            }
            let mut stmt = db.prepare("SELECT id FROM file_attachments WHERE project_id=?1 AND kind='artifact' AND target=?2")?;
            let files = stmt
                .query_map(params![p.id, id], |r| r.get::<_, String>(0))?
                .collect::<rusqlite::Result<Vec<_>>>()?;
            db.execute("DELETE FROM file_attachments WHERE project_id=?1 AND kind='artifact' AND target=?2", params![p.id, id])?;
            db.execute(
                "DELETE FROM artifact_comments WHERE project_id=?1 AND artifact_id=?2",
                params![p.id, id],
            )?;
            db.execute(
                "DELETE FROM artifact_links WHERE project_id=?1 AND artifact_id=?2",
                params![p.id, id],
            )?;
            db.execute(
                "DELETE FROM artifact_exports WHERE project_id=?1 AND artifact_id=?2",
                params![p.id, id],
            )?;
            db.execute(
                "DELETE FROM artifacts WHERE project_id=?1 AND id=?2",
                params![p.id, id],
            )?;
            // Keep only file IDs in the receipt, so post-commit cleanup can be
            // retried after interruption without retaining the deleted document.
            return Ok(json!({"ok":true,"project":p,"deleted":id,"removed_files":files}));
        }
        Operation::Edit {
            title,
            icon,
            body: text,
            if_version,
            ..
        } => {
            if artifact["version"] != *if_version {
                return Err(Error::conflict(
                    "Artifact changed on another device. Your draft is preserved; reload the latest revision before merging.",
                ));
            }
            db.execute("UPDATE artifacts SET title=?3,body=?4,version=version+1,updated_at=?5,icon=?6 WHERE project_id=?1 AND id=?2",params![p.id,id,title.as_deref().unwrap_or(artifact["title"].as_str().unwrap()),text.as_deref().unwrap_or(artifact["body"].as_str().unwrap()),now,icon.as_deref().unwrap_or(artifact["icon"].as_str().unwrap())])?;
        }
        Operation::Archive {
            archived,
            if_version,
            ..
        } => {
            if artifact["version"] != *if_version {
                return Err(Error::conflict(
                    "Artifact changed; reload before archiving/restoring",
                ));
            }
            db.execute("UPDATE artifacts SET archived=?3,version=version+1,updated_at=?4 WHERE project_id=?1 AND id=?2",params![p.id,id,archived,now])?;
        }
        Operation::Comment {
            body: text,
            quote,
            prefix,
            suffix,
            parent,
            ..
        } => {
            body(text, true)?;
            // Bound full threads to the read budget; never omit saved replies silently.
            let (count,size):(i64,i64)=db.query_row("SELECT count(*),coalesce(sum(length(CAST(body AS BLOB))),0) FROM artifact_comments WHERE project_id=?1 AND artifact_id=?2",params![p.id,id],|r|Ok((r.get(0)?,r.get(1)?)))?;
            if count >= 1000 || size + text.len() as i64 > 8 * 1024 * 1024 {
                return Err(Error::invalid(
                    "This document has reached its comment limit",
                ));
            }
            if let Some(parent) = parent {
                let valid:bool=db.query_row("SELECT EXISTS(SELECT 1 FROM artifact_comments WHERE project_id=?1 AND artifact_id=?2 AND id=?3 AND parent IS NULL)",params![p.id,id,parent],|r|r.get(0))?;
                if !valid {
                    return Err(Error::invalid(
                        "Reply must reference a thread in this artifact",
                    ));
                }
            }
            db.execute("INSERT INTO artifact_comments(project_id,artifact_id,parent,author,body,quote,prefix,suffix,created_at) VALUES(?1,?2,?3,?4,?5,?6,?7,?8,?9)",params![p.id,id,parent,author,text,quote,prefix,suffix,now])?;
            db.execute(
                "UPDATE artifacts SET updated_at=?3 WHERE project_id=?1 AND id=?2",
                params![p.id, id, now],
            )?;
        }
        Operation::Resolve {
            comment_id,
            resolved,
            ..
        } => {
            if db.execute("UPDATE artifact_comments SET resolved=?4 WHERE project_id=?1 AND artifact_id=?2 AND id=?3 AND parent IS NULL",params![p.id,id,comment_id,resolved])?==0 {return Err(Error::new("not_found","Comment thread not found"));}
            db.execute(
                "UPDATE artifacts SET updated_at=?3 WHERE project_id=?1 AND id=?2",
                params![p.id, id, now],
            )?;
        }
        Operation::Link { issue, .. } | Operation::Unlink { issue, .. } => {
            let linking = matches!(op, Operation::Link { .. });
            let (kind, target) = target(db, p, *issue, linking)?;
            if linking {
                db.execute(
                    "INSERT OR IGNORE INTO artifact_links VALUES(?1,?2,?3,?4,?5)",
                    params![p.id, id, kind, target, now],
                )?;
            } else {
                db.execute("DELETE FROM artifact_links WHERE project_id=?1 AND artifact_id=?2 AND kind=?3 AND target=?4",params![p.id,id,kind,target])?;
            }
        }
        _ => {}
    }
    view(db, p, id)
}

pub(super) struct PreparedImport {
    uploads: Vec<crate::attachments::PreparedUpload>,
    replacements: std::collections::BTreeMap<String, String>,
}

pub(super) fn prepare_import(
    db: &Connection,
    root: &std::path::Path,
    p: &Project,
    op: &Operation,
    disk: &mut crate::attachments::DiskChange,
) -> Result<Option<PreparedImport>> {
    let Operation::Import { operation, files } = op else {
        return Ok(None);
    };
    crate::attachments::check_authority(db)?;
    if matches!(operation.as_ref(), Operation::Create { .. }) {
        crate::issues::project_features::Feature::Artifacts.require(db, p)?;
    }
    // Reject an already-invalid target before touching disk. The mutation still
    // checks these conditions again after acquiring the writer.
    match operation.as_ref() {
        Operation::Create { issue, .. } if issue.is_some() => {
            target(db, p, *issue, true)?;
        }
        Operation::Edit { id, if_version, .. } if get(db, &p.id, id)?["version"] != *if_version => {
            return Err(Error::conflict(
                "Artifact changed on another device. Your draft is preserved; reload the latest revision before merging.",
            ));
        }
        _ => {}
    }
    let mut replacements = std::collections::BTreeMap::new();
    let mut uploaded: std::collections::BTreeMap<(String, String), String> =
        std::collections::BTreeMap::new();
    let mut uploads = Vec::new();
    for file in files {
        use sha2::{Digest, Sha256};
        let bytes = crate::attachments::decode(&file.data)?;
        let digest = format!("{:x}", Sha256::digest(&bytes));
        let key = (file.name.clone(), digest);
        let file_id = if let Some(id) = uploaded.get(&key) {
            id.clone()
        } else {
            let upload = crate::attachments::prepare_upload(root, &file.name, &bytes, disk)?;
            let id = upload.id.clone();
            uploads.push(upload);
            uploaded.insert(key, id.clone());
            id
        };
        let suffix = file
            .destination
            .find(['#', '?'])
            .map(|i| &file.destination[i..])
            .unwrap_or("");
        replacements.insert(
            file.destination.clone(),
            format!("/attachments/{file_id}{suffix}"),
        );
    }
    Ok(Some(PreparedImport {
        uploads,
        replacements,
    }))
}

pub(super) fn execute_import(
    db: &Connection,
    p: &Project,
    op: &Operation,
    actor: Option<&crate::issues::Actor>,
    now: i64,
    prepared: Option<&PreparedImport>,
) -> Result<Value> {
    let Operation::Import { operation, .. } = op else {
        return execute(db, p, op, actor, now);
    };
    let prepared = prepared.expect("import files prepared before writer");
    crate::attachments::check_authority(db)?;
    // Document changes, attachment metadata and the request receipt still commit
    // together. Failed guards leave DiskChange to remove the staged files.
    let value = execute(db, p, operation, actor, now)?;
    let id = value["artifact"]["id"].as_str().unwrap();
    let target = crate::attachments::Target {
        kind: crate::attachments::Kind::Artifact,
        id: id.into(),
    };
    for upload in &prepared.uploads {
        crate::attachments::insert_upload(
            db,
            p,
            &target,
            upload,
            actor.map(|a| a.id.as_str()).unwrap_or(""),
            now,
        )?;
    }
    let body = crate::artifacts::import::rewrite(
        value["artifact"]["body"].as_str().unwrap(),
        &prepared.replacements,
    );
    db.execute(
        "UPDATE artifacts SET body=?3 WHERE project_id=?1 AND id=?2",
        params![p.id, id, body],
    )?;
    view(db, p, id)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn previews_skip_non_prose_and_preserve_inline_text() {
        assert_eq!(
            preview("# Only a title\n\n```rust\nlet x = 1;\n```", "Only a title"),
            ""
        );
        assert_eq!(
            preview(
                "<script>alert(1)</script>\n\n## Decisions\n\n- **Ship** &amp; learn\n- Keep `a<b` readable",
                "Plan"
            ),
            "Decisions Ship & learn Keep a<b readable"
        );
        assert_eq!(preview("  \n\t", "Empty"), "");
        assert_eq!(preview(&"界".repeat(400), "Unicode").chars().count(), 241);
    }
}
