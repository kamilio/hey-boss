#!/bin/bash
# Build and sign locally, then serve the app through Hey Boss Wi-Fi HTTPS.
set -euo pipefail
cd "$(dirname "$0")"
app_only=false
case "${1:-}" in
  --app-only) app_only=true; shift ;;
  --help|-h)
    echo 'Usage: ./publish.sh [--app-only]'
    echo 'Build the full unsigned IPA. --app-only explicitly omits extensions from the signed release.'
    exit 0 ;;
esac
[[ $# == 0 ]] || { echo 'Usage: ./publish.sh [--app-only]' >&2; exit 1; }
command -v zsign >/dev/null || { echo 'Install the local signer: brew install zsign' >&2; exit 1; }
./package.sh

umask 077
staging=$(mktemp -d "$PWD/.build/signing.XXXXXX")
trap 'rm -rf "$staging"; rm -f .build/signed-Info.plist' EXIT
unzip -q .build/HeyConversation.ipa -d "$staging/app"
app="$staging/app/Payload/HeyConversation.app"
nested=()
while IFS= read -r -d '' path; do
  nested+=("$path")
done < <(find "$app" -mindepth 1 -type d \( -name '*.appex' -o -name '*.app' \) -prune -print0)
if [[ ${#nested[@]} != 0 ]]; then
  for path in "${nested[@]}"; do
    identifier=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$path/Info.plist")
    if "$app_only"; then
      echo "App-only release: omitting $(basename "$path") ($identifier)." >&2
      rm -rf "$path"
    else
      echo "Cannot sign nested bundle: $(basename "$path") ($identifier)." >&2
    fi
  done
  if ! "$app_only"; then
    echo 'Full signing requires matching profiles and per-bundle entitlements for every extension, with bundle IDs under the existing distribution app ID. This publisher uses one app profile and cannot safely sign nested bundles.' >&2
    echo 'Use an extension-aware signing workflow with those profiles, or explicitly run ./publish.sh --app-only to release without Share Sheet Read Aloud, widgets, or other bundled extensions.' >&2
    echo 'The complete unsigned IPA remains at .build/HeyConversation.ipa.' >&2
    exit 1
  fi
  echo 'Share Sheet Read Aloud, widgets, and other omitted bundled features will be unavailable. The complete unsigned IPA is unchanged.' >&2
fi
hey-boss secrets get ios/flarestore/iphone-signing --file "$staging/certs.zip" >/dev/null
unzip -q "$staging/certs.zip" -d "$staging/certs"
shopt -s nullglob
certificates=("$staging"/certs/distribution_*/*.p12)
profiles=("$staging"/certs/distribution_*/*.mobileprovision)
if [[ ${#certificates[@]} != 1 || ${#profiles[@]} != 1 ]]; then
  echo 'Expected one distribution certificate and provisioning profile in the saved FlareStore ZIP.' >&2
  exit 1
fi
folder=$(basename "$(dirname "${certificates[0]}")")
awk -v prefix="$folder: " 'index($0, prefix) == 1 { sub(/\r$/, ""); printf "%s", substr($0, length(prefix) + 1) }' \
  "$staging/certs/password.txt" > "$staging/password"
openssl pkcs12 -in "${certificates[0]}" -passin "file:$staging/password" -nocerts -noenc -out "$staging/key.pem"
openssl pkcs12 -in "${certificates[0]}" -passin "file:$staging/password" -clcerts -nokeys -out "$staging/cert.pem"
security cms -D -i "${profiles[0]}" > "$staging/profile.plist"
application=$(/usr/libexec/PlistBuddy -c 'Print :Entitlements:application-identifier' "$staging/profile.plist")
team=$(/usr/libexec/PlistBuddy -c 'Print :TeamIdentifier:0' "$staging/profile.plist")
prefix=$(/usr/libexec/PlistBuddy -c 'Print :ApplicationIdentifierPrefix:0' "$staging/profile.plist")
bundle=${application#"$prefix."}
[[ "$application" == "$prefix.$bundle" && "$bundle" != *'*'* ]] || { echo 'Expected an explicit app ID in the saved provisioning profile.' >&2; exit 1; }
plutil -create xml1 "$staging/entitlements.plist"
plutil -insert application-identifier -string "$application" "$staging/entitlements.plist"
/usr/libexec/PlistBuddy -c "Add :com.apple.developer.team-identifier string $team" "$staging/entitlements.plist"
plutil -insert keychain-access-groups -json "[\"$prefix.local.hey-boss.conversation\"]" "$staging/entitlements.plist"
(cd "$staging" && zsign -q -f -z 6 -b "$bundle" -k "$staging/key.pem" -c "$staging/cert.pem" -m "${profiles[0]}" \
  -e "$staging/entitlements.plist" -t "$staging" \
  -o "$staging/HeyConversation-signed.ipa" "$staging/app")
test "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$app/Info.plist")" = "$bundle"
codesign --verify --deep --strict "$app"
codesign -d --entitlements :- "$app" > "$staging/signed-entitlements.plist" 2>/dev/null
node - "$staging/entitlements.plist" "$staging/signed-entitlements.plist" <<'JS'
const {execFileSync} = require('node:child_process');
const plist = file => JSON.parse(execFileSync('plutil', ['-convert', 'json', '-o', '-', file]));
require('node:assert/strict').deepEqual(plist(process.argv[2]), plist(process.argv[3]));
JS
unzip -tq "$staging/HeyConversation-signed.ipa"
mv "$staging/HeyConversation-signed.ipa" .build/HeyConversation-signed.ipa
cp "$app/Info.plist" .build/signed-Info.plist
rm -rf "$staging"
node install/publish.mjs "$(command -v hey-boss)" .build/signed-Info.plist
rm .build/signed-Info.plist
