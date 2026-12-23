#!/usr/bin/env bash
# Verify a kernel source archive's detached GPG signature using only the pinned
# upstream public keys in upstream/keys/, and verify its official b2sum.
# Usage: verify-source.sh --archive FILE --asc FILE --b2sum HEX
set -euo pipefail
ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=lib.sh
source "$ROOT_DIR/scripts/lib.sh"

ARCHIVE="" ASC="" EXPECTED_B2=""
while [[ $# -gt 0 ]]; do
    case "$1" in
        --archive) ARCHIVE="${2:?}"; shift 2 ;;
        --asc) ASC="${2:?}"; shift 2 ;;
        --b2sum) EXPECTED_B2="${2:?}"; shift 2 ;;
        *) die "unknown argument: $1" ;;
    esac
done
[[ -s "$ARCHIVE" ]] || die "archive missing: $ARCHIVE"
[[ -s "$ASC" ]] || die "signature missing: $ASC"
[[ -n "$EXPECTED_B2" ]] || die "expected b2sum required"
require_cmd gpg b2sum

# Allowed keys come from upstream/lock.json and upstream/keys.
LOCK="$(require_lock)"
ALLOWED="$(lock_value "$LOCK" 'lock["validpgpkeys"]' | tr -d '[]" ' | tr ',' '\n')"
GNUPGHOME="$(mktemp -d)"
trap 'rm -rf "$GNUPGHOME"' EXIT
chmod 700 "$GNUPGHOME"
if ! gpg --homedir "$GNUPGHOME" --batch --quiet --import "$ROOT_DIR"/upstream/keys/*.asc 2>/dev/null; then
    die "failed to import pinned upstream keys from upstream/keys/"
fi

# GPG escapes the filename when it contains special chars; verify by piping the
# detached signature and archive explicitly.
gpg_status="$(mktemp)"
trap 'rm -rf "$GNUPGHOME" "$gpg_status"' EXIT
if ! gpg --homedir "$GNUPGHOME" --batch --status-fd 3 \
        --verify "$ASC" "$ARCHIVE" 3>"$gpg_status" >/dev/null 2>&1; then
    cat "$gpg_status" >&2 || true
    die "GPG signature verification failed for $ARCHIVE"
fi
signer="$(awk '$2=="VALIDSIG"{print $3; exit}' "$gpg_status")"
[[ -n "$signer" ]] || die "no VALIDSIG returned for $ARCHIVE"
found=0
while IFS= read -r key; do
    [[ -n "$key" ]] || continue
    if [[ "${signer^^}" == "${key^^}" ]]; then found=1; fi
done <<<"$ALLOWED"
[[ "$found" -eq 1 ]] || die "signed by untrusted fingerprint $signer (allowed: $ALLOWED)"

actual="$(b2sum "$ARCHIVE" | awk '{print $1}')"
if [[ "$actual" != "$EXPECTED_B2" ]]; then
    die "b2sum mismatch for $ARCHIVE (expected $EXPECTED_B2, got $actual)"
fi
log "source signature ($signer) and b2sum verified"
