#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
./build.sh
destination="/Applications/Hey Camera.app"
running=false
if pgrep -f '^/Applications/Hey Camera.app/Contents/MacOS/hey-camera( |$)' >/dev/null; then
  running=true
fi
stage=$(mktemp -d "$PWD/.install.XXXXXX")
trap 'rm -rf "$stage"' EXIT
ditto "dist/Hey Camera.app" "$stage/Hey Camera.app"
codesign --verify --deep --strict "$stage/Hey Camera.app"
if [ -e "$destination" ]; then mv "$destination" "$stage/previous.app"; fi
if ! mv "$stage/Hey Camera.app" "$destination"; then
  if [ -e "$stage/previous.app" ]; then mv "$stage/previous.app" "$destination"; fi
  exit 1
fi
mkdir -p "$HOME/.local/bin"
ln -sfn "$destination/Contents/MacOS/hey-camera" "$HOME/.local/bin/hey-camera"
if $running; then
  printf 'Installed %s for the next launch. The running camera and recording were left untouched.\n' "$destination"
else
  ./install-login.sh
  printf 'Installed %s\nRun hey-camera to open the panel.\n' "$destination"
fi
