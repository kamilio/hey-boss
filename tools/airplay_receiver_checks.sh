#!/bin/bash
# Exercise the installed protocol dependency's receiver simulator through our real CLI.
set -euo pipefail
cd "$(dirname "$0")/.."
command -v dns-sd >/dev/null
command -v ffmpeg >/dev/null
cargo build --release --locked -p hey-airplay
scratch=$(mktemp -d "$PWD/.ap.XXXXXX")
trap 'rm -rf "$scratch"' EXIT
cargo metadata --locked --offline --filter-platform "$(rustc -vV | sed -n 's/^host: //p')" --format-version 1 > "$scratch/metadata.json"
dependency=$(ruby -rjson -e 'puts File.dirname(JSON.parse(File.read(ARGV[0])).fetch("packages").find { |p| p["name"] == "tvpipe" }.fetch("manifest_path"))' "$scratch/metadata.json")
target=$(ruby -rjson -e 'puts JSON.parse(File.read(ARGV[0])).fetch("target_directory")' "$scratch/metadata.json")
cp -R "$dependency" "$scratch/tvpipe"
chmod -R u+w "$scratch/tvpipe"
printf '\n[workspace]\n' >> "$scratch/tvpipe/Cargo.toml"
cp tools/airplay_receiver_tests.rs "$scratch/tvpipe/src/hey_airplay_tests.rs"
printf '\n#[cfg(test)]\nmod hey_airplay_tests;\n' >> "$scratch/tvpipe/src/lib.rs"
AIRPLAY_TEST_BIN="$target/release/hey-airplay" AIRPLAY_TEST_ROOT="$scratch/h" \
  cargo test --locked --offline --manifest-path "$scratch/tvpipe/Cargo.toml" \
  --lib --no-default-features --features airplay,h264 hey_airplay_tests -- --test-threads=1 --nocapture
