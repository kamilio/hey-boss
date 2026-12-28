#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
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
node Tests/fixture.mjs > .build/fixture/server.log 2>&1 &
fixture=$!
recording=''
cleanup() {
  if [[ -n "$recording" ]]; then kill -INT "$recording" 2>/dev/null || true; wait "$recording" 2>/dev/null || true; fi
  kill -TERM "$fixture" 2>/dev/null || true
  wait "$fixture" 2>/dev/null || true
}
trap cleanup EXIT
xcodebuild -project HeyConversation.xcodeproj -scheme HeyConversation \
  -destination "platform=iOS Simulator,id=$device" -derivedDataPath .build \
  CODE_SIGNING_ALLOWED=NO build-for-testing > .build/build-tests.log 2>&1
xcrun simctl install "$device" .build/Build/Products/Debug-iphonesimulator/HeyConversation.app
xcrun simctl privacy "$device" grant microphone local.hey-boss.conversation
xcrun simctl status_bar "$device" override --time '9:41' --dataNetwork wifi --wifiMode active --wifiBars 3 --batteryState charged --batteryLevel 100
xcrun simctl io "$device" recordVideo --codec=h264 --force .build/review/flows.mp4 > .build/review/recording.log 2>&1 &
recording=$!
xcodebuild -project HeyConversation.xcodeproj -scheme HeyConversation \
  -destination "platform=iOS Simulator,id=$device" -derivedDataPath .build \
  -resultBundlePath ".build/review/check-$(date +%s).xcresult" \
  -parallel-testing-enabled NO CODE_SIGNING_ALLOWED=NO test-without-building
