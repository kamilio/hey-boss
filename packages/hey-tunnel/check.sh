#!/bin/sh
set -eu
cd "$(dirname "$0")"
./build.sh
export TMPDIR="$PWD/target/tmp"
export CARGO_TARGET_DIR="$PWD/target"
export RUSTC="$(rustup which --toolchain stable rustc)"
export RUSTDOC="$(rustup which --toolchain stable rustdoc)"
cargo test --locked
node --test tests/http.mjs
go -C tests/peer build -o ../../target/interop-peer .
node tests/browser.mjs
