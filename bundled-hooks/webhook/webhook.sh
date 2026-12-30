#!/bin/sh
# Sends a finished recording or finished notes to a web address of yours. What is
# sent, settings and installation: README.md next to this file.
hook='webhook'

# --- common: the same lines in every hook, compared by the tests ---
set -eu
umask 077
# Only what comes with macOS, and the same everywhere.
PATH=/usr/bin:/bin:/usr/sbin:/sbin
LC_ALL=C
export PATH LC_ALL

# Messages never hold a title, a file name or a text from a meeting.
fail() {
    printf '%s: %s\n' "$hook" "$1" >&2
    exit 1
}

# read_text: puts standard input into $given. By the shell alone, without another program.
read_text() {
    given=
    while IFS= read -r line || [ -n "$line" ]; do
        given=$given$line$newline
    done
}
newline='
'

# The app has settings of its own for a hook that comes with it, and hands them over on
# descriptor 3. It says so with a variable, as an open descriptor alone means nothing. They can
# hold a secret, so this comes before the first program is started: none gets any of it.
from_app=no
instance=
# yes for a trial the user asked for in the app: marked as one, and not remembered.
testing=no
# A variable that came with the environment would go on to every program.
unset given line value name url folder secret secret_file secret_keychain
if [ -n "${MEETING_TRANSCRIBER_HOOK_SETTINGS_FD+set}" ]; then
    from_app=yes
    [ "$MEETING_TRANSCRIBER_HOOK_SETTINGS_FD" = 3 ] ||
        fail "the app hands over settings in a way this hook does not know"
    unset MEETING_TRANSCRIBER_HOOK_SETTINGS_FD
    given=
    { read_text <&3; } 2>/dev/null || :
    [ -n "$given" ] || fail "the app handed over no settings"
    exec 3<&-
fi

work=$(mktemp -d "${TMPDIR:-/tmp}/$hook.XXXXXXXX") || fail "cannot make a temporary folder"
trap 'rm -rf "$work"' EXIT
trap 'exit 1' HUP INT TERM
cat >"$work/event.json"

# A field of the event. One that is null or not there gives an empty string.
field() {
    if value=$(plutil -extract "$1" raw -o - "$work/event.json" 2>/dev/null); then
        printf '%s\n' "$value"
    fi
}

# While the contract starts with 0, a new second number can change what a field means.
event=$(field event)
version=$(field hook_api_version)
[ -n "$event" ] && [ -n "$version" ] || fail "standard input holds no event of Meeting Transcriber"
case $version in
0.1.*) ;;
*) fail "this hook is made for hook_api_version 0.1, and the app sends another: look for a newer hook" ;;
esac
event_id=$(field event_id)
[ -n "$event_id" ] || fail "the event has no event_id"

trim() {
    text=${1#"${1%%[![:space:]]*}"}
    printf '%s\n' "${text%"${text##*[![:space:]]}"}"
}

# private FILE NAME: refuses a file that others can read or change.
private() {
    [ -f "$1" ] && [ -r "$1" ] || fail "$2 is not there, or cannot be read"
    case $(stat -Lf '%u %Lp' "$1") in
    "$(id -u) 600" | "$(id -u) 400") ;;
    *) fail "$2 has to be yours, and closed to others: chmod 600" ;;
    esac
}

# For a value that makes no sense. It cannot be known what was meant as a comment.
hint='a comment needs a line of its own'

# Reads lines like "name = value" and gives each to setting(), which every hook has.
# They are data: nothing in them is run. They come from the app or from a file, never both.
read_settings() {
    if [ "$from_app" = no ]; then
        settings=$HOME/.config/meeting-transcriber-hooks/$hook.conf
        private "$settings" "the settings file $settings"
        read_text <"$settings"
    fi
    number=0
    seen='='
    # Not from a here-document, which this shell puts into a file.
    while [ -n "$given" ]; do
        line=$(trim "${given%%"$newline"*}")
        given=${given#*"$newline"}
        number=$((number + 1))
        case $line in
        '' | '#'*) continue ;;
        "$(printf '\357\273\277')"*)
            fail "the settings begin with a byte order mark: save them as UTF-8 without BOM" ;;
        *=*) ;;
        *) fail "line $number of the settings is not like: name = value" ;;
        esac
        value=$(trim "${line#*=}")
        case $value in
        \"*\" | \'*\') fail "line $number of the settings has quotes around the value: leave them out" ;;
        esac
        name=$(trim "${line%%=*}")
        if [ "$from_app" = yes ]; then
            # A second address would get the secret of the first.
            case $seen in *"=$name="*) fail "line $number of the settings has a name that was there before" ;; esac
            seen="$seen$name="
        fi
        case $from_app:$name in
        yes:instance) set_instance "$value" ;;
        yes:test) testing=$(yes_or_no "$value") ;;
        *) setting "$name" "$value" ;;
        esac
    done
    [ "$from_app" = no ] || [ -n "$instance" ] || fail "the app handed over no instance"
}

# For an event this hook does nothing with. In a trial that must not look like a success.
ignore_event() {
    if [ "$from_app" = yes ]; then read_settings; fi
    [ "$testing" = no ] || fail "a test needs an event this hook is made for"
    exit 0
}

# The app can have the same hook several times. Each remembers for itself what it has done.
set_instance() {
    case $1 in
    *[!0-9A-Fa-f-]* | *-*-*-*-*-*) ;;
    ????????-????-????-????-????????????) instance=$1 && return ;;
    esac
    fail "line $number of the settings has no UUID as instance"
}

unknown_setting() { fail "line $number of the settings has a name this hook does not know"; }

yes_or_no() {
    case $1 in
    yes | no) printf '%s\n' "$1" ;;
    *) fail "line $number of the settings has to say yes or no ($hint)" ;;
    esac
}

# What was done for which event is kept as files, named after a checksum of the event_id
# and empty, or with a number in them. The app can send the same event twice.
done_file() {
    sum=$(printf '%s\n' "$event_id $1" | shasum -a 256)
    printf '%s\n' "$HOME/.local/state/meeting-transcriber-hooks/$hook${instance:+-$instance}/${sum%% *}"
}

is_done() { [ -f "$(done_file "$1")" ]; }

# remember NAME [NUMBER]
remember() {
    file=$(done_file "$1")
    { mkdir -p "${file%/*}" && printf '%s' "${2:-}" >"$file"; } 2>/dev/null ||
        fail "it is done, but cannot be noted in ~/.local/state/meeting-transcriber-hooks"
}

# From here to its end, a run is the only one of this hook, should it have been added
# twice. The system gives the lock back when the run ends, however it ends. Perl comes
# with macOS and is what shasum is written in; lockf cannot do this on macOS 14.
lock_run() {
    command -v perl >/dev/null || fail "perl is missing, which this hook needs and macOS should have"
    lock=$(done_file lock)
    lock=${lock%/*}/lock
    { mkdir -p "${lock%/*}" && : >>"$lock"; } 2>/dev/null ||
        fail "cannot write into ~/.local/state/meeting-transcriber-hooks"
    exec 9>>"$lock"
    perl -e 'flock(STDIN, 2) or exit 1' <&9 2>/dev/null || fail "cannot lock $lock"
}

# copy_of NAME: the copy the app made, relative to the folder the hook starts in.
copy_of() {
    copy=$(field "$1.input_path")
    [ -n "$copy" ] || fail "the app made no copy of the $1"
    case $copy in
    input/ | input/. | input/.. | input/*/*) fail "the copy of the $1 is not in the folder input" ;;
    input/*) ;;
    *) fail "the copy of the $1 is not in the folder input" ;;
    esac
    [ -f "$copy" ] && [ -r "$copy" ] && [ ! -L "$copy" ] || fail "the copy of the $1 is not there"
    printf '%s\n' "$copy"
}
# --- end of common ---

begun=$(date +%s)
# Seconds between the tries.
waits='2 5 15 30 60 60 60'
# Seconds to connect, seconds without progress, which is also how long the server may
# think, and seconds for everything together: the app gives a hook ten minutes. A long
# transcript on a slow line may take as much of them as it needs.
connect_limit=10
stall_limit=30
time_limit=570

url=
secret=
secret_file=
secret_keychain=
send_notes=no
send_transcript=no
setting() {
    case $1 in
    url) url=$2 ;;
    secret)
        # Never in a file with settings.
        [ "$from_app" = yes ] || unknown_setting
        [ -n "$2" ] || fail "the secret is empty"
        secret=$2
        ;;
    secret_file) secret_file=$2 ;;
    secret_keychain) secret_keychain=$2 ;;
    notes) send_notes=$(yes_or_no "$2") ;;
    transcript) send_transcript=$(yes_or_no "$2") ;;
    *) unknown_setting ;;
    esac
}
case $event in
notes.finished | recording.finished) ;;
*) ignore_event ;;
esac
read_settings

# https, or http to this Mac.
case $url in
*[[:space:][:cntrl:]\"\\]*) fail "url in the settings has a character that is not allowed ($hint)" ;;
https://*) protocol=https ;;
http://*) protocol=http ;;
*) fail "url in the settings has to start with https://" ;;
esac
host=${url#*://}
host=${host%%[/?#]*}
case $host in
'') fail "url in the settings names no host" ;;
*@*) fail "url in the settings holds a user name: use secret_file or secret_keychain" ;;
esac
if [ "$protocol" = http ]; then
    case $host in
    localhost | 127.0.0.1 | '[::1]') port= ;;
    localhost:* | 127.0.0.1:*) port=${host#*:} ;;
    '[::1]:'*) port=${host#'[::1]:'} ;;
    *) port=other ;;
    esac
    case $port in
    *[!0-9]*) fail "url in the settings has to start with https://, except for localhost" ;;
    esac
fi

if [ "$testing" = yes ]; then
    # Somebody is waiting for the answer: one try, and none of the texts.
    waits=
    time_limit=25
    # A receiver that has seen the ids of a trial must still take the real ones.
    event_id=test-$event_id-$begun-$$
    send_notes=no
    send_transcript=no
else
    lock_run
    if is_done sent; then exit 0; fi
fi

[ -z "$secret" ] || [ -z "$secret_file$secret_keychain" ] || fail "the settings hold more than one secret"
# The secret stays out of the arguments of every program and out of every file.
[ -z "$secret_file" ] || [ -z "$secret_keychain" ] ||
    fail "the settings name secret_file and secret_keychain: one of them, not both"
if [ -n "$secret_file" ]; then
    # shellcheck disable=SC2088 # the ~ is text from the settings
    case $secret_file in
    /*) ;;
    '~/'*) secret_file=$HOME/${secret_file#"~/"} ;;
    *) fail "secret_file in the settings has to start with / or ~/" ;;
    esac
    private "$secret_file" "the file secret_file names"
    secret=$(cat "$secret_file")
elif [ -n "$secret_keychain" ]; then
    secret=$(exec 9>&- && /usr/bin/security find-generic-password -s "$secret_keychain" -w 2>/dev/null) ||
        fail "the Keychain has no entry of the name in secret_keychain, or access to it was denied"
fi
[ -n "$secret" ] || [ -z "$secret_file$secret_keychain" ] || fail "the secret is empty"
case $secret in
*[[:cntrl:]]*) fail "the secret has to be one line without control characters" ;;
esac
case $event_id in
*[![:print:]]*) fail "the event_id cannot be sent as a header" ;;
esac

# Reads a text and writes it as a JSON string, without a line break at its end.
# Leaves out control characters other than tab and line breaks.
json_text() {
    printf '"'
    tr -d '\000-\010\013\014\016-\037' |
        sed -e 's/[\\"]/\\&/g' -e "s/$(printf '\t')/\\\\t/g" -e "s/$(printf '\r')/\\\\r/g" |
        awk 'NR > 1 { printf "\\n" } { printf "%s", $0 }'
    printf '"'
}

# A field of the event as a JSON value.
json_field() {
    text=$(field "$1")
    if [ -n "$text" ]; then printf '%s\n' "$text" | json_text; else printf null; fi
}

# json_copy yes|no NAME: null when switched off. The text in it is null when there is
# no copy, which is no failure: the receiver still learns of the meeting.
json_copy() {
    if [ "$1" = no ] || [ "$event" != notes.finished ]; then
        printf null
    elif [ -z "$(field "$2.input_path")" ]; then
        printf '{"text":null}'
    else
        copy=$(copy_of "$2")
        # Not to /dev/null, where the iconv of macOS fails for some valid texts. And what
        # was checked is what is sent.
        iconv -f UTF-8 -t UTF-8 "$copy" >"$work/text" 2>/dev/null || fail "the copy of the $2 is not UTF-8"
        printf '{"text":'
        json_text <"$work/text"
        printf '}'
    fi
}

{
    printf '{"payload_version":"1",'
    [ "$testing" = no ] || printf '"test":true,'
    printf '"hook_api_version":'
    json_field hook_api_version
    printf ',"event":'
    json_field event
    printf ',"event_id":'
    printf '%s\n' "$event_id" | json_text
    printf ',"occurred_at":'
    json_field occurred_at
    printf ',"job_id":'
    if [ "$testing" = yes ]; then printf '%s\n' "$event_id" | json_text; else json_field job_id; fi
    printf ',"meeting":{"title":'
    if [ "$testing" = yes ]; then printf '"Test from Meeting Transcriber"'; else json_field meeting.title; fi
    printf '},"capture":'
    if [ -n "$(field capture.started_at)" ]; then
        printf '{"started_at":'
        json_field capture.started_at
        printf ',"ended_at":'
        json_field capture.ended_at
        printf '}'
    else
        printf null
    fi
    printf ',"recording":'
    if [ "$event" = recording.finished ]; then
        printf '{"app_name":'
        json_field recording.app_name
        printf ',"mode":'
        json_field recording.mode
        printf '}'
    else
        printf null
    fi
    printf ',"notes":'
    json_copy "$send_notes" notes
    printf ',"transcript":'
    json_copy "$send_transcript" transcript
    printf '}\n'
} >"$work/body.json"

# Settings for curl, which reads them from its standard input. Address and secret can
# both open a door, and other programs can read arguments.
quoted() { printf '%s\n' "$1" | sed 's/[\\"]/\\&/g'; }
curl_settings() {
    printf 'url = "%s"\n' "$(quoted "$url")"
    # http is only for this Mac, and a proxy could be another one.
    [ "$protocol" = https ] || printf 'noproxy = "*"\n'
    printf 'header = "Content-Type: application/json"\n'
    printf 'header = "Idempotency-Key: %s"\n' "$(quoted "$event_id")"
    [ -z "$secret" ] || printf 'header = "Authorization: Bearer %s"\n' "$(quoted "$secret")"
}

# No redirects: they would take the secret and the text to another address.
# --disable, which has to come first, leaves out a .curlrc.
post() {
    curl_settings | curl --disable --config - --proto "=$protocol" --globoff --silent \
        --connect-timeout "$connect_limit" --speed-limit 100 --speed-time "$stall_limit" \
        --max-time "$left" --data-binary "@$work/body.json" \
        --output /dev/null --write-out '%{http_code} %{time_total}' 2>/dev/null
}

# Waiting for another run has taken time too. What waits from here on lets go of the lock:
# it can outlive this shell, and the lock has to end with the shell.
left=$((time_limit + begun - $(date +%s)))
[ "$left" -gt 0 ] || fail "no time was left after waiting for another run"
for wait in $waits last; do
    error=0
    result=$(exec 9>&- && post) || error=$?
    status=${result%% *}
    took=${result#* }
    took=${took%%.*}
    case $error:$status in
    0:2??)
        [ "$testing" = yes ] || remember sent
        exit 0
        ;;
    # Busy, or an error of the server: worth another try.
    0:408 | 0:425 | 0:429 | 0:5??) reason="the server answered HTTP $status" ;;
    0:*) fail "the server answered HTTP $status, so this was not tried again" ;;
    # No name, no connection, no answer, or cut off half way.
    5:* | 6:* | 7:* | 16:* | 18:* | 28:* | 35:* | 52:* | 55:* | 56:* | 92:*) reason="curl error $error" ;;
    *) fail "curl error $error, so this was not tried again" ;;
    esac
    [ "$wait" != last ] || break
    left=$((left - ${took:-0} - 1 - wait))
    [ "$left" -gt 0 ] || break
    sleep "$wait" 9>&-
done
[ "$testing" = no ] || fail "not delivered: $reason"
fail "not delivered after several tries, the last one: $reason"
