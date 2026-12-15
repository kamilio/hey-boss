#!/bin/sh
set -eu
cd "$(dirname "$0")"
mkdir -p target/tmp
export TMPDIR="$PWD/target/tmp"
export CARGO_TARGET_DIR="$PWD/target"
export RUSTC="$(rustup which --toolchain stable rustc)"
if [ "$(uname)" = Darwin ]; then
  export CC_wasm32_unknown_unknown="$(brew --prefix llvm)/bin/clang"
fi
cargo build --locked --release --lib --target wasm32-unknown-unknown
wasm-bindgen --target web --out-dir web/pkg target/wasm32-unknown-unknown/release/hey_tunnel.wasm
cp vendor/boringtun/LICENSE web/pkg/BoringTun-LICENSE
cargo build --locked --release --bin hey-tunnel
mkdir -p ../../assets/conversation-tunnel/pkg
cp web/tunnel.js web/http.js web/identity.js ../../assets/conversation-tunnel/
cp web/pkg/hey_tunnel.js web/pkg/hey_tunnel_bg.wasm web/pkg/BoringTun-LICENSE ../../assets/conversation-tunnel/pkg/
