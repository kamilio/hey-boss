#!/bin/zsh
set -euo pipefail
package_dir=${0:A:h}
if pgrep -x hey-code >/dev/null; then
    printf 'Quit Hey Code before installing so its drafts can finish saving.\n' >&2
    exit 1
fi
"$package_dir/build.sh"
destination="$HOME/Applications/Hey Code.app"
mkdir -p "$HOME/Applications"
staging_root=$(mktemp -d "$package_dir/.build/install.XXXXXX")
trap 'rm -rf "$staging_root"' EXIT
ditto "$package_dir/dist/Hey Code.app" "$staging_root/Hey Code.app"
codesign --verify --strict "$staging_root/Hey Code.app"
if pgrep -x hey-code >/dev/null; then
    printf 'Hey Code opened during the build. Quit it and run the installer again.\n' >&2
    exit 1
fi
if [[ -e "$destination" ]]; then
    mkdir -p "$HOME/.Trash"
    mv "$destination" "$HOME/.Trash/Hey Code-$(date +%Y%m%d-%H%M%S)-$$.app"
fi
mv "$staging_root/Hey Code.app" "$destination"
open "$destination"
printf 'Installed %s\n' "$destination"
