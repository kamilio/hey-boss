#!/bin/zsh
set -euo pipefail
package_dir=${0:A:h}
MACOSX_DEPLOYMENT_TARGET=15.0 CARGO_TARGET_DIR="$package_dir/.build/rust" cargo build --locked --release --manifest-path "$package_dir/rust/Cargo.toml" -p hey-code-core
# SwiftPM does not track the Rust archive. Relink products without discarding compiled Swift objects.
for configuration in debug release; do
    rm -f "$package_dir/.build/$configuration/hey-code" \
        "$package_dir/.build/$configuration/hey-codePackageTests.xctest/Contents/MacOS/hey-codePackageTests"
done
swift build --package-path "$package_dir" -c release
app="$package_dir/dist/Hey Code.app"
rm -rf "$app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp "$package_dir/.build/release/hey-code" "$app/Contents/MacOS/hey-code"
ditto "$package_dir/.build/release/hey-code_HeyCode.bundle" "$app/Contents/Resources/hey-code_HeyCode.bundle"
cp "$package_dir/App/Info.plist" "$app/Contents/Info.plist"
swift "$package_dir/App/Icon.swift" "$package_dir/.build/AppIcon.iconset"
iconutil -c icns "$package_dir/.build/AppIcon.iconset" -o "$app/Contents/Resources/AppIcon.icns"
identity=$(tr -d '[:space:]' < "$package_dir/../hey-talk/signing-identity.sha1")
codesign --force --sign "$identity" --timestamp=none --options runtime "$app"
codesign --verify --strict "$app"
printf 'Built %s\n' "$app"
