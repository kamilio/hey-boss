# hey-model

Local classification with open-weight Qwen3.5-0.8B, quantized to Q4_K_M. The HTTP
server and installer are Rust; inference uses llama.cpp through Rust bindings.
It runs on CPU with four threads and a 2,048-token context. Weights are 533 MB.
On an M5 Pro, short requests used roughly 700 MB RSS and took about three seconds.
Memory and latency depend on the input and machine.

```sh
cargo install --path packages/hey-model --locked
hey-model install
hey-model serve
```

`install` downloads a pinned [GGUF](https://huggingface.co/unsloth/Qwen3.5-0.8B-GGUF),
verifies SHA-256 and keeps it in `~/.hey-boss/models/qwen3.5-0.8b/`. Startup verifies
it again. [Qwen3.5-0.8B](https://huggingface.co/Qwen/Qwen3.5-0.8B) is Apache-2.0 licensed.

`GET http://127.0.0.1:4819/health` reports the loaded model. `POST /v1/classify`
accepts `prompt`, `input`, and 2–8 distinct single-token `labels`. It returns
`model`, the highest-scoring `label`, input `tokens`, and `elapsed_ms`.
The prompt defines the labels. The model gets up to 256 reasoning tokens before
label scoring. Reasoning is neither returned nor saved. Inputs are limited to
1,536 tokens, leaving room for inference. There is no rule-based fallback.

The service binds only to loopback, rejects browser-origin requests, bounds request
size, and returns 429 while busy. It does not save inputs. `--port` changes the
listening port. Accuracy depends on the prompt and must be evaluated for the task.

Verify the installed model and API guards:

```sh
cargo test --release -p hey-model -- --ignored
```
