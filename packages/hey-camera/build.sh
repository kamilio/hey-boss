#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
swift build -c release
app="$PWD/dist/Hey Camera.app"
extension="$app/Contents/Library/SystemExtensions/local.hey-camera.extension.systemextension"
mkdir -p "$app/Contents/MacOS" "$extension/Contents/MacOS"
cp .build/release/hey-camera "$app/Contents/MacOS/hey-camera"
cp .build/release/hey-camera-extension "$extension/Contents/MacOS/hey-camera-extension"
cp Resources/Info.plist "$app/Contents/Info.plist"
cp Resources/Extension-Info.plist "$extension/Contents/Info.plist"
identity="${CAMERA_SIGN_IDENTITY:--}"
if [ "$identity" != "-" ]; then
  # Derive the team from the actual identity, rather than a second configuration value.
  codesign --force --sign "$identity" "$extension/Contents/MacOS/hey-camera-extension"
  team=$(codesign -d --verbose=4 "$extension/Contents/MacOS/hey-camera-extension" 2>&1 | sed -n 's/^TeamIdentifier=//p')
  if [ -z "$team" ] || [ "$team" = "not set" ]; then
    printf 'The signing identity has no Apple Developer team.\n' >&2; exit 1
  fi
  plutil -replace CMIOExtension.CMIOExtensionMachServiceName -string "$team.local.hey-camera.extension" "$extension/Contents/Info.plist"
  codesign --force --options runtime --timestamp --sign "$identity" --entitlements Resources/Extension.entitlements "$extension"
  codesign --force --options runtime --timestamp --sign "$identity" --entitlements Resources/App.entitlements "$app"
else
  codesign --force --sign - "$extension"
  codesign --force --sign - "$app"
  printf 'Built for local preview/recording. Camera activation requires CAMERA_SIGN_IDENTITY.\n'
fi
codesign --verify --deep --strict "$app"
printf 'Built %s\n' "$app"
