#!/bin/bash
set -euo pipefail

apple="$(cd "$(dirname "$0")" && pwd)"
build="$apple/.build"
framework="$build/ConversationDiagrams/ConversationDiagrams.xcframework"
mkdir -p "$build/checks"

# Linking the real executable also typechecks the wrapper and smoke tests.
xcrun --sdk macosx swiftc -swift-version 6 -target arm64-apple-macosx15.0 \
    -sdk "$(xcrun --sdk macosx --show-sdk-path)" \
    -I "$framework/macos-arm64/Headers" \
    "$apple/ConversationDiagrams.swift" "$apple/Tests/Smoke.swift" \
    "$framework/macos-arm64/libconversation_diagrams.a" -liconv \
    -o "$build/checks/smoke-macos"
"$build/checks/smoke-macos"

xcrun --sdk iphoneos swiftc -swift-version 6 -target arm64-apple-ios18.0 \
    -sdk "$(xcrun --sdk iphoneos --show-sdk-path)" \
    -I "$framework/ios-arm64/Headers" \
    "$apple/ConversationDiagrams.swift" "$apple/Tests/Smoke.swift" \
    "$framework/ios-arm64/libconversation_diagrams.a" -liconv \
    -o "$build/checks/smoke-iphone"

xcrun --sdk iphonesimulator swiftc -swift-version 6 -target arm64-apple-ios18.0-simulator \
    -sdk "$(xcrun --sdk iphonesimulator --show-sdk-path)" \
    -I "$framework/ios-arm64-simulator/Headers" \
    "$apple/ConversationDiagrams.swift" "$apple/Tests/Smoke.swift" \
    "$framework/ios-arm64-simulator/libconversation_diagrams.a" -liconv \
    -o "$build/checks/smoke-simulator"

xcrun --sdk macosx swiftc -swift-version 6 -target arm64-apple-macosx15.0 \
    -sdk "$(xcrun --sdk macosx --show-sdk-path)" \
    -I "$framework/macos-arm64/Headers" \
    "$apple/ConversationDiagrams.swift" "$apple/Examples/Render.swift" \
    "$framework/macos-arm64/libconversation_diagrams.a" -liconv \
    -o "$build/checks/example"
cd "$build/checks"
./example
test -s mermaid.svg
test -s graphviz.svg
printf 'macOS execution and iPhone/Simulator linking passed\n'
