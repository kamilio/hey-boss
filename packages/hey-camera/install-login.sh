#!/bin/bash
# Launch through Launch Services so camera permission stays attached to the app.
set -euo pipefail
cd "$(dirname "$0")"
app="/Applications/Hey Camera.app"
test -x "$app/Contents/MacOS/hey-camera"
directory="$HOME/Library/LaunchAgents"
plist="$directory/local.hey-camera.plist"
domain="gui/$(id -u)"
mkdir -p "$directory"
stage=$(mktemp "$PWD/.login.XXXXXX")
trap 'rm -f "$stage"' EXIT
cat > "$stage" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>Label</key><string>local.hey-camera</string>
<key>ProgramArguments</key><array><string>/usr/bin/open</string><string>-g</string><string>-a</string><string>/Applications/Hey Camera.app</string></array>
<key>RunAtLoad</key><true/>
<key>LimitLoadToSessionType</key><string>Aqua</string>
</dict></plist>
PLIST
plutil -lint "$stage" >/dev/null
chmod 644 "$stage"
if launchctl print "$domain/local.hey-camera" >/dev/null 2>&1; then
  launchctl bootout "$domain/local.hey-camera"
fi
mv "$stage" "$plist"
launchctl enable "$domain/local.hey-camera"
launchctl bootstrap "$domain" "$plist"
printf 'Hey Camera starts at login. Use the menu bar to show or hide the idle camera icon.\n'
