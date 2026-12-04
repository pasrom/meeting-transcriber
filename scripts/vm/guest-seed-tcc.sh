#!/bin/bash
# Runs INSIDE a disposable macOS test VM, as root, with SIP disabled. Writes
# TCC grants straight into the VM's TCC databases so that neither the dev app
# nor the test driver ever raises a consent prompt there. Never run this on a
# real Mac: it edits the databases macOS keeps the user's privacy decisions in.
#
# Why rows instead of clicks: a TCC prompt cannot be answered by synthetic
# input, and a configuration profile (PPPC) only counts when an MDM server
# delivers it. With SIP off, root may write both databases directly:
#   - per user (Microphone, Audio Capture, Files and Folders, Apple Events):
#     on macOS 27 inside the user's tccd data container,
#     /private/var/containers/Data/ProtectedSystem/<UUID>/Data/Library/
#     Application Support/com.apple.TCC/TCC.db, found through the container
#     metadata (identifier com.apple.tccd, owner = the user). The old place,
#     ~/Library/Application Support/com.apple.TCC/TCC.db, is no longer read:
#     a row there left Microphone at notDetermined (measured: the user tccd had
#     only the container file open, and answered authValue=1 for the app).
#     The old path is the fallback for a macOS without the container.
#   - system (Screen Recording, Accessibility, Input Monitoring, Full Disk
#     Access): /Library/Application Support/com.apple.TCC/TCC.db
# The script writes each service into both; tccd reads the one it owns and
# ignores the other row, so no per-service table has to be kept in step with
# macOS.
#
# A row is keyed on the client (bundle id or absolute path) and carries a code
# requirement (csreq). tccd honours the row only while the client's signature
# satisfies that requirement, so a row for a signed app follows its
# designated requirement and survives rebuilds signed by the same identity.
#
# Usage (as root):
#   guest-seed-tcc.sh --user NAME --client ID --type bundle|path \
#       --req 'designated requirement' [--auth allowed|denied] SERVICE...
#   SERVICE: TCC service name without the kTCCService prefix, e.g.
#            Microphone AudioCapture ScreenCapture Accessibility PostEvent
#
# --req '' writes the row without a requirement (for an unsigned or ad-hoc
# client; tccd then trusts the path or bundle id alone).
# --auth denied writes auth_value 0, the value TCC keeps for a denied service,
# so a test VM can run the app with a real denial; the default, allowed,
# writes 2. A row replaces the one already there for the
# same service and client, so a denied row overrides the golden image's grant.
#
# Exit: 0 every row written, 1 a write failed, 2 usage error.
set -euo pipefail

user="" client="" ctype="" req="__unset__" auth=allowed
while [ $# -gt 0 ]; do
    case "$1" in
        --user) user="$2"; shift 2 ;;
        --client) client="$2"; shift 2 ;;
        --type) ctype="$2"; shift 2 ;;
        --req) req="$2"; shift 2 ;;
        --auth) auth="$2"; shift 2 ;;
        --) shift; break ;;
        -*) echo "unknown option: $1" >&2; exit 2 ;;
        *) break ;;
    esac
done
[ -n "$user" ] && [ -n "$client" ] && [ "$req" != "__unset__" ] && [ $# -gt 0 ] \
    || { echo "usage: $0 --user NAME --client ID --type bundle|path --req REQ [--auth allowed|denied] SERVICE..." >&2; exit 2; }
case "$ctype" in
    bundle) client_type=0 ;;
    path) client_type=1 ;;
    *) echo "--type must be bundle or path" >&2; exit 2 ;;
esac
case "$auth" in
    allowed) auth_value=2 ;;
    denied) auth_value=0 ;;
    *) echo "--auth must be allowed or denied" >&2; exit 2 ;;
esac
[ "$(id -u)" = 0 ] || { echo "must run as root" >&2; exit 2; }
if csrutil status 2>/dev/null | grep -q 'enabled\.$'; then
    echo "SIP is enabled; the TCC databases are not writable" >&2
    exit 1
fi

uid="$(id -u "$user")"
user_db=""
for meta in /private/var/containers/Data/ProtectedSystem/*/.com.apple.containermanagerd.metadata.plist; do
    [ -f "$meta" ] || continue
    [ "$(plutil -extract MCMMetadataIdentifier raw "$meta" 2>/dev/null)" = com.apple.tccd ] || continue
    [ "$(plutil -extract MCMMetadataOwnership.uid raw "$meta" 2>/dev/null)" = "$uid" ] || continue
    user_db="$(dirname "$meta")/Data/Library/Application Support/com.apple.TCC/TCC.db"
done
if [ -z "$user_db" ]; then
    user_home="$(dscl . -read "/Users/$user" NFSHomeDirectory | awk '{print $2}')"
    user_db="$user_home/Library/Application Support/com.apple.TCC/TCC.db"
fi
system_db="/Library/Application Support/com.apple.TCC/TCC.db"
for db in "$user_db" "$system_db"; do
    [ -f "$db" ] || { echo "missing TCC database: $db" >&2; exit 1; }
done

csreq_hex="NULL"
if [ -n "$req" ]; then
    blob="$(mktemp)"
    csreq -r- -b "$blob" <<<"$req"
    csreq_hex="X'$(xxd -p "$blob" | tr -d '\n')'"
    rm -f "$blob"
fi

# Only the columns every recent macOS has; the later ones have defaults.
insert_row() {
    local db="$1" service="$2"
    # tccd has the databases open; wait out its lock instead of failing.
    sqlite3 -cmd '.timeout 5000' "$db" "INSERT OR REPLACE INTO access
        (service, client, client_type, auth_value, auth_reason, auth_version, csreq, flags,
         indirect_object_identifier_type, indirect_object_identifier, last_modified)
        VALUES ('kTCCService$service', '$client', $client_type, $auth_value, 3, 1, $csreq_hex, 0,
         0, 'UNUSED', CAST(strftime('%s','now') AS INTEGER));"
}

for service in "$@"; do
    insert_row "$user_db" "$service"
    insert_row "$system_db" "$service"
    echo "seeded kTCCService$service $auth for $client ($ctype)"
done
echo "user database: $user_db"
# tccd caches decisions; restart both so the rows count from now, not from the
# next boot.
launchctl kickstart -k "gui/$uid/com.apple.tccd" 2>/dev/null || true
killall tccd 2>/dev/null || true
