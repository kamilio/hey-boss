# Third-party components

- Recording-pill geometry and listening icon adapted from
  [OpenWhispr](https://github.com/OpenWhispr/openwhispr), MIT, copyright 2024 OpenWhispr Team.
  Swift implementation replaces its web renderer. License: `Licenses/OpenWhispr.txt`.
- [Orukeet native runtime v0.1.1](https://github.com/Oruk-AI/orukeet/releases/tag/v0.1.1),
  NVIDIA NeMo-Speech.cpp, Apache-2.0, with GGML (MIT) and SentencePiece (Apache-2.0).
  The C ABI header is vendored unchanged. The checksummed upstream Metal SDK is
  bundled by `build.sh`, including its complete licenses and notices under
  `Resources/Licenses/OrukeetRuntime/`.
- [Orukeet v0.1.0](https://huggingface.co/oruk/orukeet), Oruk AI's multilingual
  Parakeet fine-tune. Unmodified Q8 GGUF weights are downloaded separately under
  CC BY-SA 4.0. `prepare-model.sh` preserves and verifies `LICENSE-WEIGHTS` and
  `NOTICE.md` alongside the model, including the upstream NVIDIA attribution.
  The model is not part of the source repository or app bundle.
- [Pocket TTS](https://github.com/kyutai-labs/pocket-tts), Kyutai Labs, MIT.
  The official v4.0.1 release supplies the Rust 3.3.0 executable, bundled by
  `build.sh`. License: `Licenses/PocketTTS.txt`.
  The unmodified English 18M 2026-10 weights and Mary preset are downloaded by
  `prepare-speech.sh` from [Kyutai](https://huggingface.co/kyutai/pocket-tts-without-voice-cloning)
  under [CC BY 4.0](https://creativecommons.org/licenses/by/4.0/).
  Mary is based on VCTK speaker p333. No weights are included in the app bundle.
