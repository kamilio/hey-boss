// Pipecat Smart Turn v3.2: classify a pause, never run inference on the PCM reader.
use ort::{session::Session, value::Tensor};
use rustfft::{FftPlanner, num_complex::Complex32};
use std::{
    collections::VecDeque,
    path::PathBuf,
    sync::mpsc::{self, Receiver, SyncSender},
    thread,
};

pub(super) struct SmartTurn {
    frames: VecDeque<[i16; 320]>,
    jobs: SyncSender<(u64, Vec<f32>)>,
    scores: Receiver<(u64, f32)>,
    generation: u64,
    checks: usize,
    voiced_frames: usize,
    first: Option<f32>,
    second: Option<f32>,
}

impl SmartTurn {
    pub(super) fn new(resources: PathBuf) -> Self {
        let (jobs, rx) = mpsc::sync_channel::<(u64, Vec<f32>)>(1);
        let (tx, scores) = mpsc::channel();
        thread::spawn(move || -> Option<()> {
            // Speech onset wakes this worker before the first pause.
            let mut job = rx.recv().ok()?;
            let loading = std::time::Instant::now();
            let session = || -> Result<Session, Box<dyn std::error::Error>> {
                ort::init_from(resources.join("../Frameworks/libonnxruntime.dylib"))?.commit();
                Ok(Session::builder()?
                    .with_intra_threads(1)?
                    .with_inter_threads(1)?
                    .commit_from_file(resources.join("smart-turn.onnx"))?)
            };
            let mut session = match session() {
                Ok(s) => s,
                Err(e) => {
                    eprintln!("Smart Turn unavailable; using silence: {e}");
                    return None;
                }
            };
            eprintln!("Smart Turn ready in {}ms", loading.elapsed().as_millis());
            loop {
                let (generation, samples) = job;
                if samples.is_empty() {
                    job = rx.recv().ok()?;
                    continue;
                }
                let score =
                    Tensor::from_array(([1usize, 80, 800], features(&samples))).and_then(|x| {
                        Ok(session.run(ort::inputs![x])?[0]
                            .try_extract_tensor::<f32>()?
                            .1[0])
                    });
                match score {
                    Ok(p) => tx.send((generation, p)).ok()?,
                    Err(e) => {
                        eprintln!("Smart Turn inference failed; using silence: {e}");
                        return None;
                    }
                }
                job = rx.recv().ok()?;
            }
        });
        Self {
            frames: VecDeque::with_capacity(400),
            jobs,
            scores,
            generation: 0,
            checks: 0,
            voiced_frames: 0,
            first: None,
            second: None,
        }
    }
    pub(super) fn clear(&mut self) {
        self.frames.clear();
        self.voiced_frames = 0;
        self.first = None;
        self.second = None;
        self.generation += 1;
        self.checks = 0;
        // An empty job warms the model without treating loading as a prediction.
        let _ = self.jobs.try_send((self.generation, Vec::new()));
    }
    pub(super) fn buffer(&mut self, frame: [i16; 320]) {
        if self.frames.len() == 400 {
            self.frames.pop_front();
        }
        self.frames.push_back(frame);
    }
    pub(super) fn continuing(&self) -> bool {
        // A short answer can sound tentative. Extend short openers only when
        // both votes strongly reject completion; longer phrases use the model's midpoint.
        let threshold = if self.voiced_frames < 45 { 0.10 } else { 0.50 };
        self.first.is_some_and(|p| p < threshold) && self.second.is_some_and(|p| p < threshold)
    }
    pub(super) fn push(&mut self, frame: [i16; 320], speech: bool, quiet: usize) -> bool {
        #[cfg(test)]
        let replay = super::replay::policy();
        #[cfg(not(test))]
        let replay: Option<bool> = None;
        let old_policy = replay == Some(false);
        let mut queued = false;
        self.buffer(frame);
        if speech && quiet == 0 {
            self.voiced_frames += 1;
            self.first = None;
            self.second = None;
            self.generation += 1;
            self.checks = 0;
        } else if !speech
            && self.voiced_frames >= if old_policy { 45 } else { 8 }
            && self.checks < if old_policy { 1 } else { 2 }
            && (self.checks == 0 || self.first.is_some())
            && quiet >= 20 + self.checks * 20
        {
            // Recheck every pause at 400 and 800 ms, including uncertain scores
            // and short openers. Require stronger evidence for short answers.
            let audio = self
                .frames
                .iter()
                .flatten()
                .map(|s| f32::from(*s) / 32768.)
                .collect();
            match self.jobs.try_send((self.generation, audio)) {
                Ok(()) => {
                    self.checks += 1;
                    queued = true;
                }
                Err(_) if replay.is_some() => panic!("Smart Turn replay worker unavailable"),
                Err(mpsc::TrySendError::Disconnected(_)) => self.checks = 2,
                Err(mpsc::TrySendError::Full(_)) => {}
            }
        }
        let replay_score = (queued && replay.is_some()).then(|| {
            self.scores
                .recv()
                .expect("Smart Turn replay inference failed")
        });
        for (generation, score) in replay_score.into_iter().chain(self.scores.try_iter()) {
            if generation == self.generation && score.is_finite() {
                if self.first.is_none() {
                    self.first = Some(score);
                } else {
                    self.second = Some(score);
                }
                eprintln!("Smart Turn pause={}ms score={score:.4}", quiet * 20);
            }
        }
        if speech {
            return false;
        }
        if old_policy {
            let fast = self.voiced_frames >= 125 && self.second.is_some_and(|p| p >= 0.95);
            return self.voiced_frames >= 45
                && self.first.is_some_and(|p| p >= 0.95)
                && !self.second.is_some_and(|p| p < 0.90)
                && quiet >= if fast { 60 } else { 80 };
        }
        // Single words often score low even when complete. Give them 1.5 s
        // unless both checks strongly predict an unfinished opener.
        if self.voiced_frames < 45 && quiet >= 75 && self.second.is_some() && !self.continuing() {
            return true;
        }
        // Short answers need stronger evidence to finish earlier.
        let (threshold, delay) = if self.voiced_frames < 45 {
            (0.98, 55)
        } else {
            (0.90, 45)
        };
        quiet >= delay
            && self.first.is_some_and(|p| p >= threshold)
            && self.second.is_some_and(|p| p >= threshold)
    }
}

// Match the upstream Whisper frontend: left pad to 8 seconds, normalize, then
// a centered 400-sample periodic Hann transform and 80 Slaney mel bands.
fn features(audio: &[f32]) -> Vec<f32> {
    const N: usize = 128000;
    let mut x = vec![0.; N];
    let n = N.min(audio.len());
    x[N - n..].copy_from_slice(&audio[audio.len() - n..]);
    let mean = x.iter().map(|&v| v as f64).sum::<f64>() / N as f64;
    let scale =
        (x.iter().map(|&v| (v as f64 - mean).powi(2)).sum::<f64>() / N as f64 + 1e-7).sqrt();
    x.iter_mut()
        .for_each(|v| *v = ((*v as f64 - mean) / scale) as f32);
    let step = 6.4_f64.ln() / 27.;
    let mel_max = 15. + 8_f64.ln() / step;
    let hz: Vec<_> = (0..82)
        .map(|i| {
            let m = mel_max * i as f64 / 81.;
            if m < 15. {
                m * 200. / 3.
            } else {
                1000. * ((m - 15.) * step).exp()
            }
        })
        .collect();
    let bands: Vec<Vec<_>> = (0..80)
        .map(|b| {
            (0..201)
                .filter_map(|k| {
                    let f = k as f64 * 40.;
                    let w = ((f - hz[b]) / (hz[b + 1] - hz[b]))
                        .min((hz[b + 2] - f) / (hz[b + 2] - hz[b + 1]));
                    (w > 0.).then_some((k, (w * 2. / (hz[b + 2] - hz[b])) as f32))
                })
                .collect()
        })
        .collect();
    let window: Vec<_> = (0..400)
        .map(|i| 0.5 - 0.5 * (std::f32::consts::TAU * i as f32 / 400.).cos())
        .collect();
    let fft = FftPlanner::<f32>::new().plan_fft_forward(400);
    let mut buf = vec![Complex32::default(); 400];
    let mut scratch = vec![Complex32::default(); fft.get_inplace_scratch_len()];
    let mut out = vec![0.; 80 * 800];
    let mut peak = f32::NEG_INFINITY;
    for t in 0..800 {
        for i in 0..400 {
            let j = (t as isize * 160 + i as isize - 200).unsigned_abs();
            buf[i] = Complex32::new(x[if j < N { j } else { 2 * N - 2 - j }] * window[i], 0.);
        }
        fft.process_with_scratch(&mut buf, &mut scratch);
        let power: [f32; 201] = std::array::from_fn(|k| buf[k].norm_sqr());
        for (b, weights) in bands.iter().enumerate() {
            let v = weights
                .iter()
                .map(|&(k, w)| w * power[k])
                .sum::<f32>()
                .max(1e-10)
                .log10();
            out[b * 800 + t] = v;
            peak = peak.max(v);
        }
    }
    out.iter_mut()
        .for_each(|v| *v = (v.max(peak - 8.) + 4.) / 4.);
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    fn detector() -> (
        SmartTurn,
        Receiver<(u64, Vec<f32>)>,
        mpsc::Sender<(u64, f32)>,
    ) {
        let (jobs, requests) = mpsc::sync_channel(1);
        let (results, scores) = mpsc::channel();
        (
            SmartTurn {
                frames: VecDeque::new(),
                jobs,
                scores,
                generation: 0,
                checks: 0,
                voiced_frames: 0,
                first: None,
                second: None,
            },
            requests,
            results,
        )
    }

    #[test]
    fn speech_start_warms_the_model_before_the_first_pause() {
        let (mut detector, requests, _) = detector();
        detector.clear();
        let (_, samples) = requests.try_recv().expect("warm the model at speech onset");
        assert!(samples.is_empty());
        assert_eq!(detector.checks, 0, "warming is not a completion prediction");
    }

    #[test]
    fn rejected_noise_does_not_discard_an_unfinished_thought() {
        let (mut detector, requests, results) = detector();
        for _ in 0..100 {
            detector.push([0; 320], true, 0);
        }
        for quiet in 1..=50 {
            assert!(!detector.push([0; 320], false, quiet));
            if let Ok((generation, _)) = requests.try_recv() {
                results.send((generation, 0.01)).unwrap();
            }
        }
        assert!(detector.continuing());
        for _ in 0..7 {
            assert!(!detector.push([0; 320], true, 50));
        }
        assert!(
            detector.continuing(),
            "a rejected burst must not shorten the thinking pause"
        );
        assert!(!detector.push([0; 320], false, 58));
        assert!(detector.continuing());
        detector.push([0; 320], true, 0);
        assert!(
            !detector.continuing(),
            "confirmed resumed speech invalidates the old prediction"
        );
    }

    #[test]
    fn stable_confidence_shortens_only_complete_pauses() {
        for (voiced, first, second, endpoint) in [
            (125, 0.999, 0.995, Some(45)),
            (124, 0.99, 0.99, Some(45)),
            (125, 0.96, 0.98, Some(45)),
            (125, 0.98, 0.94, Some(45)),
            (100, 0.9200, 0.9381, Some(45)),
            (20, 0.9880, 0.9889, Some(55)),
            (20, 0.92, 0.99, Some(75)),
            (20, 0.0366, 0.1829, Some(75)),
            (20, 0.0081, 0.0214, None),
            (125, 0.999, 0.80, None),
            (125, 0.80, 0.999, None),
        ] {
            let (mut detector, requests, results) = detector();
            for _ in 0..voiced {
                assert!(!detector.push([0; 320], true, 0));
            }
            for quiet in 1..125 {
                let ended = detector.push([0; 320], false, quiet);
                if let Ok((generation, _)) = requests.try_recv() {
                    results
                        .send((generation, if quiet == 20 { first } else { second }))
                        .unwrap();
                }
                assert_eq!(
                    ended,
                    endpoint.is_some_and(|end| quiet >= end),
                    "quiet={quiet}, scores={first}/{second}"
                );
            }
        }
    }

    #[test]
    fn two_incomplete_votes_protect_a_long_pause_until_speech_resumes() {
        let (mut detector, requests, results) = detector();
        for _ in 0..100 {
            detector.push([0; 320], true, 0);
        }
        for quiet in 1..=125 {
            assert!(!detector.push([0; 320], false, quiet));
            if let Ok((generation, _)) = requests.try_recv() {
                results.send((generation, 0.05)).unwrap();
            }
            assert_eq!(detector.continuing(), quiet > 40);
        }
        detector.push([0; 320], true, 0);
        assert!(!detector.continuing());
    }

    #[test]
    fn short_openers_need_two_strong_votes_to_finish_before_the_fallback() {
        let (mut detector, requests, results) = detector();
        for _ in 0..44 {
            detector.push([0; 320], true, 0);
        }
        for quiet in 1..=75 {
            assert_eq!(detector.push([0; 320], false, quiet), quiet == 75);
            if let Ok((generation, _)) = requests.try_recv() {
                results.send((generation, 0.95)).unwrap();
            }
        }
        assert_eq!(detector.checks, 2);
        assert!(!detector.continuing());
    }

    #[test]
    fn uncertain_phrases_get_a_second_vote_without_delaying_short_answers() {
        for (voiced, first, second, continuing) in [
            (8, 0.01, 0.02, true),
            (8, 0.26, 0.46, false),
            (100, 0.33, 0.46, true),
            (100, 0.33, 0.8, false),
        ] {
            let (mut detector, requests, results) = detector();
            for _ in 0..voiced {
                detector.push([0; 320], true, 0);
            }
            for quiet in 1..=125 {
                assert_eq!(
                    detector.push([0; 320], false, quiet),
                    voiced == 8 && !continuing && quiet >= 75
                );
                if let Ok((generation, _)) = requests.try_recv() {
                    results
                        .send((generation, if quiet == 20 { first } else { second }))
                        .unwrap();
                }
            }
            assert_eq!(detector.checks, 2);
            assert_eq!(detector.continuing(), continuing);
        }
    }

    #[test]
    fn a_pause_score_cannot_end_resumed_speech_or_the_next_turn() {
        let (mut detector, requests, results) = detector();
        for _ in 0..45 {
            detector.push([0; 320], true, 0);
        }
        for quiet in 1..=20 {
            detector.push([0; 320], false, quiet);
        }
        let (old, _) = requests.try_recv().unwrap();
        assert!(!detector.push([0; 320], true, 0));
        results.send((old, 1.)).unwrap();
        for quiet in 1..125 {
            assert!(!detector.push([0; 320], false, quiet));
            if let Ok((generation, _)) = requests.try_recv() {
                assert_ne!(generation, old);
            }
        }
        detector.clear();
        results.send((old, 1.)).unwrap();
        assert!(!detector.push([0; 320], false, 80));
    }

    #[test]
    fn a_busy_worker_retries_and_one_score_never_ends_a_turn() {
        let (mut detector, requests, results) = detector();
        detector.jobs.try_send((0, vec![])).unwrap();
        for _ in 0..45 {
            detector.push([0; 320], true, 0);
        }
        for quiet in 1..=20 {
            assert!(!detector.push([0; 320], false, quiet));
        }
        assert_eq!(detector.checks, 0);
        requests.try_recv().unwrap();
        assert!(!detector.push([0; 320], false, 21));
        let (generation, _) = requests.try_recv().unwrap();
        results.send((generation, 1.)).unwrap();
        for quiet in 22..80 {
            assert!(!detector.push([0; 320], false, quiet));
        }
        assert!(!detector.push([0; 320], false, 80));
        let (generation, _) = requests.try_recv().unwrap();
        results.send((generation, 0.99)).unwrap();
        assert!(detector.push([0; 320], false, 81));
    }
    #[test]
    fn unavailable_or_invalid_scores_leave_silence_in_charge() {
        let (mut detector, requests, results) = detector();
        for _ in 0..100 {
            detector.push([0; 320], true, 0);
        }
        for quiet in 1..=20 {
            assert!(!detector.push([0; 320], false, quiet));
        }
        let (generation, _) = requests.try_recv().unwrap();
        for score in [f32::NAN, f32::INFINITY] {
            results.send((generation, score)).unwrap();
        }
        drop(requests);
        drop(results);
        for quiet in 21..=175 {
            assert!(!detector.push([0; 320], false, quiet));
            assert!(!detector.continuing());
        }
    }
}
