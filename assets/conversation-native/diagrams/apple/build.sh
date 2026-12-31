#!/bin/bash
set -euo pipefail

apple="$(cd "$(dirname "$0")" && pwd)"
root="$(cd "$apple/../../../.." && pwd)"
cd "$root"
export PATH="$HOME/.cargo/bin:$PATH"
export CARGO_TARGET_DIR="${CARGO_TARGET_DIR:-$root/.apple-target}"
export MACOSX_DEPLOYMENT_TARGET=15.0
export IPHONEOS_DEPLOYMENT_TARGET=18.0

cargo build --manifest-path "$apple/../Cargo.toml" --locked --release --lib --target aarch64-apple-darwin
cargo build --manifest-path "$apple/../Cargo.toml" --locked --release --lib --target aarch64-apple-ios
cargo build --manifest-path "$apple/../Cargo.toml" --locked --release --lib --target aarch64-apple-ios-sim

sdk="$apple/.build/ConversationDiagrams"
mkdir -p "$sdk"
rm -rf "$sdk/ConversationDiagrams.xcframework"
xcodebuild -create-xcframework \
    -library "$CARGO_TARGET_DIR/aarch64-apple-darwin/release/libconversation_diagrams.a" -headers "$apple/include" \
    -library "$CARGO_TARGET_DIR/aarch64-apple-ios/release/libconversation_diagrams.a" -headers "$apple/include" \
    -library "$CARGO_TARGET_DIR/aarch64-apple-ios-sim/release/libconversation_diagrams.a" -headers "$apple/include" \
    -output "$sdk/ConversationDiagrams.xcframework"

"$apple/check.sh"
cp "$apple/ConversationDiagrams.swift" "$apple/README.md" "$sdk/"
cp "$root/assets/poe-code-LICENSE" "$sdk/"
mkdir -p "$sdk/Examples"
cp "$apple/Examples/Render.swift" "$sdk/Examples/"
rm -f "$apple/.build/ConversationDiagrams.zip"
ditto -c -k --norsrc --keepParent "$sdk" "$apple/.build/ConversationDiagrams.zip"
printf 'SDK: %s\n' "$apple/.build/ConversationDiagrams.zip"
