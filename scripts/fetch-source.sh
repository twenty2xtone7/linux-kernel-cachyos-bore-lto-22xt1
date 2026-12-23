#!/usr/bin/env bash
# Download (or reuse) the official CachyOS kernel source tarball and verify:
#   1. Detached GPG signature against the pinned upstream validpgpkeys.
#   2. Upstream b2sum from the official PKGBUILD.
# The archive is cached under $WORK_ROOT/downloads and never re-downloaded if
# it still verifies.
#
# Usage: fetch-source.sh [--work-root DIR] [--profile FILE]
set -euo pipefail
ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=lib.sh
source "$ROOT_DIR/scripts/lib.sh"

while [[ $# -gt 0 ]]; do
    case "$1" in
        --work-root) WORK_ROOT="${2:?}"; shift 2 ;;
        --profile) PROFILE="${2:?}"; shift 2 ;;
        *) die "unknown argument: $1" ;;
    esac
done
load_config "${PROFILE:-}"
require_cmd curl gpg b2sum sha256sum python3
LOCK="$(require_lock)"
URL="$(lock_value "$LOCK" 'lock["kernel_source"]["url"]')"
ASC="$ROOT_DIR/$(lock_value "$LOCK" 'lock["kernel_source"]["asc_local_path"]')"
FILENAME="$(lock_value "$LOCK" 'lock["kernel_source"]["filename"]')"
EXPECTED_B2="$(lock_value "$LOCK" 'lock["kernel_source"]["b2sum"]')"
VALID_KEYS="$(lock_value "$LOCK" 'lock["validpgpkeys"]')"

mkdir -p "$WORK_ROOT/downloads" "$WORK_ROOT/logs"
ARCHIVE="$WORK_ROOT/downloads/$FILENAME"
VERIFY_LOG="$WORK_ROOT/logs/source-verify.log"

verify_archive() {
    local archive="$1" asc="$2"
    [[ -s "$archive" && -s "$asc" ]] || return 1
    if ! "$ROOT_DIR/scripts/verify-source.sh" --archive "$archive" --asc "$asc" \
            --b2sum "$EXPECTED_B2" >"$VERIFY_LOG" 2>&1; then
        return 1
    fi
    return 0
}

if verify_archive "$ARCHIVE" "$ASC"; then
    log "using cached verified source: $ARCHIVE"
else
    [[ -s "$ASC" ]] || die "detached signature missing: $ASC (run sync-upstream.sh)"
    log "downloading kernel source: $URL"
    part="$ARCHIVE.part"
    rm -f "$part"
    # Resume is intentionally not combined with a fresh file; retry-all-errors
    # handles transient GitHub/mirror failures.
    curl -fL --retry 10 --retry-delay 4 --retry-all-errors --connect-timeout 30 \
        --output "$part" "$URL"
    if ! verify_archive "$part" "$ASC"; then
        warn "verification failed; inspect $VERIFY_LOG"
        cat "$VERIFY_LOG" >&2 || true
        rm -f "$part"
        die "downloaded kernel source failed GPG/b2sum verification"
    fi
    mv -f "$part" "$ARCHIVE"
    log "source verified: $ARCHIVE"
fi
sha256sum "$ARCHIVE" | tee "$WORK_ROOT/logs/source.sha256"
