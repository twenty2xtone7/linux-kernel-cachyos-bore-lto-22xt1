#!/usr/bin/env bash
# Bound the CI cache: the persistent incremental kernel tree is retained.
# Remove temporary update trees and legacy per-version build dirs. Never
# touches dist/, release artifacts, or incremental/kernel itself.
# Usage: prune-cache.sh [--work-root DIR] [--keep N]   (--keep accepted for compat)
set -euo pipefail
ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=lib.sh
source "$ROOT_DIR/scripts/lib.sh"
while [[ $# -gt 0 ]]; do
    case "$1" in
        --work-root) WORK_ROOT="${2:?}"; shift 2 ;;
        --keep) shift 2 ;;
        *) die "unknown argument: $1" ;;
    esac
done
load_config ""
if [[ -d "$WORK_ROOT/incremental" ]]; then
    shopt -s nullglob
    for d in "$WORK_ROOT/incremental"/next-*; do
        [[ -d "$d" ]] || continue
        log "pruning temporary incremental tree: $d"
        rm -rf "$d"
    done
    shopt -u nullglob
fi
if [[ -d "$WORK_ROOT/builds" ]]; then
    shopt -s nullglob
    for d in "$WORK_ROOT/builds"/*; do
        [[ -d "$d" ]] || continue
        log "pruning legacy build cache: $d"
        rm -rf "$d"
    done
    shopt -u nullglob
fi
