#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
./build.sh
destination="/Applications/Hey Camera.app"
if pgrep -f '^/Applications/Hey Camera.app/Contents/MacOS/hey-camera( |$)' >/dev/null; then
  printf 'Quit Hey Camera before installing so an active recording can finish.\n' >&2; exit 1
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
printf 'Installed %s\nRun hey-camera to open the panel.\n' "$destination"
if [ "${CAMERA_SIGN_IDENTITY:--}" != "-" ]; then
  "$destination/Contents/MacOS/hey-camera" install-extension
fi
