use axum::{
    body::Bytes,
    extract::{DefaultBodyLimit, State},
    http::{HeaderMap, StatusCode},
    response::IntoResponse,
    routing::{get, post},
    Json, Router,
};
use base64::{engine::general_purpose::STANDARD, Engine};
use serde::Deserialize;
use std::{
    path::{Path, PathBuf},
    sync::Arc,
    time::Duration,
};
use tokio::{process::Command, sync::Semaphore};

struct Service {
    token: String,
    gpu: Semaphore,
}
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Request {
    tail: String,
    head: String,
}
type Failure = (StatusCode, &'static str);
struct Job(PathBuf);
impl Drop for Job {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.0);
    }
}

fn authorized(headers: &HeaderMap, token: &str) -> bool {
    let Some(value) = headers.get("authorization").and_then(|v| v.to_str().ok()) else {
        return false;
    };
    let expected = format!("Bearer {token}");
    value.len() == expected.len()
        && value
            .bytes()
            .zip(expected.bytes())
            .fold(0u8, |acc, (a, b)| acc | (a ^ b))
            == 0
}
async fn command(command: &mut Command) -> Result<(), Failure> {
    let status = command.kill_on_drop(true).status().await.map_err(|_| {
        (
            StatusCode::INTERNAL_SERVER_ERROR,
            "Could not start processing",
        )
    })?;
    if !status.success() {
        return Err((
            StatusCode::UNPROCESSABLE_ENTITY,
            "Could not generate a bridge for this take",
        ));
    }
    Ok(())
}
async fn normalize(input: &Path, output: &Path) -> Result<(), Failure> {
    command(Command::new("ffmpeg").args(["-hide_banner", "-loglevel", "error", "-nostdin", "-i"]).arg(input)
        .args(["-an", "-vf", "fps=30,scale=1280:720:force_original_aspect_ratio=decrease,pad=1280:720:(ow-iw)/2:(oh-ih)/2", "-frames:v", "17", "-c:v", "libx264", "-crf", "16", "-pix_fmt", "yuv420p"]).arg(output)).await
}
async fn generate(job: &Path) -> Result<Vec<u8>, Failure> {
    normalize(&job.join("tail.mov"), &job.join("tail.mp4")).await?;
    normalize(&job.join("head.mov"), &job.join("head.mp4")).await?;
    let prompt = std::fs::read_to_string("/service/prompt.md").map_err(|_| {
        (
            StatusCode::INTERNAL_SERVER_ERROR,
            "Missing generation prompt",
        )
    })?;
    command(
        Command::new("python")
            .current_dir("/opt/ltx")
            .arg("inference.py")
            .args([
                "--pipeline_config",
                "configs/ltxv-13b-0.9.8-distilled.yaml",
                "--prompt",
            ])
            .arg(prompt.trim())
            .args(["--conditioning_media_paths"])
            .arg(job.join("tail.mp4"))
            .arg(job.join("head.mp4"))
            .args([
                "--conditioning_start_frames",
                "0",
                "40",
                "--conditioning_strengths",
                "1",
                "1",
                "--height",
                "720",
                "--width",
                "1280",
                "--num_frames",
                "57",
                "--frame_rate",
                "30",
                "--seed",
                "42",
                "--output_path",
            ])
            .arg(job.join("output")),
    )
    .await?;
    let generated = std::fs::read_dir(job.join("output"))
        .map_err(|_| (StatusCode::INTERNAL_SERVER_ERROR, "Missing generated video"))?
        .filter_map(Result::ok)
        .map(|e| e.path())
        .find(|p| {
            p.extension().is_some_and(|e| e == "mp4")
                && p.file_name()
                    .is_some_and(|n| n.to_string_lossy().starts_with("video_output"))
        })
        .ok_or((StatusCode::INTERNAL_SERVER_ERROR, "Missing generated video"))?;
    let bridge = job.join("bridge.mov");
    command(
        Command::new("ffmpeg")
            .args(["-hide_banner", "-loglevel", "error", "-nostdin", "-i"])
            .arg(generated)
            .args([
                "-an",
                "-vf",
                "trim=start_frame=17:end_frame=40,setpts=PTS-STARTPTS",
                "-c:v",
                "libx264",
                "-crf",
                "16",
                "-pix_fmt",
                "yuv420p",
                "-movflags",
                "+faststart",
            ])
            .arg(&bridge),
    )
    .await?;
    std::fs::read(bridge).map_err(|_| (StatusCode::INTERNAL_SERVER_ERROR, "Missing bridge"))
}
async fn loopify(
    State(service): State<Arc<Service>>,
    headers: HeaderMap,
    body: Bytes,
) -> Result<impl IntoResponse, Failure> {
    if !authorized(&headers, &service.token) {
        return Err((StatusCode::UNAUTHORIZED, "Unauthorized"));
    }
    let _permit = service.gpu.try_acquire().map_err(|_| {
        (
            StatusCode::TOO_MANY_REQUESTS,
            "Another take is being processed. Try again shortly.",
        )
    })?;
    let input: Request = serde_json::from_slice(&body)
        .map_err(|_| (StatusCode::BAD_REQUEST, "Expected head and tail clips"))?;
    let tail = STANDARD
        .decode(input.tail)
        .map_err(|_| (StatusCode::BAD_REQUEST, "Invalid tail clip"))?;
    let head = STANDARD
        .decode(input.head)
        .map_err(|_| (StatusCode::BAD_REQUEST, "Invalid head clip"))?;
    if [tail.len(), head.len()]
        .iter()
        .any(|&n| n == 0 || n > 4 * 1024 * 1024)
    {
        return Err((
            StatusCode::BAD_REQUEST,
            "Clip must be between 1 byte and 4 MiB",
        ));
    }
    let job = Job(PathBuf::from("/service/jobs").join(uuid::Uuid::new_v4().to_string()));
    std::fs::create_dir_all(&job.0)
        .map_err(|_| (StatusCode::INTERNAL_SERVER_ERROR, "Could not prepare job"))?;
    for (name, data) in [("tail.mov", tail), ("head.mov", head)] {
        std::fs::write(job.0.join(name), data)
            .map_err(|_| (StatusCode::INTERNAL_SERVER_ERROR, "Could not save clip"))?;
    }
    let result = tokio::time::timeout(Duration::from_secs(600), generate(&job.0))
        .await
        .map_err(|_| {
            (
                StatusCode::GATEWAY_TIMEOUT,
                "Generation timed out. Your original take is unchanged.",
            )
        })??;
    Ok(([("content-type", "video/quicktime")], result))
}
#[tokio::main]
async fn main() {
    let token = std::env::var("LOOPIFY_TOKEN").expect("LOOPIFY_TOKEN is required");
    assert!(
        token.len() >= 32,
        "LOOPIFY_TOKEN must have at least 32 characters"
    );
    let service = Arc::new(Service {
        token,
        gpu: Semaphore::new(1),
    });
    let app = Router::new().route("/health", get(|| async { Json(serde_json::json!({"status":"ok", "model":"ltxv-13b-0.9.8-distilled", "bridgeFrames":23, "fps":30})) }))
        .route("/loopify", post(loopify)).layer(DefaultBodyLimit::max(12 * 1024 * 1024)).with_state(service);
    axum::serve(
        tokio::net::TcpListener::bind("0.0.0.0:8000").await.unwrap(),
        app,
    )
    .await
    .unwrap();
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn requires_exact_bearer_token() {
        let mut headers = HeaderMap::new();
        assert!(!authorized(&headers, "secret"));
        headers.insert("authorization", "Bearer secret".parse().unwrap());
        assert!(authorized(&headers, "secret"));
        assert!(!authorized(&headers, "secrex"));
        assert!(!authorized(&headers, "secret-extra"));
    }
}
