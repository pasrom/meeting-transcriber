#!/usr/bin/env bash
# Which job the app made for a recording it recovered. A recovered recording
# keeps the title of its meeting where that is known, so the title does not
# tell; the pipeline event log does. Pure apart from the file it is pointed at;
# tested by scripts/tests/test_recovered_job.sh.
#
# Source this, don't execute it. Needs jq.

# _recovered_events <pipeline_log.jsonl>: "<job id><TAB><recording stem>" per
# recovered recording, oldest first. A line cut off by a kill is skipped.
_recovered_events() {
    [ -f "$1" ] || return 0
    jq -rR 'fromjson? | select(.event == "recovered") | "\(.job_id)\t\(.recording // "")"' "$1"
}

# recovered_job_id <pipeline_log.jsonl> <recording stem>: the job of that
# recording's latest recovery. Prints nothing and returns 1 without one.
recovered_job_id() {
    local id
    id="$(_recovered_events "$1" | awk -F'\t' -v s="$2" '$2 == s { id = $1 } END { print id }')"
    [ -n "$id" ] || return 1
    echo "$id"
}

# menu_title_rows <title> <menu>: how many rows of `gui-drive menu` output are a
# job's title row. The whole row, so a button that contains the title is none.
menu_title_rows() {
    awk -v row="item=$1" '$0 == row || $0 == row " disabled" { n++ } END { print n + 0 }' <<<"$2"
}

# menu_gained_job <title> <menu before> <menu after>: the menu lists exactly one
# more job of that title than before. Titles repeat and a row names no job, so
# a row alone proves nothing. An empty menu before is one that could not be read.
menu_gained_job() {
    [ -n "$2" ] && [ "$(menu_title_rows "$1" "$3")" -eq $(( $(menu_title_rows "$1" "$2") + 1 )) ]
}

# is_recovered_job <pipeline_log.jsonl> <job id>: 0 for a job the app made for
# a recovered recording, whichever one, 1 for any other. 2 when the log is not
# there: that is no answer, and a caller must not take it for "not recovered".
is_recovered_job() {
    [ -n "$2" ] || return 1
    [ -f "$1" ] || return 2
    [ -n "$(_recovered_events "$1" | awk -F'\t' -v j="$2" '$1 == j { print "yes"; exit }')" ]
}
