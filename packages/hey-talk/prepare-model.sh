#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
destination="$HOME/Library/Application Support/hey-talk/models/orukeet-v0.1.0"
mkdir -p "$destination"
revision=555136b50265a132d4cea0d35560c26fc4f657ab
while read -r checksum name; do
  target="$destination/$name"
  if printf '%s  %s\n' "$checksum" "$target" | shasum -a 256 -c - >/dev/null 2>&1; then continue; fi
  case "$name" in
    LICENSE-WEIGHTS) cp Licenses/Orukeet-Weights.txt "$target.download" ;;
    NOTICE.md) cp Licenses/Orukeet-NOTICE.md "$target.download" ;;
    *) curl -fL --retry 2 -o "$target.download" "https://huggingface.co/oruk/orukeet/resolve/$revision/$name" ;;
  esac
  printf '%s  %s\n' "$checksum" "$target.download" | shasum -a 256 -c -
  mv "$target.download" "$target"
done < model.sha256
printf 'Orukeet Metal ready: %s\n' "$destination"
