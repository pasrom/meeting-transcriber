#!/usr/bin/env bash
# Open an issue when the certificate that signs the releases ends soon.
#
# The date is read from the app in the latest published DMG, so this needs no
# secret and speaks about what users have. It also means the issue comes back
# until a release signed with a new certificate is out, which is when the
# renewal is finished.
#
# Unlike the pin checks next to it, an answer that cannot be had, or an issue
# that cannot be opened, is a red run:
# this one stands for a date, and a check that silently stopped looking would
# be noticed only after it.
#
# Usage (macOS, for hdiutil and codesign):
#   bash scripts/ci/check-certificate-expiry.sh
#   bash scripts/ci/check-certificate-expiry.sh --dry-run   # print, open nothing

set -euo pipefail
cd "$(dirname "$0")/../.."

# shellcheck disable=SC2034  # read by open_issue
DRY_RUN=false
# shellcheck disable=SC2034
[[ "${1:-}" == "--dry-run" ]] && DRY_RUN=true

# shellcheck source=scripts/ci/open-issue-once.sh
source scripts/ci/open-issue-once.sh

WARN_DAYS=60

fail() { echo "::error::$*"; exit 1; }

work="$(mktemp -d)"
mounted=false
cleanup() {
    [[ "$mounted" == false ]] || hdiutil detach "$work/mnt" >/dev/null || return 0
    rm -rf "$work"
}
trap cleanup EXIT
mkdir "$work/mnt"

# Without a tag `gh` takes the latest release that is no pre-release.
# shellcheck disable=SC2154  # repo_args comes from open-issue-once.sh
gh release download ${repo_args[@]+"${repo_args[@]}"} --pattern 'MeetingTranscriber-*.dmg' --output "$work/app.dmg" \
    || fail "the DMG of the latest release could not be downloaded"
hdiutil attach -readonly -nobrowse -noautoopen -mountpoint "$work/mnt" "$work/app.dmg" >/dev/null \
    || fail "the DMG of the latest release could not be mounted"
mounted=true

# Writes cert0, cert1, ...; the first is the one that signed.
codesign -d --extract-certificates="$work/cert" "$work/mnt/MeetingTranscriber.app" 2>/dev/null \
    && [[ -s "$work/cert0" ]] || fail "the app of the latest release names no certificate"
end="$(openssl x509 -inform DER -in "$work/cert0" -noout -enddate | sed -n 's/^notAfter=//p')" || end=""
end_epoch="$(LC_ALL=C date -j -u -f '%b %e %T %Y %Z' "$end" +%s 2>/dev/null)" \
    || fail "the end date of the certificate could not be read: '$end'"
days=$(((end_epoch - $(date +%s)) / 86400))
day="$(date -j -u -r "$end_epoch" +%Y-%m-%d)"

ends="ends"
[[ "$end_epoch" -gt "$(date +%s)" ]] || ends="ended"
echo "The certificate of the latest release $ends on $day ($days days from now)."
[[ "$days" -lt "$WARN_DAYS" ]] || exit 0

# No apostrophe in the text: bash 3.2, which macOS ships, trips over one here.
body="$(cat <<EOF
The latest release is signed with a Developer ID certificate that $ends on **$day**.

Installed copies keep running after that day. New releases need a new certificate. Details:
[Apple on certificates](https://developer.apple.com/support/certificates/).

To renew:

1. Create a new Developer ID Application certificate in the Apple Developer account.
2. Create the provisioning profile of the release again, so that it lists the new certificate. macOS does
   not start an app whose profile does not list the certificate it is signed with.
3. Replace the repository secrets \`DEVELOPER_ID_CERT\`, \`DEVELOPER_ID_CERT_PASSWORD\` and
   \`RELEASE_PROVISIONING_PROFILE\`, and \`DEVELOPER_ID\` if the name of the certificate changed.
4. Start \`e2e-app.yml\` by hand: its lanes sign with the same certificate.

The release workflow refuses a certificate and a profile that do not fit together.

Opened automatically by \`.github/workflows/lint-tool-updates.yml\`, which reads the date from the
published DMG. Closed early, it is opened again until a release signed with the new certificate is out.
EOF
)"
open_issue "Signing certificate" "Renew the signing certificate" "$body" \
    || fail "the certificate $ends on $day, and no issue says so"
