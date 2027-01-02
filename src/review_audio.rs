#[cfg(test)]
mod replay;
mod smart_turn;
use std::io::{self, Read, Write};
use webrtc_vad::{SampleRate, Vad, VadMode};

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn quiet_audio_ends_a_stuck_speech_prediction_and_allows_the_next_turn() {
        let mut turn = Turn::new(true);
        for _ in 0..2 {
            for _ in 0..7 {
                assert_eq!(turn.push_audio(&[2000; 320], true, false), None);
            }
            assert_eq!(
                turn.push_audio(&[2000; 320], true, false),
                Some(Edge::Start)
            );
            for _ in 0..184 {
                assert_eq!(turn.push_audio(&[8; 320], true, true), None);
            }
            assert_eq!(turn.push_audio(&[500; 320], true, true), None);
            for _ in 0..184 {
                assert_eq!(turn.push_audio(&[8; 320], true, true), None);
            }
            assert_eq!(turn.push_audio(&[8; 320], true, true), Some(Edge::End));
        }
    }

    #[test]
    fn thinking_pause_is_bounded_even_when_the_model_predicts_more() {
        let mut gate = Turn::new(true);
        for _ in 0..8 {
            gate.push(true, false);
        }
        for _ in 0..174 {
            assert_eq!(gate.push(false, true), None);
        }
        assert_eq!(gate.push(false, true), Some(Edge::End));
    }

    #[test]
    fn speech_must_persist_before_capture_starts() {
        for conversation in [false, true] {
            let mut gate = Turn::new(conversation);
            for frames in 1..8 {
                for _ in 0..frames {
                    assert_eq!(gate.push(true, false), None);
                }
                assert_eq!(gate.push(false, false), None);
                assert!(!gate.active);
            }
            for _ in 0..7 {
                assert_eq!(gate.push(true, false), None);
            }
            assert_eq!(gate.push(true, false), Some(Edge::Start));
        }
    }

    #[test]
    fn playback_can_soften_a_confirmed_onset_but_cannot_start_one() {
        let mut turn = Turn::new(true);
        for _ in 0..12 {
            assert_eq!(turn.push(turn.speech(0.92, true), false), None);
        }
        assert_eq!(turn.consecutive, 0);
        assert_eq!(turn.push(turn.speech(0.99, true), false), None);
        assert!(!turn.speech(0.75, false));
        assert!(!turn.speech(0.55, true));
        for _ in 0..6 {
            assert_eq!(turn.push(turn.speech(0.75, true), false), None);
        }
        assert_eq!(turn.push(turn.speech(0.75, true), false), Some(Edge::Start));
        assert!(turn.speech(0.55, false));
    }

    #[test]
    fn brief_noise_during_a_chat_pause_does_not_hold_the_turn_open() {
        let mut gate = Turn::new(true);
        assert_eq!(
            (0..8).filter_map(|_| gate.push(true, false)).last(),
            Some(Edge::Start)
        );
        for _ in 0..3 {
            for _ in 0..15 {
                assert_eq!(gate.push(false, false), None);
            }
            for _ in 0..4 {
                assert_eq!(gate.push(true, false), None);
            }
        }
        assert_eq!(
            (0..80).filter_map(|_| gate.push(false, false)).last(),
            Some(Edge::End)
        );
    }

    #[test]
    fn repeated_short_noise_counts_toward_the_chat_pause() {
        let mut gate = Turn::new(true);
        for _ in 0..8 {
            gate.push(true, false);
        }
        // Brief detector false positives must not turn 2.5 seconds into 20 seconds.
        let edges = (0..128)
            .filter_map(|frame| gate.push(frame % 8 != 7, false))
            .collect::<Vec<_>>();
        assert_eq!(edges, [Edge::End]);
        assert!(!gate.active);
    }

    #[test]
    fn short_noise_doesnt_interrupt_and_a_thinking_pause_stays_in_one_turn() {
        for (conversation, quiet) in [(false, 40), (true, 125)] {
            let mut gate = Turn::new(conversation);
            let mut advance = |frames, speech| {
                (0..frames)
                    .filter_map(|_| gate.push(speech, false))
                    .collect::<Vec<_>>()
            };
            assert!(advance(3, true).is_empty());
            assert!(advance(20, false).is_empty());
            assert_eq!(advance(10, true), [Edge::Start]);
            assert!(advance(quiet - 5, false).is_empty());
            assert!(advance(15, true).is_empty());
            assert!(advance(quiet - 1, false).is_empty());
            assert_eq!(advance(1, false), [Edge::End]);
            assert!(advance(100, false).is_empty());
            assert_eq!(advance(10, true), [Edge::Start]);
        }
    }
}

#[derive(Debug, PartialEq)]
enum Edge {
    Start,
    End,
}

struct Turn {
    active: bool,
    consecutive: usize,
    conversation: bool,
    speech_run: usize,
    low_energy: usize,
}

impl Turn {
    fn new(conversation: bool) -> Self {
        // 20 ms frames: allow 2.5 s to think in chat, 800 ms for review comments.
        Self {
            active: false,
            consecutive: 0,
            conversation,
            speech_run: 0,
            low_energy: 0,
        }
    }

    fn speech(&self, probability: f32, playback: bool) -> bool {
        // Echo cancellation can soften parts of an interruption. Still require
        // a high-confidence first estimate and the entire 160 ms speech run.
        probability
            >= if self.active {
                0.5
            } else if playback && self.consecutive > 0 {
                0.7
            } else {
                0.96
            }
    }

    fn push_audio(&mut self, samples: &[i16; 320], speech: bool, continuing: bool) -> Option<Edge> {
        // Bound a stuck speech prediction using actual 20 ms microphone frames.
        // Never advance this clock on an empty exchange or a network timeout.
        if self.conversation && self.active {
            let power: i64 = samples.iter().map(|&s| i64::from(s).pow(2)).sum();
            // -50 dBFS, matching the phone's quiet guard.
            self.low_energy = if power < 320 * 103 * 103 {
                self.low_energy + 1
            } else {
                0
            };
            // Allow for the VAD hangover after a 3.5 s thinking pause.
            if self.low_energy >= 185 {
                *self = Self::new(true);
                return Some(Edge::End);
            }
        } else {
            self.low_energy = 0;
        }
        self.push(speech, continuing)
    }

    fn push(&mut self, speech: bool, continuing: bool) -> Option<Edge> {
        // In chat, a short burst during a pause is not enough to resume speech.
        if self.conversation && self.active && speech {
            self.speech_run += 1;
            if self.speech_run < 8 {
                return None;
            }
        } else {
            // A rejected burst was part of the pause, not time to ignore.
            if self.conversation && self.active && self.speech_run < 8 {
                self.consecutive += self.speech_run;
            }
            self.speech_run = 0;
        }
        if speech == self.active {
            self.consecutive = 0;
        } else {
            self.consecutive += 1;
            let threshold = match (self.active, self.conversation) {
                (false, _) => 8,
                (true, true) if continuing => 175, // Two incomplete votes allow a longer thinking pause.
                (true, true) => 125,
                (true, false) => 40,
            };
            if self.consecutive >= threshold {
                self.consecutive = 0;
                self.active = speech;
                return Some(if speech { Edge::Start } else { Edge::End });
            }
        }
        None
    }
}

// Frames on stdout: little-endian u16 byte count, then that many PCM bytes.
// 2 bookmarks speech onset; in chat it also marks sustained speech during a turn.
// 0 confirms a turn; 1 ends it.
pub fn stream(
    mut input: impl Read,
    mut output: impl Write,
    duplex: bool,
    conversation: bool,
) -> io::Result<()> {
    let format = aec3::nodes::audio::AudioFormat::ten_ms(16000, 1);
    let mut echo = if duplex {
        Some(
            aec3::pipelines::linear::builder(format, format)
                .enable_gain_controller2(false)
                .build()
                .map_err(io::Error::other)?,
        )
    } else {
        None
    };
    // A headset supplies a silent reference. Running its quiet mic through
    // the echo suppressor can erase short answers before Silero hears them.
    let mut heard_render = !conversation;
    #[cfg(test)]
    if replay::policy() == Some(false) {
        heard_render = true;
    }
    let mut vad = Vad::new_with_rate_and_mode(SampleRate::Rate16kHz, VadMode::Aggressive);
    let mut chat_vad = conversation
        .then(silero_vad_crs::SileroVad::new)
        .transpose()
        .map_err(io::Error::other)?;
    let mut pending = Vec::new();
    let mut probability = 0.0;
    let mut turn = Turn::new(conversation);
    let mut smart = conversation
        .then(|| std::env::var_os("HEY_BOSS_TURN_RESOURCES"))
        .flatten()
        .map(|path| smart_turn::SmartTurn::new(path.into()));
    let mut elapsed_ms = 0_u64;
    let mut playback_until = 0;
    // Keep quiet opening words as well as the detector's confirmation delay.
    let history_frames = if conversation { 75 } else { 20 }; // 1.5 s / 400 ms
    let mut history = std::collections::VecDeque::with_capacity(history_frames);
    let mut frame = [0u8; 640];
    loop {
        let mut stereo = [0u8; 1280];
        match input.read_exact(if duplex {
            &mut stereo[..]
        } else {
            &mut frame[..]
        }) {
            Err(e) if e.kind() == io::ErrorKind::UnexpectedEof => return Ok(()),
            other => other?,
        }
        if let Some(echo) = &mut echo {
            for (pair, mono) in stereo.chunks_exact(640).zip(frame.chunks_exact_mut(320)) {
                let sample = |i| f32::from(i16::from_le_bytes([pair[i], pair[i + 1]])) / 32768.0;
                let render: [f32; 160] = std::array::from_fn(|i| sample(i * 4 + 2));
                let capture: [f32; 160] = std::array::from_fn(|i| sample(i * 4));
                heard_render |= render.iter().any(|&v| v != 0.0);
                if render.iter().any(|v| v.abs() > 0.01) {
                    playback_until = elapsed_ms + 300; // Include the acoustic echo tail.
                }
                if !heard_render {
                    for (dst, src) in mono.chunks_exact_mut(2).zip(pair.chunks_exact(4)) {
                        dst.copy_from_slice(&src[..2]);
                    }
                    continue;
                }
                let mut clean = [0.0; 160];
                echo.handle_render_frame(&render)
                    .map_err(io::Error::other)?;
                echo.process_capture_frame(&capture, &mut clean)
                    .map_err(io::Error::other)?;
                for (dst, value) in mono.chunks_exact_mut(2).zip(clean) {
                    dst.copy_from_slice(&((value * 32768.0).round() as i16).to_le_bytes());
                }
            }
        }
        let samples: [i16; 320] =
            std::array::from_fn(|i| i16::from_le_bytes([frame[i * 2], frame[i * 2 + 1]]));
        elapsed_ms += 20;
        let speech = if let Some(detector) = &mut chat_vad {
            // Silero scores 32 ms at a time; keep its last decision between windows.
            pending.extend(samples.iter().map(|&s| f32::from(s) / 32768.0));
            let n = detector.source_window_samples();
            if pending.len() >= n {
                probability = detector
                    .forward_chunk(&pending[..n])
                    .map_err(io::Error::other)?;
                pending.drain(..n);
            }
            turn.speech(probability, elapsed_ms <= playback_until)
        } else {
            vad.is_voice_segment(&samples).expect("20 ms frame")
        };
        // Reviews anchor the first frame. A conversation briefly lowers playback
        // on this marker, so require 80 ms of high-confidence near-end speech.
        if speech && !turn.active && turn.consecutive == if conversation { 3 } else { 0 } {
            output.write_all(&2u16.to_le_bytes())?;
            output.flush()?;
        }
        // A follow-up can begin during the previous chat turn's final pause.
        if conversation || !turn.active {
            if history.len() == history_frames {
                history.pop_front();
            }
            history.push_back(frame);
        }
        let mut edge = turn.push_audio(
            &samples,
            speech,
            smart
                .as_ref()
                .is_some_and(smart_turn::SmartTurn::continuing),
        );
        if let Some(model) = &mut smart {
            if edge == Some(Edge::Start) {
                model.clear();
                for prior in history.iter().take(history.len().saturating_sub(1)) {
                    model.buffer(std::array::from_fn(|i| {
                        i16::from_le_bytes([prior[2 * i], prior[2 * i + 1]])
                    }));
                }
            }
            if turn.active && model.push(samples, speech, turn.consecutive) {
                eprintln!(
                    "Smart Turn confirmed end after {}ms quiet",
                    turn.consecutive * 20
                );
                turn = Turn::new(true);
                edge = Some(Edge::End);
                history.clear(); // An early endpoint has less silence than the microphone preroll.
            }
        }
        #[cfg(test)]
        replay::frame(speech, edge.as_ref());
        match edge {
            Some(Edge::Start) => {
                if conversation {
                    eprintln!("speech confirmed at {elapsed_ms}ms score={probability:.3}");
                }
                output.write_all(&0u16.to_le_bytes())?;
                for prior in history.drain(..) {
                    output.write_all(&640u16.to_le_bytes())?;
                    output.write_all(&prior)?;
                }
            }
            Some(Edge::End) => {
                if conversation {
                    eprintln!("speech ended at {elapsed_ms}ms");
                }
                if let Some(detector) = &mut chat_vad {
                    detector.reset();
                    pending.clear();
                    probability = 0.0;
                }
                output.write_all(&1u16.to_le_bytes())?;
            }
            None if turn.active => {
                output.write_all(&640u16.to_le_bytes())?;
                output.write_all(&frame)?;
            }
            None => continue,
        }
        if turn.speech_run > 0 && turn.speech_run % 8 == 0 {
            output.write_all(&2u16.to_le_bytes())?;
        }
        output.flush()?;
    }
}
