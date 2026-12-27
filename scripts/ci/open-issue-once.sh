#!/usr/bin/env bash
# Opening an issue from a scheduled check, once. Sourced by the weekly checks
# in scripts/ci/; the caller may set DRY_RUN=true before.

# Explicit target repo: `gh` otherwise infers it from the git remote, which
# fails the moment this runs anywhere but inside a checkout. CI always sets it.
#
# Expanded as `${repo_args[@]+...}` at both use sites, not plain `${repo_args[@]}`:
# under `set -u` bash 3.2 treats an empty array as unset and aborts, and 3.2 is
# what macOS still ships as /bin/bash. CI runs bash 5, so the naive form would
# have worked there and broken only the documented local --dry-run.
repo_args=()
[[ -n "${GITHUB_REPOSITORY:-}" ]] && repo_args=(--repo "$GITHUB_REPOSITORY")

warn() { echo "::warning::$*"; }

# open_issue NAME TITLE BODY, unless one with that title is open. The title is
# the dedup key, so it names the subject and never a version or a date: the
# issue is "this pin is behind", not "behind that specific version". Warns and
# returns 1 when the issues could not be read or the new one not be opened; the
# caller decides whether that fails the run.
open_issue() {
    local name="$1" title="$2" body="$3"
    local existing
    # An unanswered list must not read as "none open".
    existing="$(gh issue list ${repo_args[@]+"${repo_args[@]}"} --state open --limit 1000 --json number,title \
        --jq "[.[] | select(.title == \"$title\") | .number] | first // empty")" \
        || { warn "$name: the open issues could not be read, nothing opened"; return 1; }
    if [[ -n "$existing" ]]; then
        echo "$name: issue #$existing is already open, leaving it alone"
        return 0
    fi

    if [[ "${DRY_RUN:-false}" == "true" ]]; then
        echo "--- would open issue: $title"
        echo "$body"
        return 0
    fi

    gh issue create ${repo_args[@]+"${repo_args[@]}"} --title "$title" --body "$body" \
        || { warn "$name: the issue could not be opened"; return 1; }
}
