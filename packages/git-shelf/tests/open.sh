#!/bin/bash
# Usage: open.sh /abs/path/to/g
set -euo pipefail
g=$1
fixture=$(mktemp -d "$PWD/.shelf-open.XXXXXX")
trap 'rm -rf "$fixture"' EXIT
export fixture
mkdir "$fixture/bin" "$fixture/repo"
cat > "$fixture/bin/hey-boss" <<'MOCK'
#!/bin/bash
set -eu
if [[ "$1 $2" == 'issue shelf' ]]; then
    input=$(cat)
    test "$(printf '%s' "$input" | jq -r .command)" = review
    printf '%s\n' '{"ok":true,"url":"http://hey-boss.test/commit-review?project=example&commit=12345678&shelf=1"}'
elif [[ "$1 $2" == 'browser open' ]]; then
    printf '%s' "$3" > "$fixture/url"
    case ${OPENER_RESULT:-ok} in
      fail) echo 'Mac is disconnected' >&2; exit 1 ;;
      missing) echo '{}' ;;
      *) echo '{"result":{"session":"test"}}' ;;
    esac
else
    exit 2
fi
MOCK
chmod +x "$fixture/bin/hey-boss"
export PATH="$fixture/bin:$PATH" GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
cd "$fixture/repo"
git init -q
for terminal in no yes; do
    if [[ $terminal == yes ]]; then
        if [[ $(uname) == Darwin ]]; then
            script -q /dev/null "$g" open 12345678 > "$fixture/output"
        else
            script -qec "'$g' open 12345678" /dev/null > "$fixture/output"
        fi
    else
        "$g" open 12345678 > "$fixture/output"
    fi
    test "$(cat "$fixture/url")" = 'http://hey-boss.test/commit-review?project=example&commit=12345678&shelf=1'
    grep -q 'Opened http://hey-boss.test/commit-review' "$fixture/output"
done
for result in fail missing; do
    if OPENER_RESULT=$result "$g" open HEAD > "$fixture/output" 2>&1; then exit 1; fi
    grep -q 'Could not open the commit' "$fixture/output"
done
if "$g" serve-review > "$fixture/output" 2>&1; then exit 1; fi
if "$g" comment 12345678 --file example.rs --body missing-line > "$fixture/output" 2>&1; then exit 1; fi
if "$g" comment 12345678 --old --body missing-location > "$fixture/output" 2>&1; then exit 1; fi
"$g" comment --help | grep -q 'Ready for review'
echo 'PASS: shared review URL with and without a terminal, failed opener, comment help, and no standalone server'
