#!/bin/bash
# Reinstall over the existing app to renew free provisioning without losing data.
set -euo pipefail
cd "$(dirname "$0")"
if [[ $# != 2 ]]; then
  echo 'Usage: ./install.sh DEVICE_ID APPLE_TEAM_ID' >&2
  echo 'Find your iPhone with: xcrun devicectl list devices' >&2
  echo 'Add your Apple account in Xcode > Settings > Accounts first.' >&2
  exit 1
fi
device=$1
team=$2
mkdir -p .build
details=$(mktemp "$PWD/.build/device-info.XXXXXX")
trap 'rm -f "$details"' EXIT
xcrun devicectl device info details --device "$device" --json-output "$details" --quiet
udid=$(/usr/bin/plutil -extract result.hardwareProperties.udid raw -o - "$details")
rm -f "$details"
trap - EXIT
xcodebuild -project HeyConversation.xcodeproj -scheme HeyConversation \
  -configuration Release -destination "id=$udid" -derivedDataPath .build/device \
  -allowProvisioningUpdates -allowProvisioningDeviceRegistration \
  DEVELOPMENT_TEAM="$team" build
app="$PWD/.build/device/Build/Products/Release-iphoneos/HeyConversation.app"
xcrun devicectl device install app --device "$device" "$app"
xcrun devicectl device process launch --device "$device" local.hey-boss.conversation
