#!/bin/bash
# Watch only new TLS failures. The server logs before Safari can send an HTTP request.
set -eu
web="$HOME/Library/Application Support/hey-boss/conversation-web"
label=local.hey-boss.conversation-profile
if [[ ${1:-} == --install ]]; then
  plist="$HOME/Library/LaunchAgents/$label.plist"
  mkdir -p "$(dirname "$plist")"
  install -m 700 "$0" "$(dirname "$0")/conversation_profile.mjs" "$web/"
  plutil -create xml1 "$web/profile.plist"
  plutil -insert Label -string "$label" "$web/profile.plist"
  plutil -insert ProgramArguments -json '[]' "$web/profile.plist"
  i=0
  for arg in /bin/bash "$web/conversation_profile_watch.sh" "$(command -v node)"; do
    plutil -insert "ProgramArguments.$i" -string "$arg" "$web/profile.plist"
    i=$((i+1))
  done
  plutil -insert KeepAlive -bool true "$web/profile.plist"
  mv "$web/profile.plist" "$plist"
  launchctl bootout "gui/$(id -u)/$label" 2>/dev/null || true
  exec launchctl bootstrap "gui/$(id -u)" "$plist"
fi
next=0
tail -n 0 -F "$web/service.log" | while IFS= read -r line; do
  [[ "$line" =~ ^TLS\ client\ Some\(.+\)\ rejected\ the\ server\ certificate\ \((CertificateUnknown|UnknownCA|BadCertificate)\) ]] || continue
  if (( SECONDS >= next )) && [[ ! -e "$web/https" ]]; then
    next=$((SECONDS+600))
    "$1" "$(dirname "$0")/conversation_profile.mjs" --show &
  fi
done
