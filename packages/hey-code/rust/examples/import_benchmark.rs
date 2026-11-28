//! Measures first import, unchanged checks, and appending to a 100,000-message log.
use hey_code_core::Store;
use serde_json::json;
use std::fs::{File, OpenOptions};
use std::io::{BufWriter, Write};
use std::path::PathBuf;
use std::time::Instant;
fn main() -> Result<(), Box<dyn std::error::Error>> {
    let directory = PathBuf::from(
        std::env::args()
            .nth(1)
            .ok_or("Pass a new fixture directory")?,
    );
    std::fs::create_dir(&directory)?;
    let source = directory.join("codex.jsonl");
    let mut writer = BufWriter::new(File::create(&source)?);
    writeln!(
        writer,
        "{}",
        json!({"type":"session_meta","payload":{"id":"stress","cwd":"/work/stress"}})
    )?;
    for i in 0..100_000 {
        writeln!(
            writer,
            "{}",
            json!({"type":"response_item","payload":{"type":"message","role":"assistant","content":[{"type":"output_text","text":format!("{i}: {}","Persisted conversation text. ".repeat(20))}]}})
        )?;
    }
    writer.flush()?;
    drop(writer);
    let source_bytes = std::fs::metadata(&source)?.len();
    let mut store = Store::open(&directory.join("history.db"))?;
    let request = json!({"op":"import","provider":"codex","path":source});
    let start = Instant::now();
    let mut batch_ms = Vec::new();
    loop {
        let batch_start = Instant::now();
        let result = store.call(&request)?;
        batch_ms.push(batch_start.elapsed().as_secs_f64() * 1000.);
        if result["hasMore"] != true {
            break;
        }
    }
    let first_ms = start.elapsed().as_secs_f64() * 1000.;
    batch_ms.sort_by(f64::total_cmp);
    let mut unchanged_ms = Vec::new();
    for _ in 0..100 {
        let start = Instant::now();
        let result = store.call(&request)?;
        unchanged_ms.push(start.elapsed().as_secs_f64() * 1000.);
        assert_eq!(result["bytesRead"], 0);
    }
    unchanged_ms.sort_by(f64::total_cmp);
    let append=json!({"type":"response_item","payload":{"type":"message","role":"assistant","content":[{"type":"output_text","text":"New reply"}]}}).to_string()+"\n";
    OpenOptions::new()
        .append(true)
        .open(&source)?
        .write_all(append.as_bytes())?;
    let start = Instant::now();
    let result = store.call(&request)?;
    let append_ms = start.elapsed().as_secs_f64() * 1000.;
    assert_eq!(result["messages"], 1);
    assert!(result["bytesRead"].as_u64().unwrap() <= append.len() as u64 + 128);
    println!(
        "{}",
        serde_json::to_string_pretty(
            &json!({"messages":100000,"sourceBytes":source_bytes,"firstImportMs":first_ms,"batches":batch_ms.len(),"batchP95Ms":batch_ms[batch_ms.len()*95/100],"unchangedP95Ms":unchanged_ms[95],"unchangedBytesRead":0,"appendMs":append_ms,"appendBytesRead":result["bytesRead"]})
        )?
    );
    Ok(())
}
