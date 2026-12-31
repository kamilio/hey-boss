#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
command -v ffmpeg >/dev/null
device=${1:-$(xcrun simctl list devices available --json | node -e 'let s="";process.stdin.on("data",x=>s+=x).on("end",()=>{const phones=Object.values(JSON.parse(s).devices).flat().filter(d=>d.name.startsWith("iPhone"));const phone=phones.find(d=>d.state==="Booted")||phones[0];if(!phone)process.exit(1);console.log(phone.udid);});')}
mkdir -p .build/fixture .build/review
xcrun simctl boot "$device" 2>/dev/null || true
xcrun simctl bootstatus "$device" -b
openssl req -x509 -newkey rsa:2048 -nodes -keyout .build/fixture/server.key \
  -out .build/fixture/server.pem -days 2 -subj '/CN=localhost' \
  -addext 'subjectAltName=DNS:localhost,IP:127.0.0.1' \
  -addext 'basicConstraints=critical,CA:TRUE' > .build/fixture/cert.log 2>&1
xcrun simctl keychain "$device" add-root-cert .build/fixture/server.pem
go build -C ../hey-tunnel/tests/peer -o "$PWD/.build/fixture/peer" .
if [[ ! -x ../hey-tunnel/target/release/hey-tunnel ]]; then
  CARGO_TARGET_DIR="$PWD/../hey-tunnel/target" cargo build --manifest-path ../hey-tunnel/Cargo.toml --release --bin hey-tunnel
fi
CONVERSATION_SIMULATOR="$device" node Tests/fixture.mjs > .build/fixture/server.log 2>&1 &
fixture=$!
test_result=0
cleanup() {
  local cleanup_result=$?
  xcrun simctl privacy "$device" grant microphone local.hey-boss.conversation 2>/dev/null || true
  kill -TERM "$fixture" 2>/dev/null || true
  wait "$fixture" 2>/dev/null || true
  if [[ "$test_result" != 0 ]]; then exit "$test_result"; fi
  exit "$cleanup_result"
}
trap cleanup EXIT
xcodebuild -project HeyConversation.xcodeproj -scheme HeyConversation \
  -destination "platform=iOS Simulator,id=$device" -derivedDataPath .build \
  build-for-testing > .build/build-tests.log 2>&1
sdk=$(xcrun --sdk iphonesimulator --show-sdk-version)
run=$(ls -t .build/Build/Products/HeyConversation_iphonesimulator"$sdk"-*.xctestrun | head -n 1)
plutil -replace HeyConversationUITests.SystemAttachmentLifetime -string keepAlways "$run"
xcrun simctl install "$device" .build/Build/Products/Debug-iphonesimulator/HeyConversation.app
xcrun simctl privacy "$device" grant microphone local.hey-boss.conversation
xcrun simctl status_bar "$device" override --time '9:41' --dataNetwork wifi --wifiMode active --wifiBars 3 --batteryState charged --batteryLevel 100
review=".build/review/check-$(date +%s)"
mkdir -p "$review"
denied=HeyConversationUITests/ConversationUITests/testMicrophonePermissionDeniedFlow
xcodebuild -xctestrun "$run" -destination "platform=iOS Simulator,id=$device" \
  -resultBundlePath "$review/standard.xcresult" -parallel-testing-enabled NO \
  -collect-test-diagnostics never "-skip-testing:$denied" test-without-building || test_result=$?
xcrun simctl privacy "$device" revoke microphone local.hey-boss.conversation
xcodebuild -xctestrun "$run" -destination "platform=iOS Simulator,id=$device" \
  -resultBundlePath "$review/microphone-denied.xcresult" -parallel-testing-enabled NO \
  -collect-test-diagnostics never "-only-testing:$denied" test-without-building || {
    denied_result=$?
    if [[ "$test_result" == 0 ]]; then test_result=$denied_result; fi
  }
for bundle in "$review/standard.xcresult" "$review/microphone-denied.xcresult"; do
  screens="${bundle%.xcresult}-screens"
  xcrun xcresulttool export attachments --path "$bundle" --output-path "$screens"
  videos=("$screens/"*.mp4)
  if [[ ! -f "${videos[0]}" ]]; then echo "No XCTest recording was retained in $bundle." >&2; exit 1; fi
  for video in "${videos[@]}"; do
    frames="${video%.mp4}-3fps"
    mkdir -p "$frames"
    ffmpeg -hide_banner -loglevel error -fflags +igndts -i "$video" \
      -vf 'fps=3:round=up,scale=240:-1,tile=6x4' -pix_fmt yuvj420p -q:v 3 "$frames/sheet-%03d.jpg"
  done
done
exit "$test_result"
