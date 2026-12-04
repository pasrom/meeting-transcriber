#!/bin/bash
# Runs INSIDE a disposable macOS test VM, as the console user (not root).
# Pre-allows notifications for one app, so its first requestAuthorization call
# returns authorized instead of raising the "Notifications" prompt; with --deny
# it writes the same entry with the switch off, so the app starts with
# notifications denied and no prompt either. Never run this on a real Mac: it
# edits the user's notification settings.
#
# On macOS 27 the per-app notification settings (the old com.apple.ncprefs
# "apps" array) live in the usernoted group container:
#   ~/Library/Group Containers/group.com.apple.usernoted/Library/Preferences/
#   group.com.apple.usernoted.plist
# An entry is keyed on the bundle id and carries the app path and its code
# requirement. Measured on macOS 27.2 in the VM:
#   - bit 25 (0x02000000) of "flags" is the "Allow notifications" switch;
#     with it clear, UNUserNotificationCenter reports denied whatever "auth"
#     holds (auth = 7 alone stayed denied), with it set and auth = 7 it
#     reports authorized.
#   - the rest of "flags" (alert style, sounds, badges) is kept from an
#     existing entry; a new entry gets what usernoted wrote for this app on
#     its first launch on macOS 27.2 (banner style).
# An entry written into the golden image before the app was installed was gone
# after the next boot (measured; presumably usernoted drops entries whose app
# is missing). So seed after installing the app and before launching it;
# run-gui-e2e.sh does that on every run.
#
# Usage: guest-seed-notifications.sh --bundle-id ID --path /abs/App.app \
#            --req 'designated requirement' [--deny]
# Exit: 0 written, 1 failed, 2 usage error.
set -euo pipefail

bundle_id="" app_path="" req="" mode=allow
while [ $# -gt 0 ]; do
    case "$1" in
        --bundle-id) bundle_id="$2"; shift 2 ;;
        --path) app_path="$2"; shift 2 ;;
        --req) req="$2"; shift 2 ;;
        --deny) mode=deny; shift ;;
        *) echo "unknown option: $1" >&2; exit 2 ;;
    esac
done
[ -n "$bundle_id" ] && [ -n "$app_path" ] && [ -n "$req" ] \
    || { echo "usage: $0 --bundle-id ID --path APP --req REQ" >&2; exit 2; }
[ "$(id -u)" != 0 ] || { echo "run as the console user, not root" >&2; exit 2; }

domain="$HOME/Library/Group Containers/group.com.apple.usernoted/Library/Preferences/group.com.apple.usernoted"
[ -f "$domain.plist" ] || { echo "missing $domain.plist (not macOS 27?)" >&2; exit 1; }

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
csreq -r- -b "$work/req.bin" <<<"$req"

# Edits (seed) or checks (check) the exported settings in $work/prefs.plist.
edit() {
    /usr/bin/python3 - "$1" "$work/prefs.plist" "$bundle_id" "$app_path" "$work/req.bin" "$mode" <<'PY'
import plistlib, sys
mode, path, bundle_id, app_path, blob, want = sys.argv[1:7]
ALLOW = 0x02000000
FIRST_LAUNCH_FLAGS = 0x1080200E  # observed on the first launch, macOS 27.2
with open(path, "rb") as f:
    prefs = plistlib.load(f)
apps = prefs.get("apps", [])
if mode == "check":
    ok = any(a.get("bundle-id") == bundle_id and a.get("auth") == 7
             and bool(a.get("flags", 0) & ALLOW) == (want == "allow") for a in apps)
    sys.exit(0 if ok else 1)
with open(blob, "rb") as f:
    req = f.read()
flags = next((a.get("flags", FIRST_LAUNCH_FLAGS) for a in apps
              if a.get("bundle-id") == bundle_id), FIRST_LAUNCH_FLAGS)
apps = [a for a in apps if a.get("bundle-id") != bundle_id]
apps.append({
    "auth": 7,
    "bundle-id": bundle_id,
    "content_visibility": 0,
    # The switch alone decides: auth stays 7 either way (see above).
    "flags": flags | ALLOW if want == "allow" else flags & ~ALLOW,
    "grouping": 0,
    "path": app_path,
    "src": [{"flags": 0, "path": app_path, "req": req}],
})
prefs["apps"] = apps
with open(path, "wb") as f:
    plistlib.dump(prefs, f)
PY
}

# Through cfprefsd (defaults export/import), not by writing the file: the
# daemons read it through cfprefsd's cache, and a direct write raced with them
# (one of two runs came up denied). Restarting the daemons makes them reload;
# the read back after they settled catches a daemon that wrote its old state
# back on the way out, which still happens: in three runs the first attempt
# was lost twice and the second held each time.
for attempt in 1 2 3; do
    defaults export "$domain" "$work/prefs.plist"
    edit seed
    defaults import "$domain" "$work/prefs.plist"
    killall usernoted usernotificationsd NotificationCenter 2>/dev/null || true
    # A fixed settle time: no state says the write-back is over. Waiting
    # instead for the killed daemons to exit and usernoted to be back still
    # lost the entry in two of five runs, and the retry then cost 12 to 17 s.
    sleep 3
    defaults export "$domain" "$work/prefs.plist"
    if edit check; then
        echo "notifications $([ "$mode" = allow ] && echo allowed || echo denied) for $bundle_id ($app_path), attempt $attempt"
        exit 0
    fi
    echo "entry lost after attempt $attempt; retrying" >&2
done
echo "could not $mode notifications for $bundle_id" >&2
exit 1
