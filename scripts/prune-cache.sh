#!/usr/bin/env bash
# Keep the CI cache bounded: retain the newest N persistent build trees and the
# verified source archive download.  Never touches dist/ or release artifacts.
# Usage: prune-cache.sh [--work-root DIR] [--keep N]
set -euo pipefail
ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=lib.sh
source "$ROOT_DIR/scripts/lib.sh"
KEEP=2
while [[ $# -gt 0 ]]; do
    case "$1" in
        --work-root) WORK_ROOT="${2:?}"; shift 2 ;;
        --keep) KEEP="${2:?}"; shift 2 ;;
        *) die "unknown argument: $1" ;;
    esac
done
load_config ""
[[ "$KEEP" =~ ^[0-9]+$ && "$KEEP" -ge 1 ]] || die "--keep must be >= 1"
[[ -d "$WORK_ROOT/builds" ]] || exit 0
mapfile -t dirs < <(find "$WORK_ROOT/builds" -mindepth 1 -maxdepth 1 -type d -printf '%T@ %p\n' | sort -nr | awk 'NR>'"$KEEP"' {print $2}')
for d in "${dirs[@]:-}"; do
    [[ -n "$d" ]] || continue
    log "pruning old CI build cache: $d"
    rm -rf "$d"
done
