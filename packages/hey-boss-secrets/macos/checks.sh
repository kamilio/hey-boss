#!/bin/bash
set -euo pipefail
root=$(cd "$(dirname "$0")/../../.." && pwd)
cd "$root"
stage=$(mktemp -d "$root/.passkeys-check.XXXXXX")
trap 'rm -rf "$stage"' EXIT
export TMPDIR="$stage"
cargo test --locked -p hey-boss-secrets --lib
cargo run --quiet --locked -p hey-boss-secrets --example passkey_check > "$stage/fixture.json"
xcrun swiftc -swift-version 5 -parse-as-library packages/hey-boss-secrets/macos/Shared.swift packages/hey-boss-secrets/macos/Tests.swift -o "$stage/checks"
"$stage/checks" "$stage/fixture.json"
swift packages/hey-boss-secrets/macos/build.swift "$stage/Hey Boss Passkeys.app" "$(command -v hey-boss)"
plutil -lint "$stage/Hey Boss Passkeys.app/Contents/Info.plist" "$stage/Hey Boss Passkeys.app/Contents/PlugIns/Passkeys.appex/Contents/Info.plist"
echo 'Native bundles compiled. Live system-provider checks require Apple provisioning and an enabled provider.'
