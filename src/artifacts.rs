//! Persistent project Markdown documents, independent of their referring resources.
use crate::issues::{BODY_LIMIT, Error, Result, identifier};
use serde::{Deserialize, Serialize};
pub mod import;

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(tag = "command", rename_all = "snake_case", deny_unknown_fields)]
pub enum Operation {
    Import {
        operation: Box<Operation>,
        files: Vec<import::File>,
    },
    Providers,
    Share {
        id: String,
        provider: String,
        link: Option<String>,
        auto_sync: Option<bool>,
        audience: Option<String>,
    },
    Sync {
        id: String,
    },
    Preview {
        body: String,
    },
    List {
        query: Option<String>,
        #[serde(default)]
        archived: bool,
        #[serde(default)]
        offset: usize,
    },
    View {
        id: String,
    },
    Create {
        title: String,
        #[serde(skip_serializing_if = "Option::is_none")]
        icon: Option<String>,
        body: String,
        issue: Option<i64>,
    },
    Edit {
        id: String,
        title: Option<String>,
        #[serde(skip_serializing_if = "Option::is_none")]
        icon: Option<String>,
        body: Option<String>,
        if_version: i64,
    },
    Archive {
        id: String,
        archived: bool,
        if_version: i64,
    },
    Delete {
        id: String,
        if_version: i64,
    },
    Comment {
        id: String,
        body: String,
        #[serde(default, skip_serializing_if = "std::ops::Not::not")]
        allow_long_comment: bool,
        quote: Option<String>,
        prefix: Option<String>,
        suffix: Option<String>,
        parent: Option<i64>,
    },
    Resolve {
        id: String,
        comment_id: i64,
        resolved: bool,
    },
    Link {
        id: String,
        issue: Option<i64>,
    },
    Unlink {
        id: String,
        issue: Option<i64>,
    },
    Links {
        issue: Option<i64>,
    },
}
impl Operation {
    pub fn writes(&self) -> bool {
        !matches!(
            self,
            Self::Providers
                | Self::Preview { .. }
                | Self::List { .. }
                | Self::View { .. }
                | Self::Links { .. }
        )
    }
    pub fn validate(&self) -> Result<()> {
        let text = |s: &str| {
            if s.len() > BODY_LIMIT {
                Err(Error::invalid("Markdown must be at most 1 MiB"))
            } else {
                Ok(())
            }
        };
        match self {
            Self::Import { operation, files } => {
                if !matches!(
                    operation.as_ref(),
                    Self::Create { .. } | Self::Edit { body: Some(_), .. }
                ) {
                    return Err(Error::invalid(
                        "Import requires an artifact create or body edit",
                    ));
                }
                operation.validate()?;
                let body = match operation.as_ref() {
                    Self::Create { body, .. } => body,
                    Self::Edit {
                        body: Some(body), ..
                    } => body,
                    _ => unreachable!(),
                };
                let destinations = import::destinations(body);
                let mut seen = std::collections::BTreeSet::new();
                let mut total = 0;
                if files.len() > 1000 {
                    return Err(Error::invalid("Too many Markdown attachments"));
                }
                for file in files {
                    crate::attachments::validate_name(&file.name)?;
                    if !seen.insert(&file.destination)
                        || !destinations
                            .iter()
                            .any(|(_, dest)| dest == &file.destination)
                    {
                        return Err(Error::invalid(
                            "Import attachment must match a unique Markdown destination",
                        ));
                    }
                    if file.data.len() > crate::attachments::FILE_LIMIT.div_ceil(3) * 4 {
                        return Err(Error::invalid(
                            "Markdown attachments must total at most 10 MiB per import",
                        ));
                    }
                    total += crate::attachments::decode(&file.data)?.len();
                    if total > crate::attachments::FILE_LIMIT {
                        return Err(Error::invalid(
                            "Markdown attachments must total at most 10 MiB per import",
                        ));
                    }
                }
            }
            Self::Providers => {}
            Self::Share {
                id,
                provider,
                link,
                audience,
                ..
            } => {
                identifier(id, "artifact ID", 128)?;
                crate::pages::valid_name(provider)?;
                if audience
                    .as_deref()
                    .is_some_and(|a| !matches!(a, "private" | "organization"))
                {
                    return Err(Error::invalid("Audience must be private or organization"));
                }
                if let Some(link) = link {
                    identifier(link, "publication link", 4096)?;
                }
            }
            Self::Sync { id } => identifier(id, "artifact ID", 128)?,
            Self::Preview { body } => text(body)?,
            Self::List { query, offset, .. } => {
                if let Some(q) = query {
                    text(q)?;
                }
                if *offset > 1_000_000 {
                    return Err(Error::invalid("Invalid offset"));
                }
            }
            Self::Create {
                title,
                icon,
                body,
                issue,
            } => {
                identifier(title, "title", 512)?;
                validate_icon(icon.as_deref())?;
                text(body)?;
                target(*issue, false)?;
            }
            Self::Edit {
                id,
                title,
                icon,
                body,
                if_version,
            } => {
                identifier(id, "artifact ID", 128)?;
                if let Some(t) = title {
                    identifier(t, "title", 512)?;
                }
                if let Some(b) = body {
                    text(b)?;
                }
                validate_icon(icon.as_deref())?;
                revision(*if_version)?;
            }
            Self::Archive { id, if_version, .. } | Self::Delete { id, if_version } => {
                identifier(id, "artifact ID", 128)?;
                revision(*if_version)?;
            }
            Self::Comment {
                id,
                body,
                quote,
                prefix,
                suffix,
                parent,
                ..
            } => {
                identifier(id, "artifact ID", 128)?;
                text(body)?;
                if body.trim().is_empty() {
                    return Err(Error::invalid("Comment must not be blank"));
                }
                for value in [quote, prefix, suffix].into_iter().flatten() {
                    if value.len() > 8192 {
                        return Err(Error::invalid("Comment anchor must be at most 8 KiB"));
                    }
                }
                if quote.as_ref().is_some_and(|q| q.is_empty()) || parent.is_some_and(|p| p <= 0) {
                    return Err(Error::invalid("Invalid comment anchor or parent"));
                }
            }
            Self::Resolve { id, comment_id, .. } => {
                identifier(id, "artifact ID", 128)?;
                if *comment_id <= 0 {
                    return Err(Error::invalid("Invalid comment ID"));
                }
            }
            Self::Link { id, issue } | Self::Unlink { id, issue } => {
                identifier(id, "artifact ID", 128)?;
                target(*issue, true)?;
            }
            Self::Links { issue } => target(*issue, true)?,
            Self::View { id } => identifier(id, "artifact ID", 128)?,
        }
        Ok(())
    }
}
fn validate_icon(icon: Option<&str>) -> Result<()> {
    if let Some(icon) = icon {
        if icon.len() > 4096 || icon.chars().any(char::is_control) {
            return Err(Error::invalid(
                "Icon must be at most 4096 bytes without control characters",
            ));
        }
        if icon.contains(':') {
            let url = reqwest::Url::parse(icon).map_err(|_| Error::invalid("Invalid icon URL"))?;
            if !matches!(url.scheme(), "http" | "https" | "notion")
                || url.host_str().is_none()
                || !url.username().is_empty()
                || url.password().is_some()
            {
                return Err(Error::invalid(
                    "Icon must be an emoji, image URL, or Notion custom emoji URI",
                ));
            }
        }
    }
    Ok(())
}
fn revision(v: i64) -> Result<()> {
    if v < 1 {
        Err(Error::invalid("A current artifact revision is required"))
    } else {
        Ok(())
    }
}
fn target(issue: Option<i64>, required: bool) -> Result<()> {
    if required && issue.is_none() || issue.is_some_and(|n| n <= 0) {
        return Err(Error::invalid("Specify a positive issue number"));
    }
    Ok(())
}
