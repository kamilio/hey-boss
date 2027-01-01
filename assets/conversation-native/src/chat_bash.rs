use crate::{emit, field, media, plugins::Plugins};
use anyhow::{Context, Result, bail, ensure};
use base64::{Engine, engine::general_purpose::STANDARD};
use pulldown_cmark::{CodeBlockKind, Event, Parser, Tag, TagEnd};
use safe_bash_rust::vfs::{
    dirname_posix_path,
    fuse_runtime::{
        FuseMkdirPathOptions, FuseRemovePathOptions, mkdir_fuse_path, read_fuse_file,
        remove_fuse_path, run_fuse_future, write_fuse_file,
    },
    resolve_posix_path,
};
use safe_bash_rust::{
    CancellationToken, CommandContext, CommandResult, ExecOptions, MemoryVfs, Shell, ShellOptions,
    VfsEntryKind, VfsFileEntry,
};
use serde_json::{Map, Value, json};
use std::{
    collections::BTreeMap,
    fs::{self, File, OpenOptions},
    io::Write,
    path::{Path, PathBuf},
    sync::{Arc, mpsc},
    time::Duration,
};
use tokio::sync::mpsc as channel;

const LIMIT: usize = 12 * 1024 * 1024;

pub struct ChatBash {
    shell: Shell,
    fs: MemoryVfs,
    path: PathBuf,
    // The worker retains this lock until cancellation and persistence finish.
    lock: Arc<File>,
}

struct Cancel(CancellationToken);
impl Drop for Cancel {
    fn drop(&mut self) {
        self.0.cancel();
    }
}

impl ChatBash {
    pub fn open(state: &Path) -> Result<Self> {
        let path = state.with_extension("files.json");
        fs::create_dir_all(path.parent().context("Missing chat directory")?)?;
        let lock = OpenOptions::new()
            .create(true)
            .truncate(false)
            .read(true)
            .write(true)
            .open(state.with_extension("files.lock"))?;
        lock.lock()?;
        let fs = MemoryVfs::new();
        if let Some(raw) = crate::context::optional(&path)? {
            let value: Value = serde_json::from_str(&raw)?;
            let entries = value["entries"]
                .as_array()
                .context("Invalid chat filesystem")?
                .iter()
                .map(|e| {
                    Ok(VfsFileEntry {
                        path: field(e, "path")?.into(),
                        kind: match field(e, "kind")? {
                            "file" => VfsEntryKind::File,
                            "directory" => VfsEntryKind::Directory,
                            "symlink" => VfsEntryKind::Symlink,
                            kind => bail!("Invalid filesystem entry: {kind}"),
                        },
                        data: STANDARD
                            .decode(e["data"].as_str().context("Missing file data")?)?
                            .into(),
                        mode: e["mode"]
                            .as_u64()
                            .context("Missing file mode")?
                            .try_into()?,
                        link_group: e["link_group"].as_u64(),
                        symlink_target: e["symlink_target"].as_str().map(str::to_owned),
                    })
                })
                .collect::<Result<Vec<_>>>()?;
            fs.replace_entries(&entries).map_err(anyhow::Error::msg)?;
        }
        let shell = Shell::new(
            Arc::new(fs.fuse()),
            ShellOptions {
                cwd: Some("/workspace".into()),
                ..Default::default()
            },
        );
        Ok(Self {
            shell,
            fs,
            path,
            lock: Arc::new(lock),
        })
    }

    pub fn import(&self, files: &Value) -> Result<Vec<String>> {
        let files = files.as_array().map(Vec::as_slice).unwrap_or_default();
        ensure!(files.len() <= 5, "Too many attachments");
        let mut paths = Vec::new();
        for file in files {
            let source = Path::new(field(file, "path")?);
            ensure!(
                source.metadata()?.len() <= 5 * 1024 * 1024,
                "Attachment exceeds 5 MB"
            );
            let name = Path::new(field(file, "name")?)
                .file_name()
                .and_then(|s| s.to_str())
                .context("Invalid attachment name")?;
            ensure!(!matches!(name, "." | ".."), "Invalid attachment name");
            let id = file["id"]
                .as_str()
                .filter(|id| {
                    !id.is_empty()
                        && id
                            .bytes()
                            .all(|c| c.is_ascii_alphanumeric() || c == b'-' || c == b'_')
                })
                .map(str::to_owned)
                .unwrap_or_else(|| uuid::Uuid::new_v4().to_string());
            let dir = format!("/workspace/attachments/{id}");
            let path = format!("{dir}/{name}");
            run_fuse_future(mkdir_fuse_path(
                self.shell.fs().as_ref(),
                dir.as_bytes(),
                &FuseMkdirPathOptions {
                    recursive: true,
                    ..Default::default()
                },
            ))
            .map_err(anyhow::Error::msg)?;
            let data = fs::read(source)?;
            ensure!(data.len() <= 5 * 1024 * 1024, "Attachment exceeds 5 MB");
            run_fuse_future(write_fuse_file(
                self.shell.fs().as_ref(),
                path.as_bytes(),
                &data,
                &Default::default(),
            ))
            .map_err(anyhow::Error::msg)?;
            paths.push(path);
        }
        if !paths.is_empty() {
            save(&self.fs, &self.path)?;
        }
        Ok(paths)
    }

    pub async fn call(&mut self, args: &Value, tools: &mut Plugins<'_>) -> Result<Value> {
        let command = field(args, "command")?.to_owned();
        field(args, "description")?;
        let id = uuid::Uuid::new_v4().to_string();
        emit(json!({"ToolStarted":{"id":id,"input":args}}))?;
        let result = self.execute(command, tools).await;
        let mut output = args.clone();
        output["aggregatedOutput"] = json!(match &result {
            Ok((v, _)) => v[0]["text"].as_str().unwrap_or("").to_owned(),
            Err(e) => e.to_string(),
        });
        let failed = result.as_ref().map_or(true, |(_, failed)| *failed);
        emit(json!({"ToolCompleted":{"id":id,"output":output,"failed":failed}}))?;
        result.map(|(value, _)| value)
    }

    async fn execute(&mut self, command: String, tools: &mut Plugins<'_>) -> Result<(Value, bool)> {
        let ack = tools.present(json!({"action":"inspect"})).await?;
        refresh_state(self.shell.fs().as_ref(), &ack)?;
        let (requests, mut incoming) =
            channel::unbounded_channel::<(Value, mpsc::SyncSender<Result<Value, String>>)>();
        let cancel = Cancel(CancellationToken::new());
        let mut shell = self.shell.clone();
        for name in ["show", "hide", "render"] {
            let requests = requests.clone();
            let token = cancel.0.clone();
            shell.register_command(
                name,
                Arc::new(move |ctx| {
                    let request = display_request(ctx).map_err(|e| e.to_string())?;
                    let (reply, response) = mpsc::sync_channel(1);
                    requests.send((request, reply)).map_err(|_| {
                        token.cancel();
                        "Conversation closed".to_owned()
                    })?;
                    let ack = response.recv().map_err(|e| {
                        // Stop the script before a dropped call can run its next command.
                        token.cancel();
                        e.to_string()
                    })??;
                    refresh_state(ctx.fs, &ack).map_err(|e| e.to_string())?;
                    Ok(CommandResult {
                        stdout: format!("{}\n", ack["output"].as_str().unwrap_or("OK")),
                        stderr: String::new(),
                        exit_code: 0,
                        cwd: ctx.cwd.clone(),
                        env: ctx.env.clone(),
                    })
                }),
            );
        }
        drop(requests);
        let fs = self.fs.clone();
        let path = self.path.clone();
        let lock = self.lock.clone();
        let token = cancel.0.clone();
        let before: BTreeMap<_, _> = fs
            .export_entries()
            .map_err(anyhow::Error::msg)?
            .into_iter()
            .map(|entry| (entry.path, (entry.kind, entry.data)))
            .collect();
        let mut worker = tokio::task::spawn_blocking(move || {
            let _lock = lock;
            let result = shell.exec_cancellable(
                &command,
                ExecOptions {
                    timeout_ms: Some(120_000),
                    ..Default::default()
                },
                token,
            );
            save(&fs, &path)?;
            Ok::<_, anyhow::Error>((
                shell,
                result,
                fs.export_entries().map_err(anyhow::Error::msg)?,
            ))
        });
        let mut images = Vec::new();
        let (shell, result, after) = loop {
            tokio::select! {
                result = &mut worker => break result??,
                Some((request, reply)) = incoming.recv() => {
                    let result = tokio::time::timeout(Duration::from_secs(60), async {
                        let data = prepare_display(request, tools).await?;
                        tools.present(data).await
                    }).await.unwrap_or_else(|_| Err(anyhow::anyhow!("Media rendering timed out after 60 seconds")));
                    if let Ok(ack) = &result {
                        for data in ack["images"].as_array().into_iter().flatten() {
                            if let Some(data) = data.as_str() {
                                images.push(json!({"type":"image","mimeType":"image/png","data":data}));
                            }
                        }
                    }
                    let _ = reply.send(result.map_err(|e| e.to_string()));
                }
            }
        };
        self.shell = shell;
        let changed: Vec<_> = after.iter().filter(|entry| {
            entry.kind == VfsEntryKind::File && entry.path.strip_prefix("/workspace/").is_some_and(|p| !p.starts_with("attachments/") && !p.split('/').any(|s| s.starts_with('.'))) && !before.get(&entry.path).is_some_and(|(kind, data)| *kind == entry.kind && *data == entry.data)
        }).map(|entry| json!({"path":entry.path.strip_prefix("/workspace/").unwrap(),"data":STANDARD.encode(&entry.data)})).collect();
        if !changed.is_empty() {
            emit(json!({"ChatFiles":{"files":changed}}))?;
        }
        let failed = result.as_ref().map_or(true, |out| out.exit_code != 0);
        let text = match result {
            Ok(out) => format!(
                "{}{}{}",
                out.stdout,
                out.stderr,
                if out.exit_code == 0 {
                    String::new()
                } else {
                    format!("\nExit code: {}", out.exit_code)
                }
            ),
            Err(error) => error,
        };
        let mut retained = poe_agent_rust::shell_tools::RetainedOutput::default();
        retained.append(&text.encode_utf16().collect::<Vec<_>>());
        let mut parts =
            vec![json!({"type":"text","text":String::from_utf16_lossy(&retained.format())})];
        parts.extend(images);
        Ok((json!(parts), failed))
    }
}

fn save(fs: &MemoryVfs, path: &Path) -> Result<()> {
    let entries = fs.export_entries().map_err(anyhow::Error::msg)?.into_iter().map(|entry| {
        Ok(json!({"path":entry.path,"kind":match entry.kind { VfsEntryKind::File => "file", VfsEntryKind::Directory => "directory", VfsEntryKind::Symlink => "symlink", _ => bail!("Unsupported filesystem entry") },"data":STANDARD.encode(entry.data),"mode":entry.mode,"link_group":entry.link_group,"symlink_target":entry.symlink_target}))
    }).collect::<Result<Vec<_>>>()?;
    let dir = path.parent().context("Missing chat directory")?;
    let mut file = tempfile::NamedTempFile::new_in(dir)?;
    serde_json::to_writer(file.as_file_mut(), &json!({"entries":entries}))?;
    file.flush()?;
    file.as_file().sync_all()?;
    file.persist(path)?;
    File::open(dir)?.sync_all()?;
    Ok(())
}

fn refresh_state(fs: &dyn safe_bash_rust::vfs::fuse::FuseFileSystem, ack: &Value) -> Result<()> {
    let state = ack
        .get("state")
        .filter(|v| v.is_object())
        .cloned()
        .unwrap_or_else(|| json!({}));
    // Unlink first: a model-created symlink or hard link must not overwrite a source file.
    run_fuse_future(remove_fuse_path(
        fs,
        b"/workspace/.presentation.json",
        &FuseRemovePathOptions {
            force: true,
            recursive: true,
            ..Default::default()
        },
    ))
    .map_err(anyhow::Error::msg)?;
    run_fuse_future(write_fuse_file(
        fs,
        b"/workspace/.presentation.json",
        &serde_json::to_vec(&state)?,
        &Default::default(),
    ))
    .map_err(anyhow::Error::msg)
}

fn read(ctx: &CommandContext<'_>, path: &str) -> Result<Vec<u8>> {
    let data = run_fuse_future(read_fuse_file(ctx.fs, path.as_bytes(), &Default::default()))
        .map_err(anyhow::Error::msg)?;
    ensure!(data.len() <= LIMIT, "Media exceeds 12 MB");
    Ok(data)
}

fn source(extension: &str, bytes: &[u8]) -> Result<Value> {
    let kind = match extension {
        "mmd" | "mermaid" => "mermaid",
        "dot" | "gv" | "graphviz" => "graphviz",
        "svg" => "svg",
        "falstad" | "circuit" => "falstad",
        "png" => "image/png",
        "jpg" | "jpeg" => "image/jpeg",
        "gif" => "image/gif",
        "webp" => "image/webp",
        _ => bail!("Unsupported visual file: {extension}"),
    };
    Ok(if kind.starts_with("image/") {
        json!({"image":{"type":"image","mimeType":kind,"data":STANDARD.encode(bytes)}})
    } else {
        json!({kind:std::str::from_utf8(bytes)?})
    })
}

fn extension(path: &str) -> String {
    Path::new(path)
        .extension()
        .and_then(|s| s.to_str())
        .unwrap_or("")
        .to_ascii_lowercase()
}

fn display_request(ctx: &CommandContext<'_>) -> Result<Value> {
    let mut file = None;
    let mut slide = None;
    let mut style = None;
    let mut args = ctx.args.iter();
    while let Some(arg) = args.next() {
        if arg == "--style" {
            ensure!(style.is_none(), "Duplicate --style");
            let value = args.next().context("Missing drawing style")?;
            style = Some(match value.as_str() {
                "classic" | "sketch" => json!(value),
                _ => serde_json::from_str(value)
                    .context("Expected classic, sketch or a drawing style object")?,
            });
        } else if arg == "--slide" {
            ensure!(slide.is_none(), "Duplicate --slide");
            let number: u64 = args.next().context("Missing slide number")?.parse()?;
            ensure!(number > 0, "Slides are numbered from 1");
            slide = Some(number);
        } else {
            ensure!(
                !arg.starts_with('-') && file.is_none(),
                "Use {} FILE [--slide N] [--style STYLE]",
                ctx.command
            );
            file = Some(arg);
        }
    }
    if ctx.command == "hide" {
        ensure!(
            file.is_none() && slide.is_none() && style.is_none(),
            "Use hide without arguments"
        );
        return Ok(json!({"action":"hide"}));
    }
    let Some(file) = file else {
        ensure!(
            ctx.command == "show" && slide.is_none() && style.is_none(),
            "Use show, show FILE [--slide N] [--style STYLE], or render FILE [--slide N] [--style STYLE]"
        );
        return Ok(json!({"action":"inspect"}));
    };
    let path = resolve_posix_path(ctx.cwd, file);
    let bytes = read(ctx, &path)?;
    let mut data = json!({"action":ctx.command,"title":file});
    if let Some(style) = style {
        let resolved = conversation_diagrams::resolve_style(&style).map_err(anyhow::Error::msg)?;
        if !resolved.is_null() {
            data["drawingStyle"] = resolved;
        }
    }
    if let Some(slide) = slide {
        data["slide"] = json!(slide);
    }
    if matches!(extension(file).as_str(), "md" | "markdown") {
        let markdown = std::str::from_utf8(&bytes)?;
        let mut assets = Map::new();
        for event in Parser::new(markdown) {
            if let Event::Start(Tag::Image { dest_url, .. }) = event {
                let dest = dest_url.as_ref();
                if dest.starts_with("data:")
                    || dest.starts_with("http:")
                    || dest.starts_with("https:")
                    || dest.starts_with("//")
                {
                    continue;
                }
                let asset = resolve_posix_path(&dirname_posix_path(&path), dest);
                assets.insert(dest.into(), source(&extension(dest), &read(ctx, &asset)?)?);
            }
        }
        data["bundle"] = json!({"markdown":markdown,"assets":assets});
    } else {
        data["source"] = source(&extension(file), &bytes)?;
    }
    Ok(data)
}

async fn prepare_display(mut request: Value, tools: &Plugins<'_>) -> Result<Value> {
    if let Some(mut bundle) = request.as_object_mut().unwrap().remove("bundle") {
        if let Some(style) = request.get("drawingStyle") {
            bundle["drawingStyle"] = style.clone();
        }
        let mut markdown = field(&bundle, "markdown")?.to_owned();
        let assets = bundle["assets"].as_object_mut().context("Missing assets")?;
        let mut replacements = Vec::new();
        let mut fence = None;
        for (event, range) in Parser::new(&markdown).into_offset_iter() {
            match event {
                Event::Start(Tag::CodeBlock(CodeBlockKind::Fenced(lang)))
                    if matches!(
                        lang.as_ref(),
                        "mermaid" | "graphviz" | "dot" | "svg" | "falstad" | "circuit"
                    ) =>
                {
                    fence = Some((lang.into_string(), range, String::new()))
                }
                Event::Text(text) if fence.is_some() => fence.as_mut().unwrap().2.push_str(&text),
                Event::End(TagEnd::CodeBlock) => {
                    if let Some((lang, range, text)) = fence.take() {
                        let key = format!(".inline-{}.{}", uuid::Uuid::new_v4(), lang);
                        assets.insert(key.clone(), source(&lang, text.as_bytes())?);
                        replacements.push((range, format!("\n\n![{lang}]({key})\n\n")));
                    }
                }
                _ => (),
            }
        }
        for (range, replacement) in replacements.into_iter().rev() {
            markdown.replace_range(range, &replacement);
        }
        let mut previous_image = false;
        markdown = markdown.lines().fold(String::new(), |mut output, line| {
            let trimmed = line.trim();
            let image =
                trimmed.starts_with("![") && (trimmed.ends_with(')') || trimmed.ends_with(']'));
            if image && previous_image {
                output.push('\n');
            }
            output.push_str(line);
            output.push('\n');
            previous_image = image;
            output
        });
        let mut size = markdown.len();
        for asset in assets.values_mut() {
            if let Some(style) = request.get("drawingStyle") {
                asset["drawingStyle"] = style.clone();
            }
            let mime = asset["image"]["mimeType"]
                .as_str()
                .unwrap_or("image/svg+xml")
                .to_owned();
            let media =
                media::prepare(asset, tools.cwd, tools.home, tools.resources, tools.http).await?;
            let mime = if media["kind"] == "Falstad" {
                "application/x-falstad"
            } else {
                &mime
            };
            let data = format!("data:{mime};base64,{}", field(&media, "data")?);
            size += data.len();
            ensure!(size <= LIMIT * 4 / 3, "Slide assets exceed 12 MB");
            *asset = json!(data);
        }
        bundle["markdown"] = json!(markdown);
        request["kind"] = json!("Slides");
        request["data"] = json!(STANDARD.encode(serde_json::to_vec(&bundle)?));
    } else if let Some(mut source) = request.as_object_mut().unwrap().remove("source") {
        if let Some(style) = request.get("drawingStyle") {
            source["drawingStyle"] = style.clone();
        }
        let media =
            media::prepare(&source, tools.cwd, tools.home, tools.resources, tools.http).await?;
        request["kind"] = media["kind"].clone();
        request["data"] = media["data"].clone();
    }
    Ok(request)
}
