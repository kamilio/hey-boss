#!/bin/bash
# Usage: open.sh /abs/path/to/g
set -euo pipefail
g=$1
fixture=$(mktemp -d "$PWD/.shelf-open.XXXXXX")
cleanup() {
    if test -f "$fixture/viewer.pid"; then kill "$(cat "$fixture/viewer.pid")" 2>/dev/null || true; fi
    rm -rf "$fixture"
}
trap cleanup EXIT
export fixture
mkdir "$fixture/bin" "$fixture/repo"
cat > "$fixture/bin/hey-boss" <<'SH'
#!/bin/bash
set -eu
if [[ "$1 $2" == 'issue shelf' ]]; then
    input=$(cat)
    if [[ ${SHELF_RESULT:-ok} == fail ]]; then
        printf '%s\n' '{"ok":false,"error":{"message":"Project is not initialized"}}'
        exit 1
    elif [[ -n ${SHELF_REVIEW:-} ]]; then
        if [[ $(printf '%s' "$input" | jq -r .command) == list ]]; then
            jq '{ok:true,entries:[{sha:.sha}]}' "$SHELF_REVIEW"
        else
            cat "$SHELF_REVIEW"
        fi
    else
        printf '%s\n' '{"ok":true,"entries":[]}'
    fi
elif [[ "$1 $2" == 'browser open' ]]; then
    printf '%s' "$3" > "$fixture/url"
    pgrep -P "$PPID" -f serve-review > "$fixture/viewer.pid"
    case ${OPENER_RESULT:-ok} in
      fail) echo 'Mac is disconnected' >&2; exit 1 ;;
      missing) echo '{}' ;;
      *) printf '%s\n' '{"version":1,"result":{"session":"test","url":"http://localhost/"}}' ;;
    esac
else
    exit 2
fi
SH
chmod +x "$fixture/bin/hey-boss"
export PATH="$fixture/bin:$PATH" GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
cd "$fixture/repo"
git init -q
git config user.name Test
git config user.email test@example.invalid
printf '%s\n' '<script>never execute</script>' > example.rs
git add example.rs
git commit -qm 'Review <script> safely'
before=$(git rev-parse HEAD)
"$g" open HEAD > "$fixture/output"
grep -q 'Opened commit HEAD on the connected Mac' "$fixture/output"
url=$(cat "$fixture/url")
curl -fsS "${url}commit.json" > "$fixture/commit.json"
node -e 'const fs=require("fs"); const {raw}=JSON.parse(fs.readFileSync(process.argv[1])); if (!raw.includes("Review <script> safely") || !raw.includes("+<script>never execute</script>")) process.exit(1)' "$fixture/commit.json"
for asset in '' review.js components.css commit-review.css diff.js git-page.js git-rows.js git-files.js git-activity.js git-layout.js; do
    curl -fsS "${url}${asset}" > /dev/null
done
test "$(curl -s -o /dev/null -w '%{http_code}' "${url%/*/}/commit.json")" = 404
test "$(curl -s -X POST -o /dev/null -w '%{http_code}' "${url}commit.json")" = 405
test "$(git rev-parse HEAD)" = "$before"
test -z "$(git status --porcelain)"
# Editing preserves dirty files and the index and requires the private review token.
token=/${url#http://*/}
printf '%s\n' staged >> example.rs
git add example.rs
printf '%s\n' unstaged >> example.rs
printf '%s\n' keep > untracked
git diff > "$fixture/unstaged"
git diff --cached > "$fixture/staged"
node -e 'console.log(JSON.stringify({sha:process.argv[1],message:"Edited subject\n\nBody <script> stays text"}))' "$before" > "$fixture/edit.json"
test "$(curl -s -X POST --data-binary @"$fixture/edit.json" -o /dev/null -w '%{http_code}' "${url}message")" = 409
test "$(git rev-parse HEAD)" = "$before"
curl -fsS -H "X-Git-Shelf-Review: $token" --data-binary @"$fixture/edit.json" "${url}message" > "$fixture/saved.json"
edited=$(git rev-parse HEAD)
test "$edited" != "$before"
test "$(git rev-parse HEAD^{tree})" = "$(git rev-parse "$before^{tree}")"
test "$(git log -1 --format=%s)" = 'Edited subject'
git diff > "$fixture/unstaged-after"
git diff --cached > "$fixture/staged-after"
cmp "$fixture/unstaged" "$fixture/unstaged-after"
cmp "$fixture/staged" "$fixture/staged-after"
test "$(cat untracked)" = keep
test "$(curl -s -H "X-Git-Shelf-Review: $token" --data-binary @"$fixture/edit.json" -o /dev/null -w '%{http_code}' "${url}message")" = 409
kill "$(cat "$fixture/viewer.pid")"
# An older commit can be edited without losing its descendants or their messages.
git add example.rs
git commit -qm 'Newer commit' -m 'Preserve this body'
git show -s --format=%B HEAD > "$fixture/newer-message"
tree=$(git rev-parse HEAD^{tree})
"$g" open "$edited" > /dev/null
url=$(cat "$fixture/url")
token=/${url#http://*/}
node -e 'console.log(JSON.stringify({sha:process.argv[1],message:"Edited ancestor"}))' "$edited" > "$fixture/edit.json"
curl -fsS -H "X-Git-Shelf-Review: $token" --data-binary @"$fixture/edit.json" "${url}message" > "$fixture/saved.json"
test "$(git rev-parse HEAD^{tree})" = "$tree"
test "$(git log -1 --format=%s HEAD^)" = 'Edited ancestor'
git show -s --format=%B HEAD > "$fixture/newer-message-after"
cmp "$fixture/newer-message" "$fixture/newer-message-after"
git commit --allow-empty -qm 'Concurrent change'
node -e 'const fs=require("fs"); console.log(JSON.stringify({sha:JSON.parse(fs.readFileSync(process.argv[1])).raw.split("\0")[0],message:"Stale edit"}))' "$fixture/saved.json" > "$fixture/edit.json"
test "$(curl -s -H "X-Git-Shelf-Review: $token" --data-binary @"$fixture/edit.json" -o "$fixture/error" -w '%{http_code}' "${url}message")" = 409
grep -q 'Branch changed' "$fixture/error"
kill "$(cat "$fixture/viewer.pid")"
# A commit opened from another checkout edits only its owning worktree's branch.
current=$(git rev-parse HEAD)
git worktree add -qb owning "$fixture/other"
git -C "$fixture/other" commit --allow-empty -qm 'Other worktree'
other=$(git -C "$fixture/other" rev-parse HEAD)
"$g" open "$other" > /dev/null
url=$(cat "$fixture/url")
token=/${url#http://*/}
node -e 'console.log(JSON.stringify({sha:process.argv[1],message:"Edited in owning worktree"}))' "$other" > "$fixture/edit.json"
curl -fsS -H "X-Git-Shelf-Review: $token" --data-binary @"$fixture/edit.json" "${url}message" > /dev/null
test "$(git rev-parse HEAD)" = "$current"
test "$(git -C "$fixture/other" log -1 --format=%s)" = 'Edited in owning worktree'
kill "$(cat "$fixture/viewer.pid")"
# Signing uses Git's configured signer; a failed signer cannot move the branch.
git config commit.gpgsign true
git config gpg.program false
"$g" open HEAD > /dev/null
url=$(cat "$fixture/url")
token=/${url#http://*/}
node -e 'console.log(JSON.stringify({sha:process.argv[1],message:"Signed edit"}))' "$current" > "$fixture/edit.json"
test "$(curl -s -H "X-Git-Shelf-Review: $token" --data-binary @"$fixture/edit.json" -o /dev/null -w '%{http_code}' "${url}message")" = 409
test "$(git rev-parse HEAD)" = "$current"
ssh-keygen -q -t ed25519 -N '' -f "$fixture/signing"
git config gpg.format ssh
git config user.signingkey "$fixture/signing"
printf 'test@example.invalid %s\n' "$(cat "$fixture/signing.pub")" > "$fixture/signers"
git config gpg.ssh.allowedSignersFile "$fixture/signers"
curl -fsS -H "X-Git-Shelf-Review: $token" --data-binary @"$fixture/edit.json" "${url}message" > /dev/null
git verify-commit HEAD > "$fixture/signature" 2>&1
kill "$(cat "$fixture/viewer.pid")"
# Local commits open even when the checkout has no registered shelf project.
SHELF_RESULT=fail "$g" open HEAD > "$fixture/output"
grep -q 'Opened commit HEAD' "$fixture/output"
kill "$(cat "$fixture/viewer.pid")"
# Saved reviews work without a local Git object and keep their comments/message.
export SHELF_REVIEW="$fixture/shelf.json"
node - "$SHELF_REVIEW" <<'JS'
const fs = require('fs');
const sha = '1234567890abcdef1234567890abcdef12345678';
fs.writeFileSync(process.argv[2], JSON.stringify({ok:true, sha, raw_commit:'private stored commit', review:{sha, message:'Saved subject\n\nUpdated review body <script>', author:'Reviewer', email:'review@example.invalid', authored_at:'2026-12-04T12:00:00Z', patch:'diff --git a/saved.rs b/saved.rs\n--- a/saved.rs\n+++ b/saved.rs\n@@ -1 +1 @@\n-old\n+saved\n'}, comments:[{id:'comment', author:'Sam', body:'Keep <script> as text', location:{file:'saved.rs',side:'new',line:1}}]}));
JS
if git cat-file -e 12345678 2>/dev/null; then exit 1; fi
before=$(git rev-parse HEAD)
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
    grep -q 'Opened commit 12345678' "$fixture/output"
    url=$(cat "$fixture/url")
    curl -fsS "${url}commit.json" > "$fixture/commit.json"
    jq -e '.review.message=="Saved subject\n\nUpdated review body <script>" and (.review.patch | contains("+saved")) and .comments[0].body=="Keep <script> as text" and .edit_error!=null and (has("raw_commit") | not)' "$fixture/commit.json" >/dev/null
    token=/${url#http://*/}
    test "$(curl -s -H "X-Git-Shelf-Review: $token" --data-binary @"$fixture/edit.json" -o "$fixture/error" -w '%{http_code}' "${url}message")" = 409
    grep -q 'saved on the shelf' "$fixture/error"
    test "$(git rev-parse HEAD)" = "$before"
    kill "$(cat "$fixture/viewer.pid")"
done
if OPENER_RESULT=fail "$g" open 12345678 > "$fixture/output" 2>&1; then exit 1; fi
grep -q 'Could not open the commit' "$fixture/output"
if kill -0 "$(cat "$fixture/viewer.pid")" 2>/dev/null; then exit 1; fi
unset SHELF_REVIEW
for result in fail missing; do
    if OPENER_RESULT=$result "$g" open HEAD > "$fixture/output" 2>&1; then exit 1; fi
    grep -q 'Could not open the commit' "$fixture/output"
    if kill -0 "$(cat "$fixture/viewer.pid")" 2>/dev/null; then exit 1; fi
done
if "$g" open deadbeef > "$fixture/output" 2>&1; then exit 1; fi
echo 'PASS: local/shelved browser handoff with and without a terminal, saved comments, commit editing, dirty files, descendants, owning worktree, stale saves, and failed-open cleanup'
