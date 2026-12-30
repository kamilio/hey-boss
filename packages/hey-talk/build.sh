#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
if [ "$(uname -m)" != arm64 ]; then
  printf 'Hey Talk requires Apple Silicon for Orukeet Metal.\n' >&2
  exit 1
fi
mkdir -p .build/vendor dist
vendor="$PWD/.build/vendor"
metal_archive="$vendor/nemo-speech-orukeet-0.1.1-macos-arm64-metal.tar.gz"
metal_sha=aaf30beadcdb6ac2b6004bbe20d4a7601aa640c3f67be0e4668370a76fddcbc1
if ! printf '%s  %s\n' "$metal_sha" "$metal_archive" | shasum -a 256 -c - >/dev/null 2>&1; then
  curl -fL --retry 2 -o "$metal_archive.download" 'https://github.com/Oruk-AI/orukeet/releases/download/v0.1.1/nemo-speech-orukeet-0.1.1-macos-arm64-metal.tar.gz'
  printf '%s  %s\n' "$metal_sha" "$metal_archive.download" | shasum -a 256 -c -
  mv "$metal_archive.download" "$metal_archive"
fi
tar -xzf "$metal_archive" -C "$vendor"
metal_runtime="$vendor/nemo-speech-orukeet-0.1.1-macos-arm64-metal"
# ONNX remains only for word alignment during speech playback.
# First upstream revision with the corrected NeMo TDT beam search (#4084).
revision=3898de1380029e96a3b0a3df9e21e3f5ee5eb7fb
source_dir="$vendor/sherpa-onnx-$revision"
runtime="$source_dir/build"
if [ ! -f "$runtime/lib/libsherpa-onnx-c-api.dylib" ]; then
  archive="$vendor/sherpa-onnx-$revision.tar.gz"
  if [ ! -f "$archive" ]; then
    curl -fL --retry 2 -o "$archive.tmp" "https://codeload.github.com/k2-fsa/sherpa-onnx/tar.gz/$revision"
    mv "$archive.tmp" "$archive"
  fi
  printf '%s  %s\n' 'f3f73b5efaa91197fe46b5c4cbc6bb3e2e342ecfd4ca7a788a4be2bed798ea5e' "$archive" | shasum -a 256 -c -
  tar -xzf "$archive" -C "$vendor"
  cmake -S "$source_dir" -B "$runtime" -DCMAKE_BUILD_TYPE=Release -DBUILD_SHARED_LIBS=ON -DCMAKE_SKIP_RPATH=ON \
    -DSHERPA_ONNX_ENABLE_PORTAUDIO=OFF -DSHERPA_ONNX_ENABLE_WEBSOCKET=OFF -DSHERPA_ONNX_ENABLE_BINARY=OFF \
    -DSHERPA_ONNX_ENABLE_TTS=OFF -DSHERPA_ONNX_ENABLE_SPEAKER_DIARIZATION=OFF \
    -DSHERPA_ONNX_USE_PRE_INSTALLED_ONNXRUNTIME_IF_AVAILABLE=OFF
  cmake --build "$runtime" --target sherpa-onnx-c-api --parallel "$(sysctl -n hw.activecpu)"
fi
swift build -c release
app="$PWD/dist/Hey Talk.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Helpers" "$app/Contents/Frameworks" "$app/Contents/Resources"
cp .build/release/hey-talk "$app/Contents/MacOS/hey-talk"
cp .build/release/hey-talk "$app/Contents/Helpers/hey-talk-inference"
case "$(uname -m)" in
  arm64) pocket_arch=aarch64; pocket_sha=ee9ca6c7c000ee72c5846e3a8ba01d08f56636d94a614d2259c3f12b8fd69afa ;;
  x86_64) pocket_arch=x86_64; pocket_sha=f04baa94d4fc47a689cc9f11ca2b0ba869dc002f9e78e15d387c6ecaeb1d654b ;;
  *) printf 'Unsupported Pocket TTS architecture\n' >&2; exit 1 ;;
esac
pocket="pocket-tts-3.3.0-$pocket_arch-apple-darwin"
if ! printf '%s  %s\n' "$pocket_sha" "$vendor/$pocket.tar.gz" | shasum -a 256 -c - >/dev/null 2>&1; then
  curl -fL --retry 2 -o "$vendor/$pocket.tar.gz.download" "https://github.com/kyutai-labs/pocket-tts/releases/download/v4.0.1/$pocket.tar.gz"
  printf '%s  %s\n' "$pocket_sha" "$vendor/$pocket.tar.gz.download" | shasum -a 256 -c -
  mv "$vendor/$pocket.tar.gz.download" "$vendor/$pocket.tar.gz"
fi
tar -xzf "$vendor/$pocket.tar.gz" -C "$vendor"
cp "$vendor/$pocket/pocket-tts" "$app/Contents/Helpers/pocket-tts"
cp "$runtime/lib/libsherpa-onnx-c-api.dylib" "$app/Contents/Frameworks/"
cp "$runtime/_deps/onnxruntime-src/lib/libonnxruntime.dylib" "$app/Contents/Frameworks/"
install_name_tool -change '@rpath/libonnxruntime.dylib' '@loader_path/libonnxruntime.dylib' "$app/Contents/Frameworks/libsherpa-onnx-c-api.dylib"
cp -P "$metal_runtime/lib/"*.dylib "$app/Contents/Frameworks/"
mkdir -p "$app/Contents/Resources/Licenses/OrukeetRuntime"
cp -R "$metal_runtime/share/licenses/nemo-speech/." "$app/Contents/Resources/Licenses/OrukeetRuntime/"
cp THIRD_PARTY.md "$app/Contents/Resources/"
cp ../hey-t3/hey-t3.mjs "$app/Contents/Resources/"
cp vocabulary.md Sources/HeyTalk/speech-model.json "$app/Contents/Resources/"
cp Sources/HeyTalk/Prompts/*.md "$app/Contents/Resources/"
cp -R Licenses "$app/Contents/Resources/"
cat > "$app/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>local.hey-talk</string>
<key>CFBundleName</key><string>Hey Talk</string>
<key>CFBundleDisplayName</key><string>Hey Talk</string>
<key>CFBundleExecutable</key><string>hey-talk</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>0.1.0</string>
<key>CFBundleVersion</key><string>1</string>
<key>LSMinimumSystemVersion</key><string>15.0</string>
<key>LSUIElement</key><true/>
<key>NSHighResolutionCapable</key><true/>
<key>NSMicrophoneUsageDescription</key><string>Hey Talk records your microphone while you dictate and transcribes it locally.</string>
</dict></plist>
PLIST
for library in "$app/Contents/Frameworks/"*.dylib; do codesign --force --sign - "$library"; done
# The worker loads ad-hoc-signed native libraries and has no UI, microphone,
# or Accessibility privileges. Keep the desktop executable hardened.
codesign --force --sign - "$app/Contents/Helpers/hey-talk-inference"
codesign --force --sign - "$app/Contents/Helpers/pocket-tts"
./sign-app.sh "$app"
printf '\nBuilt: %s\nCLI: %s/Contents/MacOS/hey-talk --help\n' "$app" "$app"
