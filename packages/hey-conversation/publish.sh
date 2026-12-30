#!/bin/bash
# Build, sign with the saved FlareStore certificate, and print the install link.
set -euo pipefail
cd "$(dirname "$0")"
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
openssl pkcs12 -in "${certificates[0]}" -passin "file:$staging/password" -noout

curl --fail --silent --show-error --max-time 360 https://flarestore.app/sign \
  -F "ipa=@$PWD/.build/HeyConversation.ipa" \
  -F "p12=@${certificates[0]}" -F "provision=@${profiles[0]}" \
  -F "p12_password=<$staging/password" -o "$staging/response.json"
install_url=$(node - "$staging/response.json" <<'JS'
const fs = require('node:fs');
const result = JSON.parse(fs.readFileSync(process.argv[2], 'utf8'));
if (!result.success || !/^\/i\/[a-zA-Z0-9-]+$/.test(result.install_url)) {
  throw new Error('FlareStore did not return an install link.');
}
console.log('https://flarestore.app' + result.install_url);
JS
)
curl --fail --silent --show-error --max-time 120 "$install_url/app.ipa" \
  -o "$staging/HeyConversation-signed.ipa"
unzip -tq "$staging/HeyConversation-signed.ipa"
mv "$staging/HeyConversation-signed.ipa" .build/HeyConversation-signed.ipa
printf '%s\n' "$install_url" > .build/flarestore-install-url
echo "Open on your iPhone: $install_url"
