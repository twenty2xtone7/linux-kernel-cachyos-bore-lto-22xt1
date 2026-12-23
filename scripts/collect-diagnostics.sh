#!/usr/bin/env bash
# Collect build logs and failure diagnostics for local debugging and CI upload.
# Usage: collect-diagnostics.sh [--out DIR] [--work-root DIR] [--profile FILE]
set -euo pipefail
ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=lib.sh
source "$ROOT_DIR/scripts/lib.sh"

OUT="" PROFILE=""
while [[ $# -gt 0 ]]; do
    case "$1" in
        --out) OUT="${2:?}"; shift 2 ;;
        --work-root) WORK_ROOT="${2:?}"; shift 2 ;;
        --profile) PROFILE="${2:?}"; shift 2 ;;
        *) die "unknown argument: $1" ;;
    esac
done
load_config "$PROFILE"
: "${OUT:=$WORK_ROOT/diagnostics}"
mkdir -p "$OUT"

{
    echo "date=$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    echo "hostname=$(hostname)"
    echo "uname=$(uname -a)"
    echo "user=$(id)"
    echo "cpu=$(nproc) cores"
    echo "memory:"; free -h || true
    echo "disk:"; df -h "$WORK_ROOT" "$ROOT_DIR" /tmp 2>&1 || true
    echo "tools:"
    for c in clang ld.lld llvm-ar llvm-nm llvm-strip pahole bc bison flex rustc cargo bindgen makepkg pacman b2sum gpg; do
        printf '%-12s ' "$c"
        command -v "$c" || echo "MISSING"
    done
    clang --version 2>&1 | head -2 || true
    ld.lld --version 2>&1 | head -2 || true
    rustc --version 2>&1 | head -1 || true
    pacman -Q 2>/dev/null | grep -E '^(clang|llvm|lld|pahole|rust|rust-bindgen|rust-src|base-devel|binutils|glibc) ' || true
} >"$OUT/environment.txt" 2>&1

if [[ -d "$WORK_ROOT/logs" ]]; then
    cp -a "$WORK_ROOT/logs/." "$OUT/" 2>/dev/null || true
fi
if [[ -d "$WORK_ROOT/incremental" ]]; then
    mkdir -p "$OUT/incremental"
    [[ -d "$WORK_ROOT/incremental/logs" ]] && cp -a "$WORK_ROOT/incremental/logs/." "$OUT/incremental/" 2>/dev/null || true
    for f in build-state.json source-state.json; do
        [[ -f "$WORK_ROOT/incremental/$f" ]] && cp -f "$WORK_ROOT/incremental/$f" "$OUT/$f" 2>/dev/null || true
    done
    # Save .rej context if a patch conflicted; never modify the tree.
    find "$WORK_ROOT/incremental" -maxdepth 5 -type f -name '*.rej' \
        -exec cp --parents {} "$OUT/" \; 2>/dev/null || true
fi
# Legacy per-version build dirs, if present.
if [[ -d "$WORK_ROOT/builds" ]]; then
    for bdir in "$WORK_ROOT/builds"/*/; do
        [[ -d "$bdir" ]] || continue
        safe="$(basename "$bdir")"
        mkdir -p "$OUT/$safe/logs"
        [[ -d "$bdir/logs" ]] && cp -a "$bdir/logs/." "$OUT/$safe/logs/" 2>/dev/null || true
        [[ -f "$bdir/build-state.json" ]] && cp -f "$bdir/build-state.json" "$OUT/$safe/" 2>/dev/null || true
        find "$bdir/src" -maxdepth 4 -type f -name '*.rej' -exec cp --parents {} "$OUT/$safe/" \; 2>/dev/null || true
    done
fi
# Keep diagnostics small enough for artifact upload.
find "$OUT" -type f -name '*.log' -size +0 -exec tail -c 200000 {} \; >/dev/null 2>&1 || true
log "diagnostics collected in $OUT"
