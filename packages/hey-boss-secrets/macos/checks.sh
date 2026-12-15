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
app="$stage/Service Checks.app"
bin="$app/Contents/MacOS"
mkdir -p "$bin"
cat > "$app/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?><plist version="1.0"><dict><key>CFBundleIdentifier</key><string>local.hey-boss.passkeys.service-check</string><key>CFBundleExecutable</key><string>checks</string><key>CFBundlePackageType</key><string>APPL</string><key>HeyBossCLI</key><string>$bin/fake-cli</string></dict></plist>
PLIST
cat > "$bin/fake-cli" <<'SCRIPT'
#!/bin/bash
set -eu
cd "$(dirname "$0")"
if [ "$3" = policy ]; then cat policy.json; exit; fi
cat > asserted.json
printf '%s' '{"ok":true,"result":{"account":{"site":"example.com","username":"alice"},"signature":"fixture"}}'
SCRIPT
cat > "$bin/passkeys" <<'SCRIPT'
#!/bin/bash
set -eu
cd "$(dirname "$0")"
if [ "$1" = --notifications-authorized ]; then cat permission.json; exit; fi
if [ -e notification-fails ]; then exit 1; fi
cat > notified.json
SCRIPT
chmod +x "$bin/fake-cli" "$bin/passkeys"
sed '/^@main/,$d' packages/hey-boss-secrets/macos/StoreService.swift > "$stage/StoreService.swift"
xcrun swiftc -swift-version 5 -parse-as-library packages/hey-boss-secrets/macos/Shared.swift "$stage/StoreService.swift" packages/hey-boss-secrets/macos/ServiceTests.swift -o "$bin/checks"
"$bin/checks"
