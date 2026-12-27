#!/bin/bash
# Regression test: every accessibility identifier the GUI scenario scripts look
# for exists in the app. The scenarios run in a VM, on a label; a renamed
# identifier would otherwise be found only there, as a timeout.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
CORE="$ROOT/app/MeetingTranscriber/Sources/Core"
PASSED=0
FAILED=0
ok()  { echo "$1 ... PASS"; PASSED=$(( PASSED + 1 )); }
bad() { echo "$1 ... FAIL: $2"; FAILED=1; }

# Constants and per-row identifiers ("name.\(index)") as "name", tabs as
# "settings-tab-name".
known="$(
    sed -nE 's/.*static let [A-Za-z0-9]+ = "([^"]+)".*/\1/p; s/^ *"([A-Za-z0-9]+)\..*/\1/p' "$CORE/A11yID.swift"
    sed -nE '/enum SettingsTab/,/var /s/^ *case ([A-Za-z, ]+)$/\1/p' "$CORE/SettingsTab.swift" \
        | tr ',' '\n' | sed -E 's/^ */settings-tab-/'
)"

# Whether the app has IDENTIFIER; a row number, or a track and its pane, is dropped first.
has() { grep -qxF "$(printf '%s' "$1" | sed -E 's/\.([0-9]+|(app|microphone)(\.audioPermissions)?)$//')" <<<"$known"; }

# Prints the identifiers SCRIPT looks for: after --id, and in the tables that
# feed --id "$id" and --id "$what". Without those of macOS's own open panel.
used_by() {
    {
        grep -oE -- '--id [A-Za-z][A-Za-z0-9.-]*' "$1" | sed 's/^--id //'
        sed -nE 's/^(PICKERS=")?([A-Za-z]+(Toggle|Picker|Field|Button))\|.*/\2/p' "$1"
        sed -nE 's/^(CHANGES=")?([A-Za-z]+);([A-Za-z]+);(switch|popup|text);.*/settings-tab-\2 \3/p' "$1" | tr ' ' '\n'
    } | grep -vxE 'OKButton|PathTextField' | sort -u
}

for script in gui permission settings-persist watch-switches firefox naming-return ask-first first-start; do
    file="$ROOT/scripts/e2e-$script-scenario.sh"
    used="$(used_by "$file" || true)"
    if [ -z "$used" ]; then
        bad "e2e-$script-scenario.sh" "no identifier found in it, so this test inspected nothing"
        continue
    fi
    missing="$(while IFS= read -r id; do has "$id" || printf '%s ' "$id"; done <<<"$used")"
    if [ -z "$missing" ]; then
        ok "e2e-$script-scenario.sh: $(wc -l <<<"$used" | tr -d ' ') identifiers exist"
    else
        bad "e2e-$script-scenario.sh" "not in A11yID.swift or SettingsTab.swift: $missing"
    fi
done

# The check can fail: an identifier nobody defines, and a tab nobody has.
for id in noSuchToggle settings-tab-nowhere; do
    if has "$id"; then bad "an unknown identifier is missed" "$id"; else ok "$id is reported as unknown"; fi
done

echo
if [ "$FAILED" -eq 0 ]; then echo "$PASSED checks passed"; else echo "Some checks FAILED."; fi
exit "$FAILED"
