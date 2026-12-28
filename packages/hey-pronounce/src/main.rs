use clap::{Parser, Subcommand};
use ort::{session::Session, value::Tensor};
use serde_json::{Value, json};
use std::{
    collections::HashMap,
    error::Error,
    fs,
    os::fd::AsRawFd,
    os::unix::fs::{OpenOptionsExt, PermissionsExt},
    path::{Path, PathBuf},
    process::Command,
    time::Instant,
};
unsafe extern "C" {
    fn flock(fd: i32, operation: i32) -> i32;
}
type Result<T> = std::result::Result<T, Box<dyn Error>>;

#[derive(Parser)]
#[command(
    about = "Local English pronunciation observations and conversation recordings",
    version
)]
struct Cli {
    /// Restrict recording lookups to a chat (defaults to the conversation agent's chat)
    #[arg(long, global = true)]
    chat: Option<String>,
    #[command(subcommand)]
    command: Action,
}
#[derive(Subcommand)]
enum Action {
    /// Latest recording, transcript, path and saved feedback
    Latest,
    /// Recent recordings, newest first
    List {
        #[arg(long, default_value_t = 20)]
        limit: usize,
    },
    /// Complete pending analysis and return recent concise feedback in one call
    Feedback {
        /// Wait for or complete pending analysis in this call
        #[arg(long)]
        sync: bool,
        #[arg(long, default_value_t = 5)]
        limit: usize,
    },
    Show {
        id: String,
    },
    /// Compare detected phones to reference text, or infer words from the recording
    Analyze {
        #[arg(default_value = "latest")]
        recording: String,
        #[arg(long)]
        reference: Option<String>,
    },
    /// Show or set the shared pronunciation / demonstration settings
    Config {
        #[arg(long)]
        accent: Option<String>,
        #[arg(long)]
        voice: Option<String>,
    },
    /// Installed American English demonstration voices
    Voices,
    /// Speak using the configured demonstration voice
    Speak {
        text: String,
    },
}
fn root() -> PathBuf {
    PathBuf::from(std::env::var_os("HOME").expect("HOME is missing"))
        .join("Library/Application Support/Hey Pronounce")
}
fn read_json(path: &Path) -> Result<Value> {
    Ok(serde_json::from_slice(&fs::read(path)?)?)
}
fn write_json(path: &Path, value: &Value) -> Result<()> {
    let staging = path.with_extension(format!("{}.json", std::process::id()));
    fs::write(&staging, serde_json::to_vec_pretty(value)?)?;
    fs::set_permissions(&staging, fs::Permissions::from_mode(0o600))?;
    fs::rename(staging, path)?;
    Ok(())
}
fn config() -> Result<Value> {
    let path = root().join("config.json");
    if path.exists() {
        read_json(&path)
    } else {
        Ok(json!({"accent":"en-US", "voice":"Samantha"}))
    }
}
fn recordings(scope: Option<&str>) -> Result<Vec<(PathBuf, Value)>> {
    let mut clips = Vec::new();
    let directory = root().join("Recordings");
    if !directory.exists() {
        return Ok(clips);
    }
    for chat in fs::read_dir(directory)? {
        let chat = chat?.path();
        if !chat.is_dir() {
            continue;
        }
        for file in fs::read_dir(chat)? {
            let path = file?.path();
            if path.extension().is_some_and(|x| x == "json")
                && !path.to_string_lossy().ends_with(".feedback.json")
                && let Ok(value) = read_json(&path)
                && value["id"].is_string()
                && scope.is_none_or(|chat| {
                    value["chat_id"]
                        .as_str()
                        .is_some_and(|id| id.eq_ignore_ascii_case(chat))
                })
            {
                clips.push((path, value));
            }
        }
    }
    clips.sort_by(|a, b| {
        b.1["recorded_at"]
            .as_f64()
            .unwrap_or(0.)
            .total_cmp(&a.1["recorded_at"].as_f64().unwrap_or(0.))
    });
    Ok(clips)
}
fn find(id: &str, scope: Option<&str>) -> Result<(PathBuf, Value)> {
    recordings(scope)?
        .into_iter()
        .find(|(_, v)| id == "latest" || v["id"].as_str() == Some(id))
        .ok_or_else(|| "No matching recording".into())
}
fn show(path: &Path, mut value: Value) -> Value {
    if let Ok(feedback) = read_json(&path.with_extension("feedback.json")) {
        value["feedback"] = feedback;
    } else {
        value["feedback_status"] = json!(if value["analysis_error"].is_string() {
            "error"
        } else {
            "pending_or_unavailable"
        });
    }
    value
}
fn voices() -> Result<Vec<Value>> {
    let output = Command::new("/usr/bin/say").args(["-v", "?"]).output()?;
    if !output.status.success() {
        return Err("Could not list installed voices".into());
    }
    let mut voices: Vec<Value> = String::from_utf8(output.stdout)?.lines().filter_map(|line| {
        let (name, rest) = line.split_once("en_US")?;
        Some(json!({"voice":name.trim(),"accent":"en-US","sample":rest.trim().trim_start_matches('#').trim()}))
    }).collect();
    if root().join("cosette.safetensors").exists() {
        voices.insert(
            0,
            json!({"voice":"Pocket Cosette","accent":"en-US","engine":"pocket-tts"}),
        );
    }
    Ok(voices)
}
// Standard RIFF PCM; recordings use mono 16 kHz s16le. No decoder dependency or shell.
fn waveform(path: &Path) -> Result<Vec<f32>> {
    if fs::metadata(path)?.len() > 16_000 * 2 * 120 + 65536 {
        return Err(
            "Recording exceeds the two-minute size limit; supply mono 16 kHz PCM WAV".into(),
        );
    }
    let bytes = fs::read(path)?;
    if bytes.len() < 12 || &bytes[..4] != b"RIFF" || &bytes[8..12] != b"WAVE" {
        return Err("Expected a mono 16 kHz 16-bit PCM WAV file".into());
    }
    let mut format = false;
    let mut samples = None;
    let mut offset = 12;
    while offset + 8 <= bytes.len() {
        let len = u32::from_le_bytes(bytes[offset + 4..offset + 8].try_into()?) as usize;
        let end = offset + 8 + len;
        if end > bytes.len() {
            return Err("Truncated WAV chunk".into());
        }
        let data = &bytes[offset + 8..end];
        match &bytes[offset..offset + 4] {
            b"fmt " if data.len() >= 16 => {
                format = u16::from_le_bytes(data[..2].try_into()?) == 1
                    && u16::from_le_bytes(data[2..4].try_into()?) == 1
                    && u32::from_le_bytes(data[4..8].try_into()?) == 16000
                    && u16::from_le_bytes(data[14..16].try_into()?) == 16;
            }
            b"data" => {
                if !len.is_multiple_of(2) {
                    return Err("Incomplete PCM sample".into());
                }
                samples = Some(
                    data.as_chunks::<2>()
                        .0
                        .iter()
                        .map(|x| f32::from(i16::from_le_bytes([x[0], x[1]])) / 32768.)
                        .collect::<Vec<_>>(),
                );
            }
            _ => {}
        }
        offset = end + len % 2;
    }
    if !format {
        return Err("Expected mono 16 kHz 16-bit PCM WAV; convert with afconvert -f WAVE -d LEI16@16000 -c 1 input output.wav".into());
    }
    let samples = samples.ok_or("WAV has no audio")?;
    if !(400..=16000 * 120).contains(&samples.len()) {
        return Err("Recording must be between 25 ms and two minutes".into());
    }
    Ok(samples)
}
#[derive(Debug)]
struct Phone {
    text: String,
    start: f64,
    end: f64,
    probability: f32,
}
fn decode(
    logits: &[f32],
    width: usize,
    labels: &[String],
    start: f64,
    frame_start: usize,
    frame_end: usize,
) -> Vec<Phone> {
    let mut result: Vec<Phone> = Vec::new();
    let mut previous = 0;
    for (frame, row) in logits.chunks_exact(width).enumerate() {
        if frame < frame_start || frame >= frame_end {
            continue;
        }
        let (id, peak) = row
            .iter()
            .enumerate()
            .max_by(|a, b| a.1.total_cmp(b.1))
            .unwrap();
        let probability = 1. / row.iter().map(|x| (x - peak).exp()).sum::<f32>();
        if id != 0 && id < labels.len() {
            if id == previous {
                if let Some(last) = result.last_mut() {
                    last.end = start + frame as f64 * 0.02 + 0.025;
                    last.probability = last.probability.min(probability);
                }
            } else if !labels[id].starts_with('<') {
                result.push(Phone {
                    text: labels[id].clone(),
                    start: start + frame as f64 * 0.02,
                    end: start + frame as f64 * 0.02 + 0.025,
                    probability,
                });
            }
        }
        previous = id;
    }
    result
}
fn infer(samples: &[f32]) -> Result<(Vec<Phone>, String)> {
    let library = [root().join("libonnxruntime.dylib"), PathBuf::from("/opt/homebrew/opt/hey-boss/libexec/Hey Boss.app/Contents/Frameworks/libonnxruntime.dylib")].into_iter().find(|x| x.exists()).ok_or("Install hey-pronounce first: ONNX Runtime is missing")?;
    ort::init_from(library)?.commit();
    let mut session = Session::builder()?
        .with_intra_threads(2)?
        .with_inter_threads(1)?
        .commit_from_file(root().join("model_int8.onnx"))?;
    let vocabulary = read_json(&root().join("vocab.json"))?;
    let mut labels = vec![String::new(); 392];
    for (label, id) in vocabulary.as_object().ok_or("Invalid phone vocabulary")? {
        if let Some(i) = id.as_u64().filter(|x| *x < 392) {
            labels[i as usize] = label.clone();
        }
    }
    let chars = [
        "<pad>", "<s>", "</s>", "<unk>", " ", "E", "T", "A", "O", "N", "I", "H", "S", "R", "D",
        "L", "U", "M", "W", "C", "F", "G", "Y", "P", "B", "V", "K", "'", "X", "J", "Q", "Z",
    ]
    .map(str::to_owned);
    let mut phones = Vec::new();
    let mut transcript = String::new();
    // Six-second cores with half-second context bound attention memory. Retain only
    // the core's frames; context prevents cutting phonemes at most chunk edges.
    for core in (0..samples.len()).step_by(96000) {
        let from = core.saturating_sub(8000);
        let end = (core + 104000).min(samples.len());
        let mut chunk = samples[from..end].to_vec();
        let mean = chunk.iter().map(|&x| x as f64).sum::<f64>() / chunk.len() as f64;
        let scale = (chunk
            .iter()
            .map(|&x| (x as f64 - mean).powi(2))
            .sum::<f64>()
            / chunk.len() as f64
            + 1e-7)
            .sqrt();
        chunk
            .iter_mut()
            .for_each(|x| *x = ((*x as f64 - mean) / scale) as f32);
        let output = session.run(ort::inputs![Tensor::from_array((
            [1usize, chunk.len()],
            chunk
        ))?])?;
        let (_, logits) = output["logits"].try_extract_tensor::<f32>()?;
        let first = (core - from) / 320;
        let last = ((core + 96000).min(samples.len()) - from) / 320;
        phones.extend(decode(
            logits,
            392,
            &labels,
            from as f64 / 16000.,
            first,
            last,
        ));
        let (_, logits) = output["asr_logits"].try_extract_tensor::<f32>()?;
        for phone in decode(logits, 32, &chars, from as f64 / 16000., first, last) {
            transcript.push_str(&phone.text);
        }
    }
    Ok((
        phones,
        transcript
            .split_whitespace()
            .collect::<Vec<_>>()
            .join(" ")
            .to_lowercase(),
    ))
}
fn ipa(phone: &str) -> &str {
    match phone.trim_end_matches(|c: char| c.is_ascii_digit()) {
        "AA" => "ɑ",
        "AE" => "æ",
        "AH" => {
            if phone.ends_with('0') {
                "ə"
            } else {
                "ʌ"
            }
        }
        "AO" => "ɔ",
        "AW" => "aʊ",
        "AY" => "aɪ",
        "B" => "b",
        "CH" => "tʃ",
        "D" => "d",
        "DH" => "ð",
        "EH" => "ɛ",
        "ER" => "ɚ",
        "EY" => "eɪ",
        "F" => "f",
        "G" => "ɡ",
        "HH" => "h",
        "IH" => "ɪ",
        "IY" => "i",
        "JH" => "dʒ",
        "K" => "k",
        "L" => "l",
        "M" => "m",
        "N" => "n",
        "NG" => "ŋ",
        "OW" => "oʊ",
        "OY" => "ɔɪ",
        "P" => "p",
        "R" => "ɹ",
        "S" => "s",
        "SH" => "ʃ",
        "T" => "t",
        "TH" => "θ",
        "UH" => "ʊ",
        "UW" => "u",
        "V" => "v",
        "W" => "w",
        "Y" => "j",
        "Z" => "z",
        "ZH" => "ʒ",
        x => x,
    }
}
fn equivalent(expected: &str, observed: &str) -> bool {
    let observed = observed.trim_end_matches('ː');
    expected == observed
        || matches!(
            (expected, observed),
            ("ɔ", "ɑ")
                | ("ɑ", "ɔ")
                | ("t" | "d", "ɾ")
                | ("ɚ", "ɜ" | "ɜɹ" | "əɹ")
                | ("ə", "ɐ" | "ʌ" | "ᵻ")
                | ("ʌ", "ɐ")
        )
}
fn alignment_phones(phones: &[Phone]) -> Vec<Phone> {
    let mut aligned = Vec::new();
    for (index, phone) in phones.iter().enumerate() {
        let parts: Vec<&str> = match phone.text.as_str() {
            "əl" => vec!["ə", "l"],
            "ɑːɹ" => vec!["ɑ", "ɹ"],
            "ɔːɹ" => vec!["ɔ", "ɹ"],
            "oːɹ" => vec!["o", "ɹ"],
            "ɛɹ" => vec!["ɛ", "ɹ"],
            "ɪɹ" => vec!["ɪ", "ɹ"],
            "ʊɹ" => vec!["ʊ", "ɹ"],
            "aɪɚ" => vec!["aɪ", "ɚ"],
            _ => vec![phone.text.as_str()],
        };
        for (part, text) in parts.iter().enumerate() {
            // The teacher can emit a compound token followed by its final phone.
            if parts.len() > 1
                && part == parts.len() - 1
                && phones.get(index + 1).is_some_and(|next| next.text == *text)
            {
                continue;
            }
            if *text == "ɹ"
                && index > 0
                && matches!(phones[index - 1].text.as_str(), "ɜ" | "ɜː" | "ɚ")
            {
                continue;
            }
            aligned.push(Phone {
                text: (*text).to_owned(),
                start: phone.start,
                end: phone.end,
                probability: phone.probability,
            });
        }
    }
    aligned
}
fn feedback(reference: &str, raw_phones: &[Phone]) -> Result<Value> {
    let phones = alignment_phones(raw_phones);
    let mut dictionary: HashMap<String, Vec<Vec<String>>> = HashMap::new();
    for line in fs::read_to_string(root().join("cmudict.dict"))?.lines() {
        let mut fields = line.split_whitespace();
        if let Some(word) = fields.next() {
            dictionary
                .entry(word.split('(').next().unwrap().to_owned())
                .or_default()
                .push(
                    fields
                        .take_while(|x| !x.starts_with('#'))
                        .map(|x| ipa(x).to_owned())
                        .collect(),
                );
        }
    }
    let words: Vec<_> = reference
        .split(|c: char| !c.is_alphabetic() && c != '\'' && c != '’')
        .filter(|x| !x.is_empty())
        .map(|x| x.to_lowercase().replace('’', "'"))
        .collect();
    let mut expected = Vec::new();
    let mut result = Vec::new();
    for (i, word) in words.iter().enumerate() {
        let pronunciation = dictionary.get(word).and_then(|p| p.first());
        result.push(json!({"word":word,"expected_ipa":pronunciation.map(|p| p.join(" ")),"observations":[],"status":if pronunciation.is_some() {"no_difference_detected"} else {"unknown_word"}}));
        if let Some(list) = pronunciation {
            for phone in list {
                expected.push((i, phone.as_str()));
            }
        }
    }
    if expected.len() > 4000 || phones.len() > 12000 {
        return Err("Too many phones to align safely".into());
    }
    let n = phones.len() + 1;
    let mut distance = vec![0u16; (expected.len() + 1) * n];
    for i in 0..=expected.len() {
        distance[i * n] = i as u16;
    }
    for (j, d) in distance[..n].iter_mut().enumerate() {
        *d = j as u16;
    }
    for i in 1..=expected.len() {
        for j in 1..n {
            distance[i * n + j] = (distance[(i - 1) * n + j - 1]
                + u16::from(!equivalent(expected[i - 1].1, &phones[j - 1].text)))
            .min(distance[(i - 1) * n + j] + 1)
            .min(distance[i * n + j - 1] + 1);
        }
    }
    let mut heard_words: Vec<Vec<&Phone>> = vec![Vec::new(); words.len()];
    let (mut i, mut j) = (expected.len(), phones.len());
    while i > 0 || j > 0 {
        let (word, expected_phone, heard) = if i > 0
            && j > 0
            && distance[i * n + j]
                == distance[(i - 1) * n + j - 1]
                    + u16::from(!equivalent(expected[i - 1].1, &phones[j - 1].text))
        {
            i -= 1;
            j -= 1;
            heard_words[expected[i].0].push(&phones[j]);
            if equivalent(expected[i].1, &phones[j].text) {
                continue;
            }
            (expected[i].0, Some(expected[i].1), Some(&phones[j]))
        } else if i > 0 && distance[i * n + j] == distance[(i - 1) * n + j] + 1 {
            i -= 1;
            (expected[i].0, Some(expected[i].1), None)
        } else {
            j -= 1;
            if expected.is_empty() {
                continue;
            }
            heard_words[expected[i.saturating_sub(1)].0].push(&phones[j]);
            (expected[i.saturating_sub(1)].0, None, Some(&phones[j]))
        };
        result[word]["status"] = json!("review");
        result[word]["observations"].as_array_mut().unwrap().push(json!({"expected":expected_phone,"heard":heard.map(|p| &p.text),"start_seconds":heard.map(|p| p.start),"end_seconds":heard.map(|p| p.end),"model_probability":heard.map(|p| p.probability)}));
    }
    for (index, word) in result.iter_mut().enumerate() {
        word["observations"].as_array_mut().unwrap().reverse();
        let heard = &mut heard_words[index];
        heard.reverse();
        word["heard_ipa"] = json!(
            heard
                .iter()
                .map(|p| p.text.as_str())
                .collect::<Vec<_>>()
                .join(" ")
        );
        word["start_seconds"] = json!(heard.first().map(|p| p.start));
        word["end_seconds"] = json!(heard.last().map(|p| p.end));
        if let Some(variant) = dictionary.get(&words[index]).and_then(|variants| {
            variants.iter().find(|variant| {
                variant.len() == heard.len()
                    && variant
                        .iter()
                        .zip(heard.iter())
                        .all(|(e, h)| equivalent(e, &h.text))
            })
        }) {
            word["expected_ipa"] = json!(variant.join(" "));
            word["observations"] = json!([]);
            word["status"] = json!("no_difference_detected");
        }
    }
    Ok(
        json!({"words":result,"notice":"Phone differences are review candidates, not pronunciation errors or grades. Dictionary variants, reductions, alignment and recognition errors can cause differences. Model probabilities are token likelihoods, not certainty that a pronunciation is wrong. Stress, rhythm and intonation are not assessed."}),
    )
}
fn analyze(recording: &str, reference: Option<&str>, scope: Option<&str>) -> Result<Value> {
    let start = Instant::now();
    let saved = if Path::new(recording).is_file() {
        None
    } else {
        Some(find(recording, scope)?)
    };
    let path = saved
        .as_ref()
        .and_then(|(_, v)| v["path"].as_str())
        .map(PathBuf::from)
        .unwrap_or_else(|| PathBuf::from(recording));
    // Advisory locks disappear on process exit; a manual analysis and the automatic
    // queue must never load two copies of the same recording's model work.
    let lock = saved
        .as_ref()
        .map(|(metadata, _)| {
            fs::OpenOptions::new()
                .create(true)
                .truncate(false)
                .read(true)
                .write(true)
                .mode(0o600)
                .open(metadata.with_extension("analysis.lock"))
        })
        .transpose()?;
    if let Some(lock) = &lock
        && unsafe { flock(lock.as_raw_fd(), 2 | 4) } != 0
    {
        return Ok(
            json!({"status":"pending","path":path,"message":"This recording is already being analyzed; retrieve feedback shortly."}),
        );
    }
    let cached = saved
        .as_ref()
        .and_then(|(metadata, _)| read_json(&metadata.with_extension("feedback.json")).ok());
    if reference.is_none()
        && let Some(value) = &cached
    {
        return Ok(value.clone());
    }
    let samples = waveform(&path)?;
    if samples.iter().map(|x| x * x).sum::<f32>() / (samples.len() as f32) < 1e-8 {
        return Err("Recording is silent; no pronunciation can be assessed".into());
    }
    let (phones, inferred) = if let Some(value) = &cached {
        let phones = value["phones"]
            .as_array()
            .ok_or("Saved phone data is invalid")?
            .iter()
            .map(|p| {
                Ok(Phone {
                    text: p["ipa"].as_str().ok_or("Missing phone")?.to_owned(),
                    start: p["start_seconds"].as_f64().ok_or("Missing start")?,
                    end: p["end_seconds"].as_f64().ok_or("Missing end")?,
                    probability: p["model_probability"]
                        .as_f64()
                        .ok_or("Missing probability")? as f32,
                })
            })
            .collect::<Result<Vec<_>>>()?;
        (
            phones,
            value["model_transcript"].as_str().unwrap_or("").to_owned(),
        )
    } else {
        infer(&samples)?
    };
    let transcript = saved
        .as_ref()
        .and_then(|(_, v)| v["transcript"].as_str())
        .filter(|x| !x.trim().is_empty());
    let text = reference.or(transcript).unwrap_or(&inferred);
    let mut value = feedback(text, &phones)?;
    value["path"] = json!(fs::canonicalize(&path)?);
    value["settings"] = config()?;
    value["reference"] = json!(text);
    value["reference_source"] = json!(if reference.is_some() {
        "provided"
    } else if transcript.is_some() {
        "conversation_transcript"
    } else {
        "model_transcript"
    });
    value["model_transcript"] = json!(inferred);
    value["phones"] = json!(phones.iter().map(|p| json!({"ipa":p.text,"start_seconds":p.start,"end_seconds":p.end,"model_probability":p.probability})).collect::<Vec<_>>());
    value["model"] = json!("OpenPronounce/wav2vec2-base-phones-en (int8)");
    value["duration_seconds"] = json!(samples.len() as f64 / 16000.);
    value["analysis_seconds"] = json!(start.elapsed().as_secs_f64());
    value["reference_warning"] = json!(if reference.is_none() {
        Some(
            "Inferred words can hide substitutions. Supply --reference for a known reading. The model's character head is experimental; check its transcript.",
        )
    } else {
        None
    });
    if let Some((metadata, _)) = saved
        && reference.is_none()
        && metadata.exists()
    {
        write_json(&metadata.with_extension("feedback.json"), &value)?;
    }
    Ok(value)
}
fn run() -> Result<Value> {
    let cli = Cli::parse();
    let scope = cli
        .chat
        .or_else(|| std::env::var("HEY_PRONOUNCE_CHAT_ID").ok());
    let scope = scope.as_deref();
    match cli.command {
        Action::Latest => {
            let (p, v) = find("latest", scope)?;
            Ok(show(&p, v))
        }
        Action::Show { id } => {
            let (p, v) = find(&id, scope)?;
            Ok(show(&p, v))
        }
        Action::List { limit } => Ok(json!(
            recordings(scope)?
                .into_iter()
                .take(limit)
                .map(|(_, v)| v)
                .collect::<Vec<_>>()
        )),
        Action::Feedback { limit, sync } => {
            let deadline = Instant::now() + std::time::Duration::from_secs(30);
            for (path, value) in recordings(scope)?
                .into_iter()
                .take(if sync { limit } else { 0 })
            {
                if value["transcription_status"] == "pending" {
                    continue;
                }
                while !path.with_extension("feedback.json").exists() && Instant::now() < deadline {
                    match analyze(
                        value["id"].as_str().ok_or("Missing recording ID")?,
                        None,
                        scope,
                    ) {
                        Ok(result) if result["status"] == "pending" => {
                            std::thread::sleep(std::time::Duration::from_millis(100))
                        }
                        Ok(_) => break,
                        Err(error) => {
                            let mut metadata = read_json(&path)?;
                            metadata["analysis_error"] = json!(error.to_string());
                            write_json(&path, &metadata)?;
                            break;
                        }
                    }
                }
            }
            Ok(json!(
                recordings(scope)?
                    .into_iter()
                    .take(limit)
                    .map(|(path, value)| {
                        let mut value = show(&path, value);
                        if let Some(feedback) = value["feedback"].as_object_mut() {
                            feedback.remove("phones");
                            if let Some(words) =
                                feedback.get_mut("words").and_then(Value::as_array_mut)
                            {
                                let count = words.len();
                                words.retain(|word| word["status"] != "no_difference_detected");
                                feedback.insert("word_count".into(), json!(count));
                            }
                        }
                        value
                    })
                    .collect::<Vec<_>>()
            ))
        }
        Action::Analyze {
            recording,
            reference,
        } => {
            let result = analyze(&recording, reference.as_deref(), scope);
            if let Err(error) = &result
                && let Ok((path, mut metadata)) = find(&recording, scope)
            {
                metadata["analysis_error"] = json!(error.to_string());
                let _ = write_json(&path, &metadata);
            }
            result
        }
        Action::Config { accent, voice } => {
            let mut value = config()?;
            if let Some(accent) = accent {
                if accent != "en-US" {
                    return Err(
                        "Only en-US is supported by the English model and CMU dictionary".into(),
                    );
                }
                value["accent"] = json!(accent);
            }
            if let Some(voice) = voice {
                if !voices()?.iter().any(|x| x["voice"] == voice) {
                    return Err("Choose an installed en-US voice from hey-pronounce voices".into());
                }
                value["voice"] = json!(voice);
            }
            fs::create_dir_all(root())?;
            fs::set_permissions(root(), fs::Permissions::from_mode(0o700))?;
            write_json(&root().join("config.json"), &value)?;
            Ok(value)
        }
        Action::Voices => Ok(json!(voices()?)),
        Action::Speak { text } => {
            let settings = config()?;
            if !voices()?.iter().any(|v| v["voice"] == settings["voice"]) {
                return Err(
                    "The configured voice is unavailable; choose one from hey-pronounce voices"
                        .into(),
                );
            }
            if settings["voice"] == "Pocket Cosette" {
                let home = PathBuf::from(std::env::var_os("HOME").ok_or("HOME missing")?);
                let model = home.join(
                    "Library/Application Support/hey-talk/models/pocket-tts-english-18m-2026-10",
                );
                let output = root().join(format!("demonstration-{}.wav", std::process::id()));
                let result = (|| -> Result<()> {
                    let status = Command::new(
                        home.join("Applications/Hey Talk.app/Contents/Helpers/pocket-tts"),
                    )
                    .current_dir(&model)
                    .arg("generate")
                    .arg("--quiet")
                    .arg("--config")
                    .arg(model.join("config.yaml"))
                    .arg("--voice")
                    .arg(root().join("cosette.safetensors"))
                    .arg("--text")
                    .arg(&text)
                    .arg("--output-path")
                    .arg(&output)
                    .status()?;
                    if !status.success() {
                        return Err("Neural speech synthesis failed".into());
                    }
                    if !Command::new("/usr/bin/afplay")
                        .arg(&output)
                        .status()?
                        .success()
                    {
                        return Err("Speech playback failed".into());
                    }
                    Ok(())
                })();
                let _ = fs::remove_file(output);
                result?;
                return Ok(json!({"spoken":true,"settings":settings}));
            }
            // say interprets embedded [[...]] commands. A demonstration is plain text.
            let text = text.replace("[[", "[");
            let status = Command::new("/usr/bin/say")
                .args([
                    "-v",
                    settings["voice"].as_str().ok_or("Invalid voice setting")?,
                    "--",
                    &text,
                ])
                .status()?;
            if !status.success() {
                return Err("Speech synthesis failed".into());
            }
            Ok(json!({"spoken":true,"settings":settings}))
        }
    }
}
fn main() {
    match run() {
        Ok(value) => println!("{}", serde_json::to_string_pretty(&value).unwrap()),
        Err(error) => {
            eprintln!("{}", json!({"error":error.to_string()}));
            std::process::exit(1);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn ctc_preserves_repetition_after_blank() {
        let labels = vec!["<pad>".into(), "t".into(), "ə".into()];
        let decoded = decode(
            &[0., 9., 0., 0., 9., 0., 9., 0., 0., 0., 9., 0., 0., 0., 9.],
            3,
            &labels,
            0.,
            0,
            5,
        );
        assert_eq!(
            decoded.iter().map(|x| x.text.as_str()).collect::<Vec<_>>(),
            ["t", "t", "ə"]
        );
        assert_eq!(decoded[0].end, 0.045);
    }
    #[test]
    fn american_variants_are_not_flagged() {
        assert!(equivalent("t", "ɾ"));
        assert!(equivalent("i", "iː"));
        assert!(!equivalent("θ", "s"));
    }
    #[test]
    fn stress_controls_schwa() {
        assert_eq!(ipa("AH0"), "ə");
        assert_eq!(ipa("AH1"), "ʌ");
    }
    #[test]
    fn compound_phone_tokens_match_dictionary_units() {
        let raw = ["ɑːɹ", "əl", "l", "ɜː", "ɹ"].map(|text| Phone {
            text: text.into(),
            start: 0.,
            end: 0.1,
            probability: 0.9,
        });
        assert_eq!(
            alignment_phones(&raw)
                .iter()
                .map(|p| p.text.as_str())
                .collect::<Vec<_>>(),
            ["ɑ", "ɹ", "ə", "l", "ɜː"]
        );
        assert!(equivalent("ə", "ʌ"));
    }
}
