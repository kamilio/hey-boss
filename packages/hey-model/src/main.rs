use anyhow::{Context, Result, ensure};
use axum::{
    Json, Router,
    extract::{DefaultBodyLimit, State},
    http::{HeaderMap, StatusCode},
    routing::{get, post},
};
use clap::{Parser, Subcommand};
use llama_cpp_2::{
    context::params::LlamaContextParams,
    llama_backend::LlamaBackend,
    llama_batch::LlamaBatch,
    model::{LlamaModel, params::LlamaModelParams},
};
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use std::{
    fs::{self, File},
    io::{Read, Write},
    path::PathBuf,
    sync::{Arc, Mutex},
};

const MODEL: &str = "Qwen3.5-0.8B-Q4_K_M";
const CONTEXT: usize = 2048;
const FILES: &[(&str, &str, &str)] = &[(
    "model.gguf",
    "https://huggingface.co/unsloth/Qwen3.5-0.8B-GGUF/resolve/6ab461498e2023f6e3c1baea90a8f0fe38ab64d0/Qwen3.5-0.8B-Q4_K_M.gguf",
    "bd258782e35f7f458f8aced1adc053e6e92e89bc735ba3be89d38a06121dc517",
)];

#[derive(Parser)]
struct Args {
    #[command(subcommand)]
    command: Command,
}
#[derive(Subcommand)]
enum Command {
    /// Download and verify the pinned open-weight model.
    Install,
    /// Serve a CPU-only local classification API.
    Serve {
        #[arg(long, default_value_t = 4819)]
        port: u16,
    },
}
fn directory() -> Result<PathBuf> {
    Ok(
        PathBuf::from(std::env::var_os("HOME").context("HOME is unset")?)
            .join(".hey-boss/models/qwen3.5-0.8b"),
    )
}
fn checksum(path: &std::path::Path) -> Result<String> {
    let mut file = File::open(path)?;
    let mut hash = Sha256::new();
    let mut buffer = [0u8; 65536];
    loop {
        let n = file.read(&mut buffer)?;
        if n == 0 {
            break;
        }
        hash.update(&buffer[..n]);
    }
    Ok(format!("{:x}", hash.finalize()))
}
fn install() -> Result<()> {
    let dir = directory()?;
    fs::create_dir_all(&dir)?;
    let client = reqwest::blocking::Client::builder()
        .timeout(std::time::Duration::from_secs(900))
        .build()?;
    for (name, url, sha) in FILES {
        let path = dir.join(name);
        if path.is_file() && checksum(&path)? == *sha {
            continue;
        }
        eprintln!("Downloading {name}");
        let partial = path.with_extension("download");
        let result = (|| -> Result<()> {
            let mut response = client.get(*url).send()?.error_for_status()?;
            let mut output = File::create(&partial)?;
            std::io::copy(&mut response, &mut output)?;
            output.flush()?;
            ensure!(checksum(&partial)? == *sha, "checksum mismatch for {name}");
            fs::rename(&partial, &path)?;
            Ok(())
        })();
        if result.is_err() {
            let _ = fs::remove_file(partial);
        }
        result?;
    }
    println!("{MODEL} installed at {}", dir.display());
    Ok(())
}

struct Model {
    weights: LlamaModel,
    backend: LlamaBackend,
}
impl Model {
    fn load() -> Result<Self> {
        let dir = directory()?;
        for (name, _, sha) in FILES {
            ensure!(
                checksum(&dir.join(name)).with_context(|| "run hey-model install first")? == *sha,
                "invalid model file; run hey-model install"
            );
        }
        let mut backend = LlamaBackend::init()?;
        backend.void_logs();
        let weights = LlamaModel::load_from_file(
            &backend,
            dir.join("model.gguf"),
            &LlamaModelParams::default()
                .with_n_gpu_layers(0)
                .with_use_mmap(false),
        )?;
        Ok(Self { weights, backend })
    }
    fn classify(&mut self, request: &Classify) -> Result<Prediction> {
        ensure!((2..=8).contains(&request.labels.len()), "supply 2–8 labels");
        let vocab = self.weights.vocab();
        let mut ids = Vec::new();
        for label in &request.labels {
            let tokens = vocab.tokenize(label.as_bytes(), false, false);
            ensure!(
                tokens.len() == 1 && !ids.contains(&(tokens[0].0 as usize)),
                "labels must be distinct single tokens"
            );
            ids.push(tokens[0].0 as usize);
        }
        let clean = |s: &str| s.replace("<|", "< | ");
        let prompt = format!(
            "<|im_start|>system\n{}<|im_end|>\n<|im_start|>user\n{}<|im_end|>\n<|im_start|>assistant\n<think>\n",
            clean(&request.prompt),
            clean(&request.input)
        );
        let tokens = vocab.tokenize(prompt.as_bytes(), false, true);
        ensure!(
            tokens.len() <= CONTEXT - 512,
            "input exceeds {} tokens",
            CONTEXT - 512
        );
        let start = std::time::Instant::now();
        let params = LlamaContextParams::default()
            .with_n_ctx(std::num::NonZeroU32::new(CONTEXT as u32))
            .with_n_batch(CONTEXT as u32)
            .with_n_ubatch(128)
            .with_n_threads(4)
            .with_n_threads_batch(4);
        let mut context = self.weights.new_context(&self.backend, params)?;
        let mut batch = LlamaBatch::new(tokens.len(), 1);
        batch.add_sequence(&tokens, 0, false)?;
        context.decode(&mut batch)?;
        let mut finished_thinking = false;
        let mut next_position = tokens.len();
        for position in tokens.len()..tokens.len() + 256 {
            let logits = context.get_logits();
            let id = logits
                .iter()
                .enumerate()
                .max_by(|a, b| a.1.total_cmp(b.1))
                .context("missing logits")?
                .0;
            let token = llama_cpp_2::token::LlamaToken::new(id as i32);
            let piece = vocab.token_to_piece(token, true, None);
            if finished_thinking && !piece.iter().all(u8::is_ascii_whitespace) {
                break;
            }
            if piece == b"</think>" {
                finished_thinking = true;
            }
            batch.clear();
            batch.add(token, position as i32, &[0], true)?;
            context.decode(&mut batch)?;
            next_position = position + 1;
        }
        if !finished_thinking {
            for token in vocab.tokenize(b"\n</think>\n\n", false, true) {
                batch.clear();
                batch.add(token, next_position as i32, &[0], true)?;
                context.decode(&mut batch)?;
                next_position += 1;
            }
        }
        let logits = context.get_logits();
        let best = ids
            .iter()
            .enumerate()
            .max_by(|a, b| logits[*a.1].total_cmp(&logits[*b.1]))
            .context("missing labels")?
            .0;
        Ok(Prediction {
            model: MODEL.into(),
            label: request.labels[best].clone(),
            tokens: tokens.len(),
            elapsed_ms: start.elapsed().as_millis() as u64,
        })
    }
}
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Classify {
    prompt: String,
    input: String,
    labels: Vec<String>,
}
#[derive(Debug, Serialize)]
struct Prediction {
    model: String,
    label: String,
    tokens: usize,
    elapsed_ms: u64,
}
#[derive(Clone)]
struct App {
    model: Arc<Mutex<Model>>,
    port: u16,
}
async fn classify(
    State(app): State<App>,
    headers: HeaderMap,
    Json(request): Json<Classify>,
) -> Result<Json<Prediction>, (StatusCode, String)> {
    let allowed = [
        format!("127.0.0.1:{}", app.port),
        format!("localhost:{}", app.port),
    ];
    let host = headers
        .get("host")
        .and_then(|h| h.to_str().ok())
        .unwrap_or("");
    if !allowed.iter().any(|v| v == host) || headers.contains_key("origin") {
        return Err((StatusCode::FORBIDDEN, "Use the local API directly.".into()));
    }
    let result = tokio::task::spawn_blocking(move || {
        let mut model = app
            .model
            .try_lock()
            .map_err(|_| anyhow::anyhow!("model is busy"))?;
        model.classify(&request)
    })
    .await
    .map_err(|_| {
        (
            StatusCode::INTERNAL_SERVER_ERROR,
            "model worker failed".into(),
        )
    })?;
    result.map(Json).map_err(|e| {
        (
            if e.to_string() == "model is busy" {
                StatusCode::TOO_MANY_REQUESTS
            } else {
                StatusCode::BAD_REQUEST
            },
            e.to_string(),
        )
    })
}
#[tokio::main]
async fn main() -> Result<()> {
    match Args::parse().command {
        Command::Install => tokio::task::spawn_blocking(install).await??,
        Command::Serve { port } => {
            let model = tokio::task::spawn_blocking(Model::load).await??;
            let app = App {
                model: Arc::new(Mutex::new(model)),
                port,
            };
            let router=Router::new().route("/health",get(||async{Json(serde_json::json!({"model":MODEL,"context_tokens":CONTEXT,"device":"cpu"}))})).route("/v1/classify",post(classify)).layer(DefaultBodyLimit::max(65536)).with_state(app);
            let listener =
                tokio::net::TcpListener::bind((std::net::Ipv4Addr::LOCALHOST, port)).await?;
            println!("{MODEL}: http://127.0.0.1:{port}");
            axum::serve(listener, router)
                .with_graceful_shutdown(async {
                    let _ = tokio::signal::ctrl_c().await;
                })
                .await?;
        }
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[tokio::test]
    #[ignore = "requires hey-model install"]
    async fn installed_model_and_api_guards() {
        let mut model = Model::load().unwrap();
        for (input, expected) in [
            ("I love this, it is wonderful.", "A"),
            ("This is terrible and disappointing.", "B"),
        ] {
            let result = model
                .classify(&Classify {
                    prompt: include_str!("../tests/sentiment.md").into(),
                    input: input.into(),
                    labels: vec!["A".into(), "B".into()],
                })
                .unwrap();
            assert_eq!(result.label, expected);
        }
        let request = || Classify {
            prompt: include_str!("../tests/sentiment.md").into(),
            input: "Wonderful".into(),
            labels: vec!["A".into(), "A".into()],
        };
        assert!(
            model
                .classify(&request())
                .unwrap_err()
                .to_string()
                .contains("distinct")
        );
        let mut long = request();
        long.labels[1] = "B".into();
        long.input = "word ".repeat(CONTEXT * 2);
        assert!(
            model
                .classify(&long)
                .unwrap_err()
                .to_string()
                .contains("exceeds")
        );
        let app = App {
            model: Arc::new(Mutex::new(model)),
            port: 4819,
        };
        for (host, origin) in [
            ("evil.example", None),
            ("127.0.0.1:4819", Some("http://evil.example")),
        ] {
            let mut headers = HeaderMap::new();
            headers.insert("host", host.parse().unwrap());
            if let Some(origin) = origin {
                headers.insert("origin", origin.parse().unwrap());
            }
            assert_eq!(
                classify(State(app.clone()), headers, Json(request()))
                    .await
                    .unwrap_err()
                    .0,
                StatusCode::FORBIDDEN
            );
        }
    }
}
