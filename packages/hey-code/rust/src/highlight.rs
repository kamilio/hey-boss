//! The pinned Pierre lexer used by T3, running without JavaScript or the history store.
use crate::Result;
use serde_json::{Value, json};
use std::collections::BTreeMap;
use std::sync::{Mutex, OnceLock};
use wasmi::{
    Caller, Config, Engine, Linker, Memory, Module, Store, StoreLimits, StoreLimitsBuilder,
    TypedFunc,
};

pub(crate) const MAX_REQUEST_BYTES: usize = 128 * 1024;
const MAX_UTF16: usize = 20_000;
const MAX_RECORD_BYTES: usize = (MAX_UTF16 * 2 + 2) * 8;
const FUEL: u64 = 50_000_000;
const INPUT: usize = 81_920;
const WASM: &[u8] = include_bytes!("../data/highlights/highlights.wasm");
static RUNTIME: OnceLock<Mutex<Option<Highlighter>>> = OnceLock::new();

#[derive(Debug, PartialEq)]
struct Span {
    location: u32,
    length: u32,
    light: u32,
    dark: u32,
}

struct Highlighter {
    store: Store<StoreLimits>,
    memory: Memory,
    highlight: TypedFunc<(), ()>,
    languages: BTreeMap<String, u8>,
    colors: Vec<[u32; 2]>,
}

pub(crate) fn call(input: &[u8]) -> Result<Value> {
    if input.len() > MAX_REQUEST_BYTES {
        return Err("Highlight request exceeds 128 KiB".into());
    }
    let request: Value = serde_json::from_slice(input)?;
    let language = request["language"]
        .as_str()
        .ok_or("Missing highlight language")?;
    let text = request["text"].as_str().ok_or("Missing highlight text")?;
    let length = text.encode_utf16().take(MAX_UTF16 + 1).count();
    if length > MAX_UTF16 {
        return Err("Highlight text exceeds 20000 UTF-16 units".into());
    }
    if text.is_empty() {
        return Ok(json!({"spans":[]}));
    }
    let mutex = RUNTIME.get_or_init(|| Mutex::new(None));
    let mut cached = match mutex.lock() {
        Ok(cached) => cached,
        Err(poisoned) => {
            let mut cached = poisoned.into_inner();
            *cached = None;
            mutex.clear_poison();
            cached
        }
    };
    if cached.is_none() {
        *cached = Some(Highlighter::new()?);
    }
    let runtime = cached.as_mut().unwrap();
    let language = if language.len() > 128 {
        0
    } else {
        runtime
            .languages
            .get(&language.to_lowercase())
            .copied()
            .unwrap_or(0)
    };
    let spans = match runtime.run(language, text, length as u32) {
        Ok(spans) => spans,
        Err(error) => {
            // A trapped lexer may have partially updated its globals. Replace it on retry.
            *cached = None;
            return Err(error);
        }
    };
    drop(cached);
    // Each span consumes at least one of the bounded UTF-16 units: at most 20k spans,
    // and under 2 MiB of JSON even without coalescing.
    let spans: Vec<_> = spans
        .into_iter()
        .map(|span| {
            json!({
                "location":span.location,"length":span.length,"light":span.light,"dark":span.dark
            })
        })
        .collect();
    Ok(json!({"spans":spans}))
}

impl Highlighter {
    fn new() -> Result<Self> {
        let mut config = Config::default();
        config.consume_fuel(true).wasm_simd(true);
        let engine = Engine::new(&config);
        let module = Module::new(&engine, WASM)?;
        let limits = StoreLimitsBuilder::new()
            .memory_size(8 * 1024 * 1024)
            .trap_on_grow_failure(true)
            .build();
        let mut store = Store::new(&engine, limits);
        store.limiter(|limits| limits);
        store.set_fuel(FUEL)?;
        let mut linker = Linker::new(&engine);
        linker.func_wrap(
            "env",
            "is_id_start",
            |caller: Caller<'_, StoreLimits>, ptr: i32, len: i32| {
                identifier(caller, ptr, len, false)
            },
        )?;
        linker.func_wrap(
            "env",
            "is_id_continue",
            |caller: Caller<'_, StoreLimits>, ptr: i32, len: i32| {
                identifier(caller, ptr, len, true)
            },
        )?;
        let instance = linker.instantiate_and_start(&mut store, &module)?;
        Ok(Self {
            memory: instance
                .get_memory(&store, "memory")
                .ok_or("Missing lexer memory")?,
            highlight: instance.get_typed_func::<(), ()>(&store, "highlight")?,
            store,
            languages: serde_json::from_str(include_str!("../data/highlights/languages.json"))?,
            colors: serde_json::from_str(include_str!("../data/highlights/colors.json"))?,
        })
    }

    fn run(&mut self, language: u8, text: &str, length: u32) -> Result<Vec<Span>> {
        self.store.set_fuel(FUEL)?;
        let needed = (INPUT + text.len() + 96).div_ceil(65536) as u64;
        let current = self.memory.size(&self.store);
        if needed > current {
            self.memory.grow(&mut self.store, needed - current)?;
        }
        let data = self.memory.data_mut(&mut self.store);
        data[0] = language;
        data[1] = 3; // UTF-16 line records; the lexer does not render HTML.
        data[2..6].copy_from_slice(&(text.len() as u32).to_le_bytes());
        data[INPUT..INPUT + text.len()].copy_from_slice(text.as_bytes());
        data[INPUT + text.len()] = 0;
        self.highlight.call(&mut self.store, ())?;
        let data = self.memory.data(&self.store);
        let start = u32::from_le_bytes(data[6..10].try_into()?) as usize;
        let size = u32::from_le_bytes(data[10..14].try_into()?) as usize;
        if size > MAX_RECORD_BYTES || size % 8 != 0 {
            return Err("Invalid highlight record count".into());
        }
        let records = data
            .get(start..start + size)
            .ok_or("Invalid highlight record address")?;
        let mut spans: Vec<Span> = Vec::with_capacity((size / 8).min(MAX_UTF16));
        let mut chars = text.chars();
        let mut location = 0;
        for record in records.chunks_exact(8) {
            let end = u32::from_le_bytes(record[..4].try_into()?);
            let token = u32::from_le_bytes(record[4..].try_into()?);
            if end < location || end > length {
                return Err("Invalid highlight range".into());
            }
            let colors = if token == u32::MAX {
                None
            } else {
                Some(
                    self.colors
                        .get(token as usize)
                        .ok_or("Invalid highlight color")?,
                )
            };
            let mut consumed = location;
            let mut visible = false;
            while consumed < end {
                let ch = chars.next().ok_or("Invalid highlight text range")?;
                consumed += ch.len_utf16() as u32;
                visible |= !js_whitespace(ch);
            }
            if consumed != end {
                return Err("Highlight range splits a Unicode scalar".into());
            }
            // A marker advances past a line ending. T3 also omits whitespace-only tokens.
            if let Some(&[light, dark]) = colors.filter(|_| end > location && visible) {
                if let Some(previous) = spans.last_mut().filter(|previous| {
                    previous.location + previous.length == location
                        && previous.light == light
                        && previous.dark == dark
                }) {
                    previous.length = end - previous.location;
                } else {
                    spans.push(Span {
                        location,
                        length: end - location,
                        light,
                        dark,
                    });
                }
            }
            location = end;
        }
        Ok(spans)
    }
}

fn identifier(caller: Caller<'_, StoreLimits>, ptr: i32, len: i32, continuation: bool) -> i32 {
    if ptr < 0 || !(2..=4).contains(&len) {
        return 0;
    }
    let Some(memory) = caller
        .get_export("memory")
        .and_then(|export| export.into_memory())
    else {
        return 0;
    };
    let Some(bytes) = memory
        .data(&caller)
        .get(ptr as usize..ptr as usize + len as usize)
    else {
        return 0;
    };
    let Some(ch) = std::str::from_utf8(bytes)
        .ok()
        .and_then(|s| s.chars().next())
    else {
        return 0;
    };
    if continuation {
        (unicode_id_start::is_id_continue(ch) || matches!(ch, '\u{200c}' | '\u{200d}')) as i32
    } else {
        unicode_id_start::is_id_start(ch) as i32
    }
}

fn js_whitespace(ch: char) -> bool {
    // ECMAScript trim(), including BOM but excluding U+0085 (Rust trim differs).
    matches!(ch, '\u{0009}'..='\u{000d}' | ' ' | '\u{00a0}' | '\u{1680}'
        | '\u{2000}'..='\u{200a}' | '\u{2028}' | '\u{2029}' | '\u{202f}'
        | '\u{205f}' | '\u{3000}' | '\u{feff}')
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::ffi::{CStr, CString};

    fn request(language: &str, text: &str) -> Result<Value> {
        call(&serde_json::to_vec(
            &json!({"language":language,"text":text}),
        )?)
    }

    fn ffi(request: Option<&CStr>) -> Value {
        let output = unsafe { crate::hc_highlight(request.map_or(std::ptr::null(), CStr::as_ptr)) };
        assert!(!output.is_null());
        let bytes = unsafe { CStr::from_ptr(output) }.to_bytes().to_owned();
        unsafe { crate::hc_free(output) };
        serde_json::from_slice(&bytes).unwrap()
    }

    #[test]
    fn reference_spans_match_every_picker_language_and_embedded_code() {
        let fixtures: Vec<Value> =
            serde_json::from_str(include_str!("../data/highlights/parity.json")).unwrap();
        assert_eq!(fixtures.len(), 53);
        for fixture in fixtures {
            let actual = request(
                fixture["language"].as_str().unwrap(),
                fixture["text"].as_str().unwrap(),
            )
            .unwrap();
            assert_eq!(actual["spans"], fixture["spans"], "{}", fixture["name"]);
        }
    }

    #[test]
    fn unknown_and_plain_languages_use_the_exact_theme_foreground() {
        let expected =
            json!({"spans":[{"location":0,"length":11,"light":0x0a0a0a,"dark":0xfafafa}]});
        for language in [
            "",
            "text",
            "TXT",
            "plain",
            "plaintext",
            "ansi",
            "not-a-language",
        ] {
            assert_eq!(request(language, "let x = 42;").unwrap(), expected);
            assert_eq!(request(language, "").unwrap(), json!({"spans":[]}));
        }
        assert_eq!(request(&"a".repeat(129), "let x = 42;").unwrap(), expected);
        assert_eq!(
            request("JavaScript", "const x = 42;").unwrap(),
            request("js", "const x = 42;").unwrap()
        );
        assert_eq!(
            request("Kotlin", "val x = 42").unwrap(),
            request("kotlin", "val x = 42").unwrap()
        );
    }

    #[test]
    fn limits_count_utf16_and_accept_fully_escaped_json() {
        let at_limit = "🦀".repeat(10_000);
        assert!(request("javascript", &at_limit).is_ok());
        assert!(
            request("javascript", &(at_limit + "x"))
                .unwrap_err()
                .to_string()
                .contains("20000")
        );
        let escaped = format!(
            "{{\"language\":\"js\",\"text\":\"{}\"}}",
            "\\u0800".repeat(MAX_UTF16)
        );
        assert!(call(escaped.as_bytes()).is_ok());
        assert!(call(&vec![b' '; MAX_REQUEST_BYTES + 1]).is_err());
        let oversized = CString::new(" ".repeat(MAX_REQUEST_BYTES + 1)).unwrap();
        assert_eq!(
            ffi(Some(&oversized))["error"],
            "Highlight request exceeds 128 KiB"
        );
        assert!(request("text", &"x".repeat(MAX_UTF16 + 1)).is_err());
    }

    #[test]
    fn ffi_rejects_invalid_requests_and_preserves_embedded_nul() {
        assert_eq!(ffi(None)["ok"], false);
        for value in [
            b"{".as_slice(),
            b"{}",
            b"{\"language\":1,\"text\":\"x\"}",
            &[0xff],
        ] {
            assert_eq!(ffi(Some(&CString::new(value).unwrap()))["ok"], false);
        }
        let input =
            CString::new("{\"language\":\"javascript\",\"text\":\"const x = \\\"a\\u0000b\\\";\"}")
                .unwrap();
        let response = ffi(Some(&input));
        assert_eq!(response["ok"], true);
        assert_eq!(
            response["result"],
            request("javascript", "const x = \"a\0b\";").unwrap()
        );
        let spans = response["result"]["spans"].as_array().unwrap();
        assert!(
            spans
                .iter()
                .any(|span| span["location"].as_u64().unwrap() > 10)
        );
    }

    #[test]
    fn output_is_bounded_sorted_and_coalesced() {
        let result = request("javascript", &"a+".repeat(MAX_UTF16 / 2)).unwrap();
        assert!(serde_json::to_vec(&result).unwrap().len() < 2 * 1024 * 1024);
        let spans = result["spans"].as_array().unwrap();
        assert!(spans.len() > 10_000 && spans.len() <= MAX_UTF16);
        for span in spans {
            assert!(span["length"].as_u64().unwrap() > 0);
            assert!(
                span["location"].as_u64().unwrap() + span["length"].as_u64().unwrap()
                    <= MAX_UTF16 as u64
            );
        }
        for pair in spans.windows(2) {
            let end = pair[0]["location"].as_u64().unwrap() + pair[0]["length"].as_u64().unwrap();
            let start = pair[1]["location"].as_u64().unwrap();
            assert!(end <= start);
            assert!(
                end != start
                    || pair[0]["light"] != pair[1]["light"]
                    || pair[0]["dark"] != pair[1]["dark"]
            );
        }
    }

    #[test]
    fn fuel_interrupts_work_and_next_run_recovers() {
        let mut runtime = Highlighter::new().unwrap();
        let source = "`${".to_owned() + &"${".repeat(9_998) + "x";
        assert_eq!(source.encode_utf16().count(), MAX_UTF16);
        runtime.run(131, &source, MAX_UTF16 as u32).unwrap();
        runtime.store.set_fuel(1_000).unwrap();
        let error = runtime.highlight.call(&mut runtime.store, ()).unwrap_err();
        assert!(error.to_string().contains("fuel"));
        let fixtures: Vec<Value> =
            serde_json::from_str(include_str!("../data/highlights/parity.json")).unwrap();
        for fixture in fixtures {
            let language = runtime
                .languages
                .get(fixture["language"].as_str().unwrap())
                .copied()
                .unwrap_or(0);
            let text = fixture["text"].as_str().unwrap();
            let spans: Vec<_> = runtime.run(language, text, text.encode_utf16().count() as u32).unwrap()
                .into_iter().map(|span| json!({"location":span.location,"length":span.length,"light":span.light,"dark":span.dark})).collect();
            assert_eq!(json!(spans), fixture["spans"], "{}", fixture["name"]);
        }
    }

    #[test]
    fn concurrent_ffi_calls_share_no_history_handle() {
        let expected = request("rust", "let café = \"🦀\";\r\n").unwrap();
        let threads: Vec<_> = (0..4)
            .map(|_| {
                let expected = expected.clone();
                std::thread::spawn(move || {
                    for _ in 0..8 {
                        let input = CString::new(
                            json!({"language":"rust","text":"let café = \"🦀\";\r\n"}).to_string(),
                        )
                        .unwrap();
                        let response = ffi(Some(&input));
                        assert_eq!(response["ok"], true);
                        assert_eq!(response["result"], expected);
                    }
                })
            })
            .collect();
        for thread in threads {
            thread.join().unwrap();
        }
    }
}
