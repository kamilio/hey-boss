#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
root="$HOME/Library/Application Support/Hey Pronounce"
mkdir -p "$root" "$HOME/.local/bin"
chmod 700 "$root"
model_revision=2e12ec2f203c8bf6019647add921482fa593da21
fetch() {
  local name="$1" checksum="$2" url="$3"
  if ! printf '%s  %s\n' "$checksum" "$root/$name" | shasum -a 256 -c - >/dev/null 2>&1; then
    curl -fL --retry 2 "$url" -o "$root/$name.download"
    printf '%s  %s\n' "$checksum" "$root/$name.download" | shasum -a 256 -c -
    mv "$root/$name.download" "$root/$name"
  fi
}
fetch model_int8.onnx 52103da71501481a503681ac90c6d6fcf01e08bfeeb14d155998cbf7dc6ea811 "https://huggingface.co/OpenPronounce/wav2vec2-base-phones-en/resolve/$model_revision/onnx/model_int8.onnx"
fetch vocab.json d732ab2456c0c017930001dc9af0b41b3b93d25b2eb9740bf9d925508d7d87d0 "https://huggingface.co/OpenPronounce/wav2vec2-base-phones-en/resolve/$model_revision/vocab.json"
fetch cmudict.dict 81917843c7f44ce2b094ac63873c2c7a4cf802040792c455ba3ca406891c3d22 'https://raw.githubusercontent.com/cmusphinx/cmudict/74790861f652b15e4ac49015a90074ad62a27690/cmudict.dict'
# Reuse the runtime already shipped with Hey Boss; no Python, Torch, or service.
runtime='/opt/homebrew/opt/hey-boss/libexec/Hey Boss.app/Contents/Frameworks/libonnxruntime.dylib'
if [ ! -f "$runtime" ]; then
  printf 'Install Hey Boss first: its ONNX Runtime is required.\n' >&2
  exit 1
fi
cp "$runtime" "$root/libonnxruntime.dylib"
cp THIRD_PARTY.md "$root/THIRD_PARTY.md"
cp licenses/* "$root/"
cargo build --release --locked
binary=$(cargo metadata --no-deps --format-version 1 | ruby -rjson -e 'puts JSON.parse(STDIN.read)["target_directory"]')
install -m 755 "$binary/release/hey-pronounce" "$HOME/.local/bin/hey-pronounce.new"
mv "$HOME/.local/bin/hey-pronounce.new" "$HOME/.local/bin/hey-pronounce"
printf 'Installed %s\n' "$HOME/.local/bin/hey-pronounce"

skill="$HOME/.agents/skills/pronounce"
mkdir -p "$skill/agents" "$skill/references"
cp ../../skills/pronounce/SKILL.md "$skill/"
cp ../../skills/pronounce/agents/openai.yaml "$skill/agents/"
cp ../../skills/pronounce/references/rolling-feedback.md "$skill/references/"
printf 'Installed %s\n' "$skill"
