#!/bin/sh
# Puts the notes of a finished meeting into a folder of an Obsidian vault, with front
# matter. Settings and installation: README.md next to this file.
hook='obsidian'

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

# --- files: the same lines in every hook that writes files, compared by the tests ---
# The folder has to exist: a typing error or a disk that is not there must not end in
# a new folder somewhere else.
check_folder() {
    # shellcheck disable=SC2088 # the ~ is text from the settings
    case $folder in
    /*) ;;
    '~/'*) folder=$HOME/${folder#"~/"} ;;
    *) fail "folder in the settings has to start with / or ~/ ($hint)" ;;
    esac
    [ -d "$folder" ] || fail "the settings name a folder that is not there ($hint)"
}

# Makes one line of a text: control characters, line separators and marks that turn
# the direction of writing become spaces. As bytes, so it does not depend on what a
# version of macOS counts as a control character.
one_line() {
    tr '\000-\037\177' ' ' |
        sed -e "s/$(printf '\302')[$(printf '\200')-$(printf '\237')]/ /g" \
            -e "s/$(printf '\342\200')[$(printf '\250')-$(printf '\256')]/ /g" \
            -e "s/$(printf '\342\201')[$(printf '\246')-$(printf '\251')]/ /g" \
            -e 's/  */ /g' -e 's/^ //' -e 's/ $//'
}

# safe_name TEXT DEFAULT: a file name without its ending. Leaves out what a file
# system, the Finder or a link in Obsidian cannot take, and a dot or dash at the
# start. At most 180 bytes, not cutting a character in two.
safe_name() {
    name=$(printf '%s\n' "$1" | tr '/\\:*?"<>|#^[]' ' ' | one_line |
        LC_ALL=en_US.UTF-8 cut -n -b 1-180 | sed -e 's/^[-. ]*//' -e 's/[. ]*$//')
    printf '%s\n' "${name:-$2}"
}

# discard FILE: removes the file open as 3, if it is still the one of that name.
discard() {
    opened=$(stat -f '%HT %d %i' <&3) || return 0
    case $opened in
    'Regular File '*) [ "$(stat -f '%HT %d %i' "$1")" != "$opened" ] || rm -f "$1" ;;
    esac
}

# create FROM TO: writes a new file. "set -C" makes the shell refuse a file or a link
# that is there, in the same step that creates it. It lets a device pass, so what was
# opened has to be a file. Ended half way, it leaves nothing. Not [ -f /dev/fd/3 ],
# which is wrong now and then on a busy Mac.
create() (
    # A program that hangs in the write can outlive a killed run, and must not keep its lock.
    exec 9>&-
    set -C
    exec 3>"$2" || exit 1
    trap 'discard "$2"; exit 1' HUP INT TERM
    case $(stat -f %HT <&3) in
    'Regular File') if cat "$1" >&3; then exit 0; fi ;;
    esac
    discard "$2"
    exit 1
) 2>/dev/null

# The number a file gets when its name is taken. The first has none in its name.
suffix=1
# target NAME ENDING: sets $target to the path with the number.
target() {
    target=$folder/$1.$2
    [ "$suffix" -eq 1 ] || target="$folder/$1 $suffix.$2"
}

is_free() { [ ! -e "$target" ] && [ ! -L "$target" ]; }

# is_copy_of FROM: a file with the same content is this one, from a run that ended before
# it could note that.
# Not in a trial, which has to show that the hook can write.
is_copy_of() { [ "$testing" = no ] && [ -f "$target" ] && [ ! -L "$target" ] && cmp -s "$1" "$target" 9>&-; }

# macOS can keep a hook out of a network volume without asking anybody. The hook then sees
# the folder and can make nothing in it.
cannot_write() {
    case $(exec 9>&- && df -P "$folder" 2>/dev/null | sed -n 2p) in
    //* | *:/*) fail "cannot write into the folder: it is on a network volume, and macOS or the server may not allow it: choose a folder on this Mac" ;;
    *) fail "cannot write into the folder: is it yours, is the disk full, or does macOS protect it (Desktop, Documents, Downloads, iCloud Drive)?" ;;
    esac
}

# save FROM NAME ENDING: puts a file into the folder. What is there stays as it is, and
# the new file gets the next free number, beginning with $suffix.
save() {
    while [ "$suffix" -lt 100 ]; do
        target "$2" "$3"
        if is_copy_of "$1"; then
            return 0
        elif is_free; then
            if create "$1" "$target"; then return 0; fi
            # Somebody else was faster when there is a file now.
            [ -e "$target" ] || [ -L "$target" ] || cannot_write
        fi
        suffix=$((suffix + 1))
    done
    fail "the folder has too many files of the same name"
}

# safe_name leaves out brackets, so no meeting can have this name.
save_test() {
    printf '# Meeting Transcriber test\n\nThis is a test and no meeting. You can delete this file.\n' >"$work/test.md"
    save "$work/test.md" "Meeting Transcriber test [$(date '+%Y-%m-%d %H.%M.%S')]" md
}
# --- end of files ---

folder=
setting() {
    case $1 in
    folder) folder=$2 ;;
    *) unknown_setting ;;
    esac
}
[ "$event" = notes.finished ] || ignore_event
read_settings
check_folder
if [ "$testing" = yes ]; then
    save_test
    exit 0
fi
lock_run
if is_done notes; then exit 0; fi

# When the recording began, or for an import when the notes were made.
time=$(field capture.started_at)
[ -n "$time" ] || time=$(field occurred_at)
time=${time%Z}
seconds=$(date -j -u -f %Y-%m-%dT%H:%M:%S "${time%.*}" +%s 2>/dev/null) ||
    fail "the event has a time this hook cannot read"
day=$(date -r "$seconds" +%Y-%m-%d)

title=$(field meeting.title | one_line)
title=${title:-Meeting}
copy=$(copy_of notes)

# With "Add YAML frontmatter" the app puts a block of its own above the notes, and a
# template can ask for one too. This gives the number of the line that ends it, or
# nothing: a block has a key, and nothing but keys, lists and what belongs to them.
end=$(awk '
    { sub(/\r$/, "") }
    NR == 1 { if ($0 != "---") exit; next }
    $0 == "---" { if (keys) print NR; exit }
    /^[^ \t#-][^:]*:([ \t]|$)/ { keys++; next }
    !/^([ \t#-]|$)/ { exit }' "$copy")
: >"$work/block"
[ -z "$end" ] || sed -n "2,$((end - 1))p" "$copy" >"$work/block"

# add KEY VALUE: a line of front matter, unless the block has the key.
# It ends as the lines of the block do.
return=
[ -z "$end" ] || return=$(head -n 1 "$copy" | tr -d -- -)
add() { grep -Eq "^[\"']?$1[\"']?[[:space:]]*:" "$work/block" || printf '%s: %s%s\n' "$1" "$2" "$return"; }
{
    printf -- '---%s\n' "$return"
    add title "\"$(printf '%s\n' "$title" | sed 's/[\\"]/\\&/g')\""
    add date "$day"
    add source '"Meeting Transcriber"'
    if [ -n "$end" ]; then
        cat "$work/block"
        tail -n "+$end" "$copy"
    else
        printf -- '---\n\n'
        cat "$copy"
    fi
} >"$work/note.md"
save "$work/note.md" "$day $(safe_name "$title" Meeting)" md
remember notes
