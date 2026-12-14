#!/bin/bash
set -euo pipefail
if [ "$#" -ne 3 ]; then
  echo 'Usage: install.sh SIGNING_CERTIFICATE_SHA1 APP_PROFILE PROVIDER_PROFILE' >&2
  exit 1
fi
root=$(cd "$(dirname "$0")/../../.." && pwd)
cli=$(command -v hey-boss)
# The installed CLI must include the matching passkey protocol.
"$cli" secrets passkeys list >/dev/null
stage=$(mktemp -d "$root/.passkeys-install.XXXXXX")
app="$HOME/Applications/Hey Boss Passkeys.app"
agent="$HOME/Library/LaunchAgents/local.hey-boss.passkeys.plist"
replacing=false
cleanup() {
  result=$?
  if [ "$result" -ne 0 ] && [ "$replacing" = true ]; then
    launchctl bootout "gui/$(id -u)/local.hey-boss.passkeys" 2>/dev/null || true
    rm -rf "$app"
    if [ -e "$stage/previous.app" ]; then
      mv "$stage/previous.app" "$app" || { echo "Previous app retained at $stage/previous.app" >&2; exit "$result"; }
    fi
    if [ -e "$stage/previous.plist" ]; then
      cp "$stage/previous.plist" "$agent"
      launchctl bootstrap "gui/$(id -u)" "$agent" 2>/dev/null || true
    else
      rm -f "$agent"
    fi
  fi
  rm -rf "$stage"
  exit "$result"
}
trap cleanup EXIT
export TMPDIR="$stage"
swift "$root/packages/hey-boss-secrets/macos/build.swift" "$stage/Hey Boss Passkeys.app" "$cli" "$1" "$2" "$3"
mkdir -p "$HOME/Applications" "$HOME/Library/LaunchAgents"
# Verify execution before replacing an installed provider.
"$stage/Hey Boss Passkeys.app/Contents/MacOS/passkeys" --check
launchctl bootout "gui/$(id -u)/local.hey-boss.passkeys" 2>/dev/null || true
if [ -e "$agent" ]; then cp "$agent" "$stage/previous.plist"; fi
if [ -e "$app" ]; then mv "$app" "$stage/previous.app"; fi
replacing=true
mv "$stage/Hey Boss Passkeys.app" "$app"
/usr/bin/pluginkit -a "$app/Contents/PlugIns/Passkeys.appex"
/usr/libexec/PlistBuddy -c Clear -c 'Add :Label string local.hey-boss.passkeys' \
  -c 'Add :ProgramArguments array' -c "Add :ProgramArguments:0 string $app/Contents/MacOS/passkeys" \
  -c 'Add :ProgramArguments:1 string --background' -c 'Add :RunAtLoad bool true' -c 'Add :KeepAlive bool true' "$agent" >/dev/null
launchctl bootstrap "gui/$(id -u)" "$agent"
open "$app"
echo 'Enable Hey Boss Passkeys in the app. macOS uses the AutoFill settings page for passkey providers too.'
