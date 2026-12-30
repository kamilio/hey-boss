#!/bin/bash
# Build an unsigned device IPA for FlareStore or another signing service.
set -euo pipefail
cd "$(dirname "$0")"
count=$(git rev-list --count HEAD)
build="$((count / 10000 + 1)).$((count / 100 % 100)).$((count % 100))"
xcodebuild -project HeyConversation.xcodeproj -scheme HeyConversation \
  -configuration Release -destination 'generic/platform=iOS' \
  -derivedDataPath .build/distribution CODE_SIGNING_ALLOWED=NO CURRENT_PROJECT_VERSION="$build" build

ipa="$PWD/.build/HeyConversation.ipa"
staging=$(mktemp -d "$PWD/.build/ipa.XXXXXX")
trap 'rm -rf "$staging"' EXIT
mkdir "$staging/Payload"
ditto .build/distribution/Build/Products/Release-iphoneos/HeyConversation.app \
  "$staging/Payload/HeyConversation.app"
(cd "$staging" && zip -qry HeyConversation.ipa Payload)
mv "$staging/HeyConversation.ipa" "$ipa"
echo "Unsigned IPA ready to sign: $ipa"
