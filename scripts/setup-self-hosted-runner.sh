#!/usr/bin/env bash
# One-time setup for a self-hosted runner host that will run the
# live-recording E2E driver (scripts/e2e-app.sh).
#
# It runs in two phases, the script exiting in between:
#   1. Creates a self-signed code-signing cert in a dedicated dev keychain.
#      That keychain has an empty password and lives in the runner user's
#      Library — no sudo, no TouchID, no GUI prompts. Then it stops and prints
#      the one command that trusts the cert for code signing in the login
#      keychain: per user, but it needs a TouchID / password prompt, so it is
#      run from a GUI Terminal. (The system-wide `add-trusted-cert -d` is
#      refused on macOS 26 without an MDM server.)
#   2. Run again once the cert is trusted: builds the dev .app via
#      run_app.sh --build-only, deploys it to
#      ~/Applications/MeetingTranscriber-Dev.app (stable path), signs it with
#      the cert, and sets up the CI keychain and the Spotlight exclusion of
#      ~/Library/Keychains. TCC matches future builds via the cert's leaf
#      SHA-1, which stays constant across rebuilds.
#
# What you do once after this script: launch the deployed .app and grant
# Microphone and Screen & System Audio Recording; the closing message lists
# the steps.
#
# Re-running once the cert is trusted is safe: the cert and dev keychain are
# kept, and phase 2 runs again. Re-running before the cert is trusted, or
# after its trust was lost, is NOT: the step 1 check sees only a trusted
# identity, so it deletes the dev keychain and mints a new cert with a new
# SHA-1, and every TCC grant made against the old one no longer applies.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

# The certificate name and keychain path come from the library, which is also
# where the e2e lanes look the identity up: spelling either of them twice means a
# rename here makes every lane abort with "run scripts/setup-self-hosted-runner.sh
# first" right after this script succeeded.
# shellcheck source=lib/signing.sh
source "$SCRIPT_DIR/lib/signing.sh"
CERT_NAME="$DEV_CERT_NAME"
CERT_ORG="meetingtranscriber-self-hosted"
# Dedicated keychain with empty password keeps everything non-interactive:
# - `-A` ACL imports don't need TouchID
# - `set-key-partition-list -k ""` succeeds without prompts
# Login keychain has neither property over SSH, hence the separation.
DEV_KEYCHAIN_PASS=""
APP_BUNDLE_PATH="$HOME/Applications/MeetingTranscriber-Dev.app"
# /tmp because world-readable; the cert file may also be useful for a
# Keychain Access drag-import if the operator wants to manually mark the
# cert trusted (not required for signing, just nice-to-have).
ARTIFACTS_DIR="/tmp/meetingtranscriber-setup"
CERT_PATH="$ARTIFACTS_DIR/dev-cert.crt"

log()  { printf '[setup] %s\n' "$*"; }
fail() { printf '[setup] FAIL: %s\n' "$*" >&2; exit 1; }

# --- 1. cert ----------------------------------------------------------

# Three states: keychain+cert exist (skip), only keychain exists (re-export
# cert from it without nuking other identities the operator may have added),
# neither (full create). /tmp is volatile so the cert-only-missing case
# is common after a reboot.
# `-v` matches how dev_signing_identity queries it. Without the flag this check
# also counts an identity the codesigning policy REJECTS (the invalid-key-usage
# state described below), so the script would report "already there, skipping"
# while every lane reports the identity missing and advises running this script —
# advice that could then never help.
if [ -f "$DEV_KEYCHAIN" ] \
    && security find-identity -v -p codesigning "$DEV_KEYCHAIN" 2>/dev/null \
        | grep -q "$CERT_NAME"; then
    if [ ! -f "$CERT_PATH" ]; then
        log "Re-exporting cert from dev keychain → $CERT_PATH"
        mkdir -p "$ARTIFACTS_DIR"
        chmod 0755 "$ARTIFACTS_DIR"
        security find-certificate -c "$CERT_NAME" -p "$DEV_KEYCHAIN" > "$CERT_PATH" \
            || fail "could not export cert from $DEV_KEYCHAIN"
        chmod 0644 "$CERT_PATH"
    else
        log "Code-signing cert '$CERT_NAME' already in dev keychain + $CERT_PATH present — skipping creation"
    fi
else
    log "Creating self-signed code-signing cert '$CERT_NAME'"
    TMPD="$(mktemp -d)"
    trap 'rm -rf "$TMPD"' EXIT

    # `keyUsage = digitalSignature` is required by Apple's code signing
    # policy (CSSMERR_TP_INVALID_CERTIFICATE without it). EKU `codeSigning`
    # alone is not sufficient on macOS 26 — find-identity reports "Invalid
    # Key Usage for policy" and codesign refuses with "no identity found".
    openssl req -x509 -nodes -newkey rsa:2048 -days 3650 \
        -subj "/CN=$CERT_NAME/O=$CERT_ORG" \
        -keyout "$TMPD/cert.key" -out "$TMPD/cert.crt" \
        -addext "keyUsage = critical, digitalSignature" \
        -addext "extendedKeyUsage = critical, codeSigning" \
        -addext "basicConstraints = critical, CA:false" >/dev/null 2>&1 \
        || fail "openssl req failed"

    # `-legacy` keeps PKCS#12 in the older format the macOS keychain
    # accepts; without it, import fails with `MAC verification failed`.
    openssl pkcs12 -export -legacy \
        -inkey "$TMPD/cert.key" -in "$TMPD/cert.crt" \
        -name "$CERT_NAME" -passout pass:dev -out "$TMPD/cert.p12" \
        || fail "openssl pkcs12 failed"

    if [ -f "$DEV_KEYCHAIN" ]; then
        log "Removing stale dev keychain"
        security delete-keychain "$DEV_KEYCHAIN" 2>/dev/null || true
    fi
    log "Creating dedicated keychain at $DEV_KEYCHAIN"
    security create-keychain -p "$DEV_KEYCHAIN_PASS" "$DEV_KEYCHAIN"
    # Disable auto-relock so codesign in long-running CI sessions never
    # hits a locked keychain.
    security set-keychain-settings "$DEV_KEYCHAIN"
    security unlock-keychain -p "$DEV_KEYCHAIN_PASS" "$DEV_KEYCHAIN"

    # Add to the user keychain search list so codesign and find-identity
    # actually look there. Idempotent on re-run — see helper.
    "$(dirname "$0")/keychain-prepend.sh" "$DEV_KEYCHAIN"

    log "Importing cert into dev keychain"
    security import "$TMPD/cert.p12" \
        -k "$DEV_KEYCHAIN" -P dev -A -t agg \
        || fail "security import failed"

    log "Setting partition list (codesign + apple tools)"
    security set-key-partition-list \
        -S "apple-tool:,apple:,codesign:" \
        -s -k "$DEV_KEYCHAIN_PASS" "$DEV_KEYCHAIN" >/dev/null \
        || fail "set-key-partition-list failed"

    mkdir -p "$ARTIFACTS_DIR"
    chmod 0755 "$ARTIFACTS_DIR"
    cp "$TMPD/cert.crt" "$CERT_PATH"
    chmod 0644 "$CERT_PATH"
    log "Cert .crt persisted at $CERT_PATH"

    rm -rf "$TMPD"
    trap - EXIT
fi

# Read the SHA-1 fingerprint straight from the .crt — works whether or
# not the cert is trusted yet. (`find-identity -v` only sees trusted
# identities, so it is empty for a cert step 1 has just created.)
CERT_HASH="$(openssl x509 -in "$CERT_PATH" -noout -fingerprint -sha1 \
    | sed 's/^.*=//' | tr -d ':')"
[ -n "$CERT_HASH" ] || fail "could not extract cert SHA-1 from $CERT_PATH"
log "Cert SHA-1: $CERT_HASH"

# --- 2. detect trust state -----------------------------------------------

# `find-identity -v` only lists identities that codesign can actually use
# (= cert chain validates). For a self-signed cert, that means the user
# trusted it. macOS 26 forbids `add-trusted-cert -d` without an MDM
# server, but the per-user variant works — it just needs an interactive
# auth dialog the operator runs once from a GUI Terminal.
CERT_TRUSTED=false
if security find-identity -v -p codesigning "$DEV_KEYCHAIN" 2>/dev/null \
        | grep -q "$CERT_NAME"; then
    CERT_TRUSTED=true
fi

if [ "$CERT_TRUSTED" = false ]; then
    cat <<MSG

[setup] Phase 1 complete. ⏸  Cert generated but not yet trusted.

Run this one command in a GUI Terminal as user '$USER' (it pops a
TouchID / password prompt, can't be answered over SSH):

  security add-trusted-cert \\
      -r trustRoot -p codeSign \\
      -k "\$HOME/Library/Keychains/login.keychain-db" \\
      "$CERT_PATH"

Then re-run this script:

  bash $0

It will detect the trust and proceed with build + sign + deploy.

MSG
    exit 0
fi

# --- 3. build + sign + deploy --------------------------------------------

log "Building dev .app"
"$SCRIPT_DIR/run_app.sh" --build-only

mkdir -p "$(dirname "$APP_BUNDLE_PATH")"
SRC="$ROOT/app/MeetingTranscriber/.build/MeetingTranscriber-Dev.app"
log "Deploying to $APP_BUNDLE_PATH"
if [ -d "$APP_BUNDLE_PATH" ]; then
    rsync -a --delete "$SRC/" "$APP_BUNDLE_PATH/"
else
    cp -R "$SRC" "$APP_BUNDLE_PATH"
fi

# Unlock the dev keychain — codesign needs access to the private key,
# and `errSecInternalComponent` is what you get when the keychain is
# locked. Empty password (set in phase 1) makes this safe to call on
# every run.
security unlock-keychain -p "$DEV_KEYCHAIN_PASS" "$DEV_KEYCHAIN" \
    || fail "could not unlock dev keychain"

# Sign explicitly with our cert, by its SHA-1 and keychain, rather than
# leaving the choice to run_app.sh's own signing step, which picks among every
# identity the keychains offer. Doing it here keeps run_app.sh untouched for
# other callers. Through the shared helper, so this bootstrap keeps the bundle's entitlements the way the e2e
# lanes now do; signing it bare used to leave the very bundle a human grants
# TCC to without any (issue #609).
log "Signing with $CERT_NAME"
resign_deployed_bundle "$APP_BUNDLE_PATH" "$CERT_HASH" "$DEV_KEYCHAIN" \
    || fail "codesign failed"

log "Signed: $(codesign -dv "$APP_BUNDLE_PATH" 2>&1 | grep -E 'Identifier|Authority' | head -2 | tr '\n' ' ')"

# CI keychain for Security.framework-touching tests (KeychainHelper et al.)
# under the runner's user-level launchd context. The runner spawns xctest
# in a non-interactive context where the login.keychain returns
# errSecInteractionNotAllowed even when auto-login + Aqua session are
# active. A pre-staged unlocked keychain set as the user default sidesteps
# both the lock state and per-user search-list mutation races between
# parallel matrix jobs.
CI_KEYCHAIN="$HOME/Library/Keychains/mt-ci.keychain-db"
if [[ -f "$CI_KEYCHAIN" ]]; then
    log "CI keychain already at $CI_KEYCHAIN — re-unlocking + asserting default"
    security unlock-keychain -p "" "$CI_KEYCHAIN"
else
    log "Creating CI keychain at $CI_KEYCHAIN (empty password, default)"
    security create-keychain -p "" "$CI_KEYCHAIN"
    security unlock-keychain -p "" "$CI_KEYCHAIN"
fi
"$(dirname "$0")/keychain-prepend.sh" "$CI_KEYCHAIN"
security default-keychain -s "$CI_KEYCHAIN"
# No auto-lock, plus a login agent that unlocks it after a reboot (see the
# helper for why a locked default keychain is a problem).
security set-keychain-settings "$CI_KEYCHAIN"
"$(dirname "$0")/ci-keychain-unlock-agent.sh" "$CI_KEYCHAIN" \
    || fail "could not install the CI keychain unlock agent"
log "Login agent installed to unlock the CI keychain at each login"

# Spotlight must not index ~/Library/Keychains. Without this exclusion,
# the first time `mds_stores` walks the directory macOS raises a modal
# ("Spotlight wants to use the X keychain. Please enter the keychain
# password.") that blocks until a human clicks Cancel. Until that
# happens, mds_stores stays in a wait state and every concurrent
# `renamex_np` on the same volume blocks behind it — meaning a CI run
# doing codesign / pipeline-queue snapshot / atomic-file-rename hangs
# indefinitely with no log signal.
#
# Apple's documented per-directory exclusion: drop a `.metadata_never_index`
# marker file in the directory. mds_stores skips the containing tree on
# its next scan. No sudo (system Spotlight-prefs are admin-only and the
# self-hosted runner user is intentionally non-sudo), no `mds` restart,
# survives reboots. Same effect as adding the path to System Settings
# → Spotlight → Privacy by hand.
KEYCHAIN_DIR="$HOME/Library/Keychains"
NEVER_INDEX_MARKER="$KEYCHAIN_DIR/.metadata_never_index"
if [[ -f "$NEVER_INDEX_MARKER" ]]; then
    log "Spotlight already excludes $KEYCHAIN_DIR via marker — skipping"
else
    touch "$NEVER_INDEX_MARKER"
    log "Created $NEVER_INDEX_MARKER — Spotlight will skip $KEYCHAIN_DIR on next scan"
fi

cat <<MSG

[setup] DONE. ✓
        Cert SHA-1: $CERT_HASH
        Dev bundle: $APP_BUNDLE_PATH

Next (one-time, in the GUI session as user '$USER'):
  1. Launch the dev app:

       open $APP_BUNDLE_PATH

  2. macOS will prompt for Microphone the first time the app tries to
     record. Click Allow.

  3. macOS may also prompt for Screen Recording. Allow it. Meeting
     detection does not need it, but it gates the app-audio capture when
     the Audio Recording grant is absent, and gives meetings their window
     title. Or pre-grant via System Settings → Privacy & Security →
     Screen & System Audio Recording → "+" → $APP_BUNDLE_PATH.

  4. Verify in System Settings → Privacy & Security:
       - Microphone               → MeetingTranscriber-Dev.app on
       - Screen & System Audio Recording → MeetingTranscriber-Dev.app on

After that, scripts/e2e-app.sh rebuilds + redeploys, the cert leaf SHA-1
stays $CERT_HASH across rebuilds, and TCC keeps the grants automatically.
MSG
