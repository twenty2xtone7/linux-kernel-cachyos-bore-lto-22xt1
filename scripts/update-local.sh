#!/usr/bin/env bash
# One-command local update: sync latest CachyOS BORE LTO, incremental build +
# validate + package, then install the validated build (preserving the official
# kernel and backing up the previous custom kernel).
#
# Usage: ./scripts/update-local.sh [build options] [--no-install]
set -euo pipefail
ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=lib.sh
source "$ROOT_DIR/scripts/lib.sh"

INSTALL=1
DRY_RUN=0
PASS_ARGS=()
while [[ $# -gt 0 ]]; do
    case "$1" in
        --no-install) INSTALL=0; shift ;;
        --dry-run) DRY_RUN=1; PASS_ARGS+=("$1"); shift ;;
        *) PASS_ARGS+=("$1"); shift ;;
    esac
done
load_config ""

log "syncing latest official CachyOS BORE LTO snapshot"
"$ROOT_DIR/scripts/sync-upstream.sh"
log "building/updating persistent incremental tree"
"$ROOT_DIR/scripts/build.sh" "${PASS_ARGS[@]}"

if [[ "$DRY_RUN" -eq 1 || "$INSTALL" -eq 0 ]]; then
    log "build finished without install"
    exit 0
fi
if [[ "$EUID" -eq 0 ]]; then
    exec "$ROOT_DIR/scripts/install-local.sh"
else
    log "installing validated build (sudo required for pacman/mkinitcpio)"
    exec sudo "$ROOT_DIR/scripts/install-local.sh"
fi
