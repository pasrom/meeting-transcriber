#!/bin/bash
# Regression test: on a pull request the `analyze` job still builds, and only
# its `swiftlint analyze` pass waits for the merge.
#
# The reasoning lives in the `analyze` job's comment in ci.yml. What this pins:
#
# - The pass is skipped on pull requests and runs on every other trigger. The
#   condition is compared byte for byte, as in test_required_checks_fail_closed.sh,
#   so a near-miss that also skips it on a push to `main` is refused.
# - The xcodebuild build carries no condition. It is the only xcodebuild build a
#   pull request gets and it feeds the type-check report, so gating it together
#   with the pass would drop both from pull requests without anything going red.
# - A push to `main` triggers the workflow, and the stable-tag ruleset requires
#   `analyze`. With the pass skipped on pull requests, a push or a manual
#   dispatch is what runs it on a commit a release is cut from.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
# shellcheck source=../lib/ci-yaml.sh
source "$ROOT/scripts/lib/ci-yaml.sh"
CI="$ROOT/.github/workflows/ci.yml"
FAILED=0
PASSED=0

ok()  { echo "$1 ... PASS"; PASSED=$(( PASSED + 1 )); }
bad() { echo "$1 ... FAIL: $2"; FAILED=1; }

want_pass="github.event_name != 'pull_request'"
got="$(ci_step_condition_for_run "$CI" analyze "swiftlint analyze --strict")"
if [ "$got" = "$want_pass" ]; then
    ok "analyze: the swiftlint pass is skipped on pull requests only"
else
    bad "analyze: swiftlint pass" "expected the condition \`$want_pass\`, found \`${got:-no such step}\`"
fi

got="$(ci_step_condition_for_run "$CI" analyze "xcodebuild -scheme MeetingTranscriber")"
if [ "$got" = "__NO_CONDITION__" ]; then
    ok "analyze: the xcodebuild build runs on every trigger"
else
    bad "analyze: xcodebuild build" "expected no condition, found \`${got:-no such step}\`"
fi

# The `branches:` list of the `push:` trigger, read from the `on:` block with
# any trailing comment removed. Only the one-line `[a, b]` form is read; any
# other form fails here, which is the safe direction.
push_branches="$(awk '/^on:/ { on = 1; next } on && /^[^[:space:]#]/ { on = 0 }
    on && /^  push:/ { p = 1; next } on && /^  [a-z_]+:/ { p = 0 }
    on && p && /^    branches:/ { sub(/[[:space:]]+#.*/, ""); print }' "$CI")"
if printf '%s\n' "$push_branches" | grep -qE "[[, ][\"']?main[\"']?[], ]"; then
    ok "ci.yml runs on a push to \`main\`"
else
    bad "ci.yml" "no push trigger for \`main\`, so the analyzer pass, which pull requests skip, would run nowhere before a release: \`${push_branches:-none}\`"
fi

if jq -e '[.rules[] | select(.type == "required_status_checks") | .parameters.required_status_checks[].context] | index("analyze") != null' \
    "$ROOT/.github/tag-ruleset.json" >/dev/null; then
    ok "tag-ruleset.json requires \`analyze\`"
else
    bad "tag-ruleset.json" "does not require \`analyze\`, so a stable tag could be pushed on a commit whose analyzer pass failed or never ran"
fi

echo
if [ "$FAILED" -eq 0 ]; then
    echo "$PASSED checks passed"
else
    echo "Some checks FAILED."
fi
exit "$FAILED"
