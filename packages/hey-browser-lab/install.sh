#!/bin/sh
set -eu
cd "$(dirname "$0")/../.."
cargo install --path packages/hey-browser-lab --locked --root "$HOME/.local" --force
"$HOME/.local/bin/browser-lab" install-skill
"$HOME/.local/bin/browser-lab" refresh
