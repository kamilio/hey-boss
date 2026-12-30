#!/bin/bash
# Build and sign locally, then serve the app through Hey Boss Wi-Fi HTTPS.
set -euo pipefail
cd "$(dirname "$0")"
command -v zsign >/dev/null || { echo 'Install the local signer: brew install zsign' >&2; exit 1; }
./package.sh

umask 077
staging=$(mktemp -d "$PWD/.build/signing.XXXXXX")
trap 'rm -rf "$staging"' EXIT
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
unzip -q .build/HeyConversation.ipa -d "$staging/app"
(cd "$staging" && zsign -q -f -z 6 -b "$bundle" -k "$staging/key.pem" -c "$staging/cert.pem" -m "${profiles[0]}" \
  -e "$staging/entitlements.plist" -t "$staging" \
  -o "$staging/HeyConversation-signed.ipa" "$staging/app")
app="$staging/app/Payload/HeyConversation.app"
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
node install/publish.mjs "$(command -v hey-boss)" "$app/Info.plist"
