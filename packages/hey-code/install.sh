#!/bin/zsh
set -euo pipefail
package_dir=${0:A:h}
"$package_dir/build.sh"
queue="$HOME/Library/Application Support/Hey Code/Updates"
mkdir -p "$queue"
staged=$(mktemp "$queue/rollout.XXXXXX")
trap 'rm -f "$staged"' EXIT
swiftc -O "$package_dir/App/Rollout.swift" -o "$staged"
identity=$(tr -d '[:space:]' < "$package_dir/../hey-talk/signing-identity.sha1")
codesign --force --sign "$identity" --identifier local.hey-code.rollout --timestamp=none "$staged"
mv "$staged" "$queue/rollout"
"$queue/rollout" --enqueue "$package_dir/dist/Hey Code.app"
