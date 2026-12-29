#!/bin/bash
# Exercise the installed protocol dependency's receiver simulator through our real CLI.
set -euo pipefail
boss_cli=${1:?Pass a built hey-boss CLI with AirPlay support}
boss_cli=$(cd "$(dirname "$boss_cli")" && pwd)/$(basename "$boss_cli")
cd "$(dirname "$0")/.."
command -v dns-sd >/dev/null
command -v ffmpeg >/dev/null
cargo build --release --locked -p hey-airplay
scratch=$(mktemp -d "$PWD/.ap.XXXXXX")
trap 'rm -rf "$scratch"' EXIT
cargo metadata --locked --offline --filter-platform "$(rustc -vV | sed -n 's/^host: //p')" --format-version 1 > "$scratch/metadata.json"
dependency=$(ruby -rjson -e 'puts File.dirname(JSON.parse(File.read(ARGV[0])).fetch("packages").find { |p| p["name"] == "tvpipe" }.fetch("manifest_path"))' "$scratch/metadata.json")
target=$(ruby -rjson -e 'puts JSON.parse(File.read(ARGV[0])).fetch("target_directory")' "$scratch/metadata.json")
cp "$boss_cli" "$scratch/hey-boss"
ln -s "$target/release/hey-airplay" "$scratch/hey-airplay"
mkdir "$scratch/bin"
ln -s ../hey-boss "$scratch/bin/hey-boss"
cargo test --manifest-path assets/conversation-native/Cargo.toml --test airplay \
  --no-run --locked --offline --message-format=json > "$scratch/native.json"
native=$(ruby -rjson -e 'puts File.foreach(ARGV[0]).map { |l| JSON.parse(l) }.find { |a| a["reason"] == "compiler-artifact" && a.dig("target", "name") == "airplay" && a["executable"] }.fetch("executable")' "$scratch/native.json")
cp -R "$dependency" "$scratch/tvpipe"
chmod -R u+w "$scratch/tvpipe"
printf '\n[workspace]\n' >> "$scratch/tvpipe/Cargo.toml"
cp tools/airplay_receiver_tests.rs "$scratch/tvpipe/src/hey_airplay_tests.rs"
printf '\n#[cfg(test)]\nmod hey_airplay_tests;\n' >> "$scratch/tvpipe/src/lib.rs"
AIRPLAY_TEST_BIN="$target/release/hey-airplay" AIRPLAY_TEST_ROOT="$scratch/h" \
  AIRPLAY_NATIVE_TEST_BIN="$native" AIRPLAY_BOSS_CLI="$scratch/bin/hey-boss" \
  cargo test --locked --offline --manifest-path "$scratch/tvpipe/Cargo.toml" \
  --lib --no-default-features --features airplay,h264 hey_airplay_tests -- --test-threads=1 --nocapture
