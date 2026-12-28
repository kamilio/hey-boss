The separately downloaded [OpenPronounce English phone model](https://huggingface.co/OpenPronounce/wav2vec2-base-phones-en/tree/2e12ec2f203c8bf6019647add921482fa593da21) and vocabulary are AGPL-3.0-or-later (MODEL-LICENSE). The original model weights, ONNX export, provenance, training details and limitations are available there. This CLI uses the phone and experimental character heads; it does not implement OpenPronounce's trained word classifier, calibrated scores or prosody assessment.

[CMU Pronouncing Dictionary](https://github.com/cmusphinx/cmudict/tree/74790861f652b15e4ac49015a90074ad62a27690) is BSD licensed (CMUDICT-LICENSE). Its American-English dictionary supplies candidate reference pronunciations.

[ONNX Runtime](https://github.com/microsoft/onnxruntime) is MIT licensed; the installer reuses the runtime distributed with Hey Boss. Rust dependencies retain their respective Cargo package licenses.

[Pocket TTS Cosette voice weights](https://huggingface.co/kyutai/pocket-tts-without-voice-cloning/tree/0fc18535ef60b43603130f82832a2b6dbbe6b04b) are by Kyutai, licensed CC BY 4.0 (POCKET-TTS-LICENSE). The unmodified embedding uses the local Pocket TTS runtime and English model installed by Hey Talk.
