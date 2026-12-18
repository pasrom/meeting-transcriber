#!/usr/bin/env bash
# Install a login agent that unlocks the self-hosted runner's CI keychain
# when the account's session starts. Idempotent: rewrites the same plist.
#
# A reboot locks every keychain, auto-lock off or not. The CI keychain is the
# runner account's default keychain, so a locked one makes the next system
# daemon that writes to it (AirPlay Receiver, Spotlight) put a password modal
# on the Mini's screen. The agent loads at the next login; nothing loads it
# now, because the caller has just unlocked the keychain itself.
#
# Best effort: launchd gives no ordering against other login items, so a
# daemon that writes in the first moments of a session can still meet the
# keychain locked.
#
# Usage: scripts/ci-keychain-unlock-agent.sh /absolute/path/to/keychain.keychain-db

set -euo pipefail

keychain=${1:?keychain path required}

label="app.meetingtranscriber.ci-keychain-unlock"
plist="$HOME/Library/LaunchAgents/$label.plist"
mkdir -p "$HOME/Library/LaunchAgents"
cat > "$plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>$label</string>
    <key>ProgramArguments</key>
    <array>
        <string>/usr/bin/security</string>
        <string>unlock-keychain</string>
        <string>-p</string>
        <string></string>
        <string>$keychain</string>
    </array>
    <key>RunAtLoad</key>
    <true/>
</dict>
</plist>
PLIST
plutil -lint "$plist" >/dev/null
