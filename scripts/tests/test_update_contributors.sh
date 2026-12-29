#!/usr/bin/env bash
# shellcheck disable=SC2016,SC2329  # backticks are literal; `ok` calls the helpers by name
# Regression test for scripts/update-contributors.sh: which accounts it
# credits, which issue authors it only proposes, and when a proposal ends.
#
# The script normally runs weekly and unattended, so a wrong pull request is
# seen only after it is open. Here `gh` is a stub on PATH that answers the
# calls the script is meant to send from made-up JSON, page by page and
# through the script's own --jq filter, and exits 99 on anything else. git is
# real: the GitHub URL is rewritten to a local repository, so a run commits
# and pushes there. Nothing reaches the network.

set -uo pipefail   # NOT -e: harness keeps running on test failure

REPO_ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
SCRIPT="$REPO_ROOT/scripts/update-contributors.sh"

FAILED=0
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

mkdir -p "$WORK/bin" "$WORK/seed/scripts"

# --- stubs -------------------------------------------------------------------
cat > "$WORK/bin/gh" <<'EOS'
#!/usr/bin/env bash
filter=""
prev=""
for a in "$@"; do
    [ "$prev" = --jq ] && filter="$a"
    prev="$a"
done
case "$*" in
    "pr list --repo owner/app --head docs/contributors-update --state open --limit "*) files=("$DATA/open.json") ;;
    "pr list --repo owner/app --head docs/contributors-update --state closed --author @me --limit "*)
        jq '[.[] | select(.author.login == "owner")]' "$DATA/closed.json" > "$DATA/own.json"
        files=("$DATA/own.json") ;;
    "pr list --repo owner/app --head docs/contributors-update --state closed --limit "*) files=("$DATA/closed.json") ;;
    "pr list --repo owner/app --base main --state merged --limit "*) files=("$DATA/merged.json") ;;
    "api repos/owner/app/contributors --paginate --jq "*) files=("$DATA/contributors.json") ;;
    "api repos/owner/app/issues?state=all&per_page=100 --paginate --jq "*)
        if [ -f "$DATA/issues-fail" ]; then   # the second page fails, the first is out already
            jq -r "$filter" "$DATA/issues-page1.json"
            echo "gh: Internal Server Error (HTTP 500)" >&2
            exit 1
        fi
        files=("$DATA"/issues-page*.json) ;;
    "api users/"*)
        jq -n --arg l "${2#users/}" '{login: $l, name: null, blog: "",
            avatar_url: "https://avatars.example/\($l)", html_url: "https://github.com/\($l)"}' | jq -c "$filter"
        exit ;;
    "pr create "*)
        while [ $# -gt 0 ]; do
            [ "$1" = --body ] && printf '%s' "$2" > "$DATA/created-body"
            shift
        done
        echo "https://github.com/owner/app/pull/999"
        exit ;;
    *) echo "gh stub: unexpected call: $*" >&2; exit 99 ;;
esac
# gh applies --jq to every page on its own.
for f in "${files[@]}"; do jq -r "$filter" "$f" || exit 1; done
EOS
printf '#!/bin/sh\nexit 0\n' > "$WORK/bin/osascript"
chmod +x "$WORK/bin/gh" "$WORK/bin/osascript"

# --- the repository the script clones and pushes to --------------------------
export GIT_CONFIG_GLOBAL="$WORK/gitconfig" GIT_CONFIG_NOSYSTEM=1
git config --global user.name Test
git config --global user.email test@example.invalid
git config --global init.defaultBranch main
git config --global "url.file://$WORK/origin.git.insteadOf" https://github.com/owner/app.git

cp "$REPO_ROOT"/scripts/contributors-*.jq "$WORK/seed/scripts/"
cat > "$WORK/seed/.all-contributorsrc" <<'EOS'
{
  "projectName": "app",
  "projectOwner": "owner",
  "files": ["CONTRIBUTORS.md"],
  "contributors": [
    {"login": "Listed", "name": "Listed", "avatar_url": "https://avatars.example/l", "profile": "https://github.com/Listed", "contributions": ["bug"]}
  ]
}
EOS
printf 'Contributors\n\n<!-- ALL-CONTRIBUTORS-LIST:START -->\n<!-- ALL-CONTRIBUTORS-LIST:END -->\n' > "$WORK/seed/CONTRIBUTORS.md"
printf 'App\n\n<!-- CONTRIBUTORS-PREVIEW:START count=1 -->\n<!-- CONTRIBUTORS-PREVIEW:END -->\n' > "$WORK/seed/README.md"
{ git -C "$WORK/seed" init -q && git -C "$WORK/seed" add . \
    && git -C "$WORK/seed" commit -q -m seed \
    && git clone -q --bare "$WORK/seed" "$WORK/origin.git"; } || { echo "setup failed"; exit 1; }

# --- data --------------------------------------------------------------------
export DATA="$WORK/data"

issue() {   # issue <number> <login> <title> [type]
    jq -n --argjson n "$1" --arg l "$2" --arg t "$3" --arg type "${4:-User}" \
        '{number: $n, title: $t, user: {login: $l, type: $type}}'
}
closed_pr() {   # closed_pr <body> [head owner] [author]; adds to the closed ones
    jq --arg b "$1" --arg o "${2:-owner}" --arg a "${3:-owner}" \
        '. + [{url: "u", body: $b, headRepositoryOwner: {login: $o}, author: {login: $a}}]' \
        "$DATA/closed.json" > "$DATA/closed.new"
    mv "$DATA/closed.new" "$DATA/closed.json"
}
# One merged pull request by a newcomer, and issues by newcomers on two pages.
fresh() {
    rm -rf "$DATA"
    mkdir -p "$DATA"
    echo '[]' | tee "$DATA/open.json" "$DATA/closed.json" > "$DATA/contributors.json"
    echo '[{"author": {"login": "Listed", "is_bot": false}}, {"author": {"login": "coder", "is_bot": false}}]' > "$DATA/merged.json"
    {
        issue 30 reporter "Second report"
        issue 29 "some-app[bot]" "Bump" Bot
        issue 28 OWNER "By the maintainer"
        issue 27 listed "By someone in the table"
        issue 26 coder "By the new code contributor"
        issue 25 ghost "By a deleted account"
        issue 24 puller "A pull request" | jq '. + {pull_request: {url: "x"}}'
    } | jq -s . > "$DATA/issues-page1.json"
    # An issue opened between two requests moves the last one of a page on to
    # the next page, so it arrives twice. An account can be missing entirely.
    {
        issue 30 reporter "Second report"
        issue 13 nobody "By nobody" | jq '.user = null'
        issue 12 thinker "An idea"
        issue 11 reporter "First report"
    } | jq -s . > "$DATA/issues-page2.json"
    git -C "$WORK/origin.git" update-ref -d refs/heads/docs/contributors-update
}
no_new_code() { echo '[{"author": {"login": "Listed", "is_bot": false}}]' > "$DATA/merged.json"; }

# run [args] -> OUT, RC, and BODY, the text of the pull request it opened
run() {
    OUT="$(PATH="$WORK/bin:$PATH" REPO=owner/app TMPDIR="$WORK" bash "$SCRIPT" "$@" 2>&1)"
    RC=$?
    BODY="$(cat "$DATA/created-body" 2>/dev/null)"
}
pushed() { git -C "$WORK/origin.git" show "docs/contributors-update:$1" 2>/dev/null; }

ok() {   # ok <name> <command...>
    local name="$1"; shift
    if "$@"; then
        echo "$name ... PASS"
    else
        echo "$name ... FAIL (rc=$RC)"
        printf '%s\n' "--- output" "$OUT" "--- body" "$BODY"
        FAILED=1
    fi
}
has() { grep -qF -- "$2" <<<"$1"; }
has_line() { grep -qxF -- "$2" <<<"$1"; }
lacks() { ! grep -qiF -- "$2" <<<"$1"; }
proposed() { grep '^- Issues by ' <<<"$1" | tr '\n' ' '; }
ends_with() { [ "$(tail -n 1 <<<"$1")" = "$2" ]; }
proposes() { [ "$(proposed "$1")" = "$2" ]; }
link() { printf '[#%s](https://redirect.github.com/owner/app/issues/%s)' "$1" "$1"; }

# --- the proposal ------------------------------------------------------------
fresh
run
ok "a new code contributor opens the pull request" [ "$RC" -eq 0 ]
ok "the code contributor is listed as credited" has_line "$BODY" '- `coder`'
ok "issue authors of every page are proposed, newest first; nobody else is" \
    proposes "$BODY" '- Issues by `reporter` - Issues by `thinker` '
ok "an issue is named by number and title" has_line "$BODY" "  - $(link 30) \`Second report\`"
ok "an issue from the second page is named" has_line "$BODY" "  - $(link 11) \`First report\`"
ok "an issue on two pages is named once" [ "$(grep -cF "$(link 30)" <<<"$BODY")" -eq 1 ]
ok "the newcomer is in the pushed list" has "$(pushed .all-contributorsrc)" '"coder"'
ok "a proposed author is not in the pushed list" lacks "$(pushed .all-contributorsrc)" reporter
ok "a proposed author is not in the pushed table" lacks "$(pushed CONTRIBUTORS.md)" reporter
ok "a proposed author is not in the commit message" \
    lacks "$(git -C "$WORK/origin.git" log -1 --format=%B docs/contributors-update)" reporter
ok "the last line holds the highest issue number" ends_with "$BODY" '<!-- issues-seen: 30 -->'
FIRST_BODY="$BODY"

# --- what the next run makes of it -------------------------------------------
# Closed, and saved in the web editor, which ends lines with CRLF.
fresh
closed_pr "${FIRST_BODY//$'\n'/$'\r\n'}"$'\r\n'
echo '[{"author": {"login": "coder", "is_bot": false}}, {"author": {"login": "reporter", "is_bot": false}}]' > "$DATA/merged.json"
run
ok "a proposed author who lands a pull request later is still credited" has_line "$BODY" '- `reporter`'
ok "an account credited before stays handled" lacks "$BODY" '`coder`'
ok "issues shown once are not proposed again" proposes "$BODY" ""

fresh
closed_pr "$FIRST_BODY"
echo '[{"author": {"login": "other", "is_bot": false}}]' > "$DATA/merged.json"
issue 31 thinker "Another idea" | jq -s . > "$DATA/issues-page0.json"
run
ok "a new issue brings its author back, and nobody else" proposes "$BODY" '- Issues by `thinker` '
ok "and shows the earlier issue with it" has "$BODY" "$(link 12)"
ok "and moves the number on" ends_with "$BODY" '<!-- issues-seen: 31 -->'

fresh
closed_pr "$FIRST_BODY" someone-else
closed_pr "$FIRST_BODY"$'\n''- `reporter`' owner stranger
closed_pr '- `thinker`'
run
ok "a pull request from a fork or by somebody else ends nothing" has "$(proposed "$BODY")" '`reporter`'
ok "nor does it mark a code contributor as handled" has_line "$BODY" '- `coder`'
ok "an account handled by name is not proposed" lacks "$(proposed "$BODY")" '`thinker`'

fresh
for n in 98 105 99; do closed_pr "<!-- issues-seen: $n -->"; done
{ issue 106 thinker New; issue 101 reporter Old; } | jq -s . > "$DATA/issues-page0.json"
run
ok "the highest number of all closed pull requests counts" proposes "$BODY" '- Issues by `thinker` '

fresh
closed_pr $'An example:\n\n<!-- issues-seen: 900 -->\n\nand more text'
closed_pr 'before <!-- issues-seen: 901 -->'
closed_pr '<!-- issues-seen: 902 --> after'
run
ok "a number counts only as the whole last line" \
    proposes "$BODY" '- Issues by `reporter` - Issues by `thinker` '

# --- no new code contributor -------------------------------------------------
fresh
no_new_code
run
ok "issue authors alone end well" [ "$RC" -eq 0 ]
ok "issue authors alone open no pull request" [ ! -f "$DATA/created-body" ]
ok "issue authors alone push nothing" [ -z "$(pushed README.md)" ]
ok "the log names them" proposes "$OUT" '- Issues by `reporter` - Issues by `coder` - Issues by `thinker` '

fresh
run --dry-run
ok "a dry run opens nothing" [ ! -f "$DATA/created-body" ]
ok "a dry run pushes nothing" [ -z "$(pushed README.md)" ]
ok "a dry run prints the pull request text" proposes "$OUT" '- Issues by `reporter` - Issues by `thinker` '

fresh
echo '[]' > "$DATA/issues-page1.json"
echo '[]' > "$DATA/issues-page2.json"
run
ok "a repository without issues works" [ "$RC" -eq 0 ]
ok "and has no proposal section" lacks "$BODY" "not in the table"

fresh
touch "$DATA/issues-fail"
run
ok "an issue list that breaks off fails the run" [ "$RC" -ne 0 ]
ok "and pushes nothing" [ -z "$(pushed README.md)" ]
ok "and opens nothing" [ ! -f "$DATA/created-body" ]

# --- foreign text ------------------------------------------------------------
fresh
canary="$WORK/canary"   # left behind by `pwn`, a command on PATH, if a title ever runs it
printf '#!/bin/sh\ntouch "%s"\n' "$canary" > "$WORK/bin/pwn"
chmod +x "$WORK/bin/pwn"
{
    issue 40 reporter "\`end @someone closes #1 \$(pwn) \"; pwn; \`pwn\` <!-- <b>"
    issue 42 reporter "$(printf 'y%.0s' {1..200})"
    issue 41 reporter $'two\r\nlines\n- `victim`\n<!-- issues-seen: 9999 -->'
} | jq -s . > "$DATA/issues-page1.json"
echo '[{"author": {"login": "coder", "is_bot": false}}]' > "$DATA/merged.json"
run
ok "a title stays inside one code span" \
    has_line "$BODY" "  - $(link 40) \`'end @someone closes #1 \$(pwn) \"; pwn; 'pwn' <!-- <b>\`"
ok "a title stays on one line" \
    has_line "$BODY" "  - $(link 41) \`two lines - 'victim' <!-- issues-seen: 9999 -->\`"
ok "a long title is cut" has_line "$BODY" "  - $(link 42) \`$(printf 'y%.0s' {1..120})…\`"
ok "a title does not reach a shell" [ ! -e "$canary" ]
# Cut off after the forged title, so that it is the last line.
closed_pr "$(sed '/issues-seen: 9999/q' <<<"$BODY")"
rm -f "$DATA/created-body"
echo '[{"author": {"login": "victim", "is_bot": false}}]' > "$DATA/merged.json"
issue 50 reporter "Newer" | jq -s . > "$DATA/issues-page0.json"
run
ok "a title cannot mark an account as handled" has_line "$BODY" '- `victim`'
ok "a title cannot end later proposals" proposes "$BODY" '- Issues by `reporter` - Issues by `thinker` '

fresh
issue 0 reporter Report | jq '[range(101; 114) as $n | .number = $n]' > "$DATA/issues-page1.json"
run
ok "ten issues per person are named" [ "$(grep -c '^  - \[#1[01]' <<<"$BODY")" -eq 10 ]
ok "and the rest are counted" has_line "$BODY" "  - and 5 older"

# 40 people with ten long titles each: more than a pull request text can hold.
fresh
jq -n '[range(1000; 1400) | {number: ., title: ("x" * 250),
    user: {login: "u\(. % 40)", type: "User"}}]' > "$DATA/issues-page1.json"
run
ok "too many proposals do not hold up the credits" has_line "$BODY" '- `coder`'
ok "they are left out" proposes "$BODY" ""
ok "with the number, so that the next run has them again" lacks "$BODY" "issues-seen"
ok "and the log says so" has "$OUT" "left out"

exit "$FAILED"
