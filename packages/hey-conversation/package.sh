#!/bin/bash
# Build an unsigned device IPA for FlareStore or another signing service.
set -euo pipefail
cd "$(dirname "$0")"
xcodebuild -project HeyConversation.xcodeproj -scheme HeyConversation \
  -configuration Release -destination 'generic/platform=iOS' \
  -derivedDataPath .build/distribution CODE_SIGNING_ALLOWED=NO build

ipa="$PWD/.build/HeyConversation.ipa"
staging=$(mktemp -d "$PWD/.build/ipa.XXXXXX")
trap 'rm -rf "$staging"' EXIT
mkdir "$staging/Payload"
ditto .build/distribution/Build/Products/Release-iphoneos/HeyConversation.app \
  "$staging/Payload/HeyConversation.app"
(cd "$staging" && zip -qry HeyConversation.ipa Payload)
mv "$staging/HeyConversation.ipa" "$ipa"
echo "Unsigned IPA ready to sign: $ipa"
