// Private, opt-in replay. Keep recordings in Application Support and emit only timings.
use super::Edge;
use std::{
    cell::{Cell, RefCell},
    fs,
    path::Path,
    process::Command,
};

thread_local! {
    static POLICY: Cell<Option<bool>> = const { Cell::new(None) };
    static FRAMES: RefCell<Vec<(bool, bool, bool)>> = const { RefCell::new(Vec::new()) };
}

pub(super) fn policy() -> Option<bool> {
    POLICY.get()
}

pub(super) fn frame(speech: bool, edge: Option<&Edge>) {
    if policy().is_some() {
        FRAMES.with_borrow_mut(|v| {
            v.push((speech, edge == Some(&Edge::Start), edge == Some(&Edge::End)))
        });
    }
}

fn run(pcm: &[u8], candidate: bool, overlaps: &mut usize) -> Vec<(usize, usize)> {
    POLICY.set(Some(candidate));
    super::stream(pcm, std::io::sink(), true, true).unwrap();
    POLICY.set(None);
    let mut last = 0;
    FRAMES
        .take()
        .into_iter()
        .enumerate()
        .filter_map(|(i, (speech, start, end))| {
            // A voice start during audible output is a potential interruption.
            // The render track alone cannot tell assent from a correction.
            if start
                && pcm[i.saturating_sub(8) * 1280..(i + 1) * 1280]
                    .chunks_exact(4)
                    .any(|f| i16::from_le_bytes([f[2], f[3]]).unsigned_abs() > 327)
            {
                *overlaps += 1;
            }
            if speech {
                last = i;
            }
            end.then_some((last, i))
        })
        .collect()
}

#[derive(Default)]
struct Stats {
    frames: usize,
    old_overlaps: usize,
    new_overlaps: usize,
    matched: usize,
    faster: usize,
    slower: usize,
    added: usize,
    missing: usize,
    saved: i64,
}

impl Stats {
    fn compare(&mut self, pcm: &[u8]) {
        if pcm.is_empty() {
            return;
        }
        self.frames += pcm.len() / 1280;
        let old = run(pcm, false, &mut self.old_overlaps);
        let new = run(pcm, true, &mut self.new_overlaps);
        self.compare_ends(&old, &new);
    }

    fn compare_ends(&mut self, old: &[(usize, usize)], new: &[(usize, usize)]) {
        let mut previous = old.iter().peekable();
        for &(start, end) in new {
            // Match only overlapping silence intervals, one to one. An extra
            // endpoint inside an old turn is a possible cut, not a speed win.
            while previous.next_if(|(_, stop)| *stop < start).is_some() {
                self.missing += 1;
            }
            if let Some((_, stop)) = previous.next_if(|(from, _)| *from <= end) {
                self.matched += 1;
                self.faster += usize::from(*stop > end);
                self.slower += usize::from(*stop < end);
                self.saved += (*stop as i64 - end as i64) * 20;
            } else {
                self.added += 1;
            }
        }
        self.missing += previous.count();
    }
}

#[test]
#[ignore = "requires private Mac recordings and installed Smart Turn resources"]
fn voice_replay() {
    let root = Path::new(&std::env::var_os("HOME").unwrap())
        .join("Library/Application Support/Hey Boss/Conversation/Recordings");
    assert!(std::env::var_os("HEY_BOSS_TURN_RESOURCES").is_some());
    let mut stats = Stats::default();
    let mut segments = 0;
    let mut chats = 0;
    for dir in fs::read_dir(root)
        .unwrap()
        .flatten()
        .filter(|d| d.path().is_dir())
    {
        let mut files: Vec<_> = fs::read_dir(dir.path())
            .unwrap()
            .flatten()
            .filter_map(|entry| {
                let path = entry.path();
                if path.extension()? != "wav" {
                    return None;
                }
                Some((path.file_stem()?.to_str()?.parse::<u64>().ok()?, path))
            })
            .collect();
        if files.is_empty() {
            continue;
        }
        chats += 1;
        files.sort();
        let mut pcm = Vec::new();
        let mut expected = 0;
        for (stamp, path) in files {
            if stamp.abs_diff(expected) > 1000 {
                stats.compare(&pcm);
                pcm.clear();
            }
            let data = Command::new("ffmpeg")
                .args(["-nostdin", "-v", "error", "-i"])
                .arg(path)
                .args(["-ar", "16000", "-ac", "2", "-f", "s16le", "-"])
                .output()
                .unwrap();
            assert!(
                data.status.success() && !data.stdout.is_empty(),
                "unreadable recording"
            );
            expected = stamp + data.stdout.len() as u64 / 64;
            pcm.extend(data.stdout);
            segments += 1;
        }
        stats.compare(&pcm);
    }
    assert!(stats.matched > 0, "no comparable endpoints");
    println!(
        "{chats} chats, {segments} segments, {} seconds, {} matched, {} faster, {} slower, {} ms net saved, {} extra endpoints, {} missing endpoints, playback overlaps {} -> {}",
        stats.frames / 50,
        stats.matched,
        stats.faster,
        stats.slower,
        stats.saved,
        stats.added,
        stats.missing,
        stats.old_overlaps,
        stats.new_overlaps
    );
}

#[test]
fn extra_cuts_do_not_count_as_faster_replies() {
    let mut stats = Stats::default();
    stats.compare_ends(
        &[(100, 180), (300, 380), (500, 580)],
        &[(10, 70), (100, 160), (500, 625)],
    );
    assert_eq!((stats.matched, stats.added, stats.missing), (2, 1, 1));
    assert_eq!((stats.faster, stats.slower, stats.saved), (1, 1, -500));
}

// Synthetic speech exercises the same Silero, Smart Turn and duplex PCM path as phones/desktops.
#[test]
#[ignore = "requires macOS say, ffmpeg and HEY_BOSS_TURN_RESOURCES"]
fn synthetic_turn_boundaries() {
    assert!(std::env::var_os("HEY_BOSS_TURN_RESOURCES").is_some());
    let folder = tempfile::tempdir_in(".").unwrap();
    for (name, first, pause_ms, second, maximum_quiet) in [
        ("short thinking", "So", 2800, "What is an AWS region?", 1600),
        (
            "unfinished phrase",
            "I was wondering if we could",
            2800,
            "move the meeting to Friday.",
            1600,
        ),
        (
            "long thinking",
            "I want you to look through the notes and then",
            1800,
            "tell me what changed.",
            2500,
        ),
        ("question", "What is an AWS region?", 0, "", 1600),
        (
            "decisive finish",
            "Please explain how the new deployment process protects our users from downtime.",
            0,
            "",
            1200,
        ),
        ("short answer", "Yes.", 0, "", 1500),
        ("abandoned opener", "So", 0, "", 3500),
    ] {
        let mut mono = vec![0; 16000];
        for (index, phrase) in [first, second]
            .into_iter()
            .enumerate()
            .filter(|(_, text)| !text.is_empty())
        {
            if index == 1 {
                mono.resize(mono.len() + pause_ms * 32, 0);
            }
            let audio = folder.path().join("speech.aiff");
            assert!(
                Command::new("say")
                    .args(["-v", "Samantha", "-o"])
                    .arg(&audio)
                    .arg(phrase)
                    .status()
                    .unwrap()
                    .success()
            );
            let output = Command::new("ffmpeg")
                .args(["-nostdin", "-v", "error", "-i"])
                .arg(&audio)
                .args(["-ar", "16000", "-ac", "1", "-f", "s16le", "-"])
                .output()
                .unwrap();
            assert!(output.status.success() && !output.stdout.is_empty());
            mono.extend(output.stdout);
        }
        mono.resize(mono.len() + 128000, 0);
        let duplex: Vec<_> = mono
            .chunks_exact(2)
            .flat_map(|pair| [pair[0], pair[1], 0, 0])
            .collect();
        let ends = run(&duplex, true, &mut 0);
        assert_eq!(
            ends.len(),
            1,
            "{name}: thinking pauses must stay in one turn"
        );
        let quiet_ms = (ends[0].1 - ends[0].0) * 20;
        println!("{name}: one turn, {quiet_ms} ms final quiet");
        assert!(
            quiet_ms <= maximum_quiet,
            "{name}: ending was delayed by {quiet_ms} ms"
        );
        if name == "abandoned opener" {
            assert_eq!(quiet_ms, 3500);
        }
    }
}
