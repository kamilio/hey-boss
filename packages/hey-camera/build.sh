#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
swift build -c release
./tools/prepare-loopify.sh
app="$PWD/dist/Hey Camera.app"
extension="$app/Contents/Library/SystemExtensions/local.hey-camera.extension.systemextension"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources" "$extension/Contents/MacOS"
cp .build/release/hey-camera "$app/Contents/MacOS/hey-camera"
cp .build/release/hey-camera-extension "$extension/Contents/MacOS/hey-camera-extension"
cp .build/loopify/rife-ncnn-vulkan "$app/Contents/MacOS/rife-ncnn-vulkan"
ditto .build/loopify/rife-v4.6 "$app/Contents/Resources/rife-v4.6"
cp .build/loopify/LICENSE "$app/Contents/Resources/rife-ncnn-LICENSE.txt"
ditto Resources/Loopify-Licenses "$app/Contents/Resources/Loopify-Licenses"
cp Resources/Info.plist "$app/Contents/Info.plist"
cp Resources/Extension-Info.plist "$extension/Contents/Info.plist"
rm -f "$app/Contents/embedded.provisionprofile" "$extension/Contents/embedded.provisionprofile"
if [ -f Resources/App.provisionprofile ]; then cp Resources/App.provisionprofile "$app/Contents/embedded.provisionprofile"; fi
if [ -f Resources/Extension.provisionprofile ]; then cp Resources/Extension.provisionprofile "$extension/Contents/embedded.provisionprofile"; fi
swift tools/icon.swift "$PWD/dist/Camera.iconset"
iconutil -c icns dist/Camera.iconset -o "$app/Contents/Resources/Camera.icns"
rm -rf dist/Camera.iconset
identity="${CAMERA_SIGN_IDENTITY:-$(tr -d '[:space:]' < ../hey-talk/signing-identity.sha1)}"
codesign --force --options runtime --sign "$identity" --timestamp=none "$app/Contents/MacOS/rife-ncnn-vulkan"
codesign --force --sign "$identity" --timestamp=none "$extension/Contents/MacOS/hey-camera-extension"
team=$(codesign -d --verbose=4 "$extension/Contents/MacOS/hey-camera-extension" 2>&1 | sed -n 's/^TeamIdentifier=//p')
cp Resources/App.entitlements dist/App.entitlements
cp Resources/Extension.entitlements dist/Extension.entitlements
trap 'rm -f dist/App.entitlements dist/Extension.entitlements' EXIT
timestamp=--timestamp=none
if [ -n "$team" ] && [ "$team" != "not set" ]; then
  timestamp=--timestamp
  plutil -replace CMIOExtension.CMIOExtensionMachServiceName -string "$team.local.hey-camera.extension" "$extension/Contents/Info.plist"
  for file in dist/App.entitlements dist/Extension.entitlements; do
    /usr/libexec/PlistBuddy -c "Set :com.apple.security.application-groups:0 $team.local.hey-camera" "$file"
    /usr/libexec/PlistBuddy -c "Add :com.apple.developer.team-identifier string $team" "$file"
  done
  /usr/libexec/PlistBuddy -c "Add :com.apple.application-identifier string $team.local.hey-camera" dist/App.entitlements
  /usr/libexec/PlistBuddy -c "Add :com.apple.application-identifier string $team.local.hey-camera.extension" dist/Extension.entitlements
else
  # macOS kills locally signed apps that claim Apple's restricted install entitlement.
  /usr/libexec/PlistBuddy -c 'Delete :com.apple.developer.system-extension.install' dist/App.entitlements
  /usr/libexec/PlistBuddy -c 'Delete :com.apple.security.application-groups' dist/App.entitlements
fi
codesign --force --options runtime "$timestamp" --sign "$identity" --entitlements dist/Extension.entitlements "$extension"
codesign --force --options runtime "$timestamp" --sign "$identity" --entitlements dist/App.entitlements "$app"
codesign --verify --deep --strict "$app"
"$app/Contents/MacOS/hey-camera" --help >/dev/null
printf 'Built %s\n' "$app"
