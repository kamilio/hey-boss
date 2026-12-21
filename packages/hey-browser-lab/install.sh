#!/bin/sh
set -eu
cd "$(dirname "$0")/../.."
cargo build --release --locked -p browser-lab
mkdir -p "$HOME/.local/bin"
install -m 755 "${CARGO_TARGET_DIR:-target}/release/browser-lab" "$HOME/.local/bin/browser-lab.new"
mv "$HOME/.local/bin/browser-lab.new" "$HOME/.local/bin/browser-lab"
"$HOME/.local/bin/browser-lab" install-skill
"$HOME/.local/bin/browser-lab" refresh
