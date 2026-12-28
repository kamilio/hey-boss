# Hey Pronounce

Local pronunciation observations for Hey Conversation. Install with `packages/hey-pronounce/install.sh` on the Mac running the conversation daemon.

```text
record → speech-to-text → saved WAV + transcript → one background analysis
                ↑                                  │
                └──── new speech suspends analysis ─┘
```

`hey-pronounce latest`, `list --limit 20`, and `show ID` return JSON with the recording ID, absolute WAV path, transcript and saved feedback. `analyze [ID|path]` uses the saved transcript when available; otherwise it infers words locally. `analyze [ID|path] --reference 'The words I read'` compares against known text. Explicit-reference analyses return JSON without replacing the automatic feedback. External files must be mono 16 kHz 16-bit PCM WAV, at most two minutes (`afconvert -f WAVE -d LEI16@16000 -c 1 input output.wav`).

The int8 OpenPronounce English model runs with one CPU thread and six-second chunks with context. It detects IPA phones; CMUdict supplies American-English reference phones. Differences are review candidates with timestamps and model probabilities, **not calibrated pronunciation grades**. Dictionary variants, reductions and recognition/alignment errors can cause false positives. Unrecognized dictionary words are marked unknown. No-reference analysis is less reliable, especially the model's experimental character transcript; supply known text for reading practice. Stress, rhythm and intonation are not assessed.

`config --accent en-US --voice Samantha` sets the shared demonstration voice. Only American English is currently supported. `voices` lists installed choices; `speak 'The words I read'` demonstrates them. In assistant replies, `<pronounce>The words I read.</pronounce>` uses the configured Pocket Cosette neural voice (distinct from normal narration), including on the phone; the configured system voice is its fallback. The native Markdown parser distinguishes tags from code and escaped examples; the web renderer sanitizes HTML normally. Tags contain plain text or inline Markdown; settings live in the CLI, not tag attributes.

The most recent 500 utterances are retained globally in `~/Library/Application Support/Hey Pronounce/Recordings/CHAT/`. Each has a WAV, metadata JSON and (after analysis) feedback JSON. Chat deletion removes its clips. This archive is separate from the rolling stereo diagnostics. Failed/cancelled transcription can still be analyzed from audio. Restarting the app preserves files; use `analyze ID` to retry a failed or interrupted analysis. Audio and transcripts stay local. Model assets and shared settings live one directory above the recordings.

The standalone CLI uses Rust and the existing ONNX Runtime, with no Python, Torch or persistent inference service. See [third-party notices](THIRD_PARTY.md) for model and dictionary provenance and licenses.

`feedback --sync --limit 5` completes missing analysis or waits for the automatic worker, then returns concise recent results without raw phones. Conversation agents use the single `pronunciation_feedback` tool; it requires no skill reads, shell polling, or extra demonstration calls. Conversation agents inherit `HEY_PRONOUNCE_CHAT_ID`, so `latest`, `list`, `show`, `feedback` and recording-ID analysis automatically select only their chat. The shell tool returns feedback into that same conversation. Manual shells see all chats; `--chat UUID` selects one explicitly. An explicit audio file path can still be analyzed directly.

Analysis of a saved recording is cached. Reference-text comparisons reuse its detected phones, and a per-recording file lock prevents simultaneous automatic/manual inference. `feedback` and `latest` distinguish pending/unavailable results from recorded errors; `analyze ID` retries failures. Model probabilities describe token likelihood, not the probability that the speaker made a mistake. American variants and compound phone tokens are normalized for comparison; the original model tokens remain in `phones`.
