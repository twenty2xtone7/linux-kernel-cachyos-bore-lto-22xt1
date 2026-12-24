#!/usr/bin/env bash
# Show live build phase and BTF-module progress for the current or latest build.
# Reads the persistent build log; safe to run while makepkg is running.
#
# Usage: ./scripts/build-progress.sh [--work-root DIR] [--log FILE]
set -euo pipefail
ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=lib.sh
source "$ROOT_DIR/scripts/lib.sh"
load_config ""

LOG=""
while [[ $# -gt 0 ]]; do
    case "$1" in
        --work-root) WORK_ROOT="${2:?}"; shift 2 ;;
        --log) LOG="${2:?}"; shift 2 ;;
        *) die "unknown argument: $1" ;;
    esac
done
if [[ -z "$LOG" ]]; then
    LOG="$WORK_ROOT/incremental/logs/build.log"
fi
if [[ ! -f "$LOG" ]]; then
    die "build log not found: $LOG (no build started yet?)"
fi

TREE="$WORK_ROOT/incremental/kernel"
MODULES_ORDER="$TREE/modules.order"
TOTAL_MODULES=0
if [[ -f "$MODULES_ORDER" ]]; then
    TOTAL_MODULES="$(grep -c . "$MODULES_ORDER" || true)"
fi
BTF_MODULES="$(grep -c '^  BTF \[M\]' "$LOG" || true)"

PHASE="preparing"
if grep -q 'Finished making:' "$LOG"; then
    PHASE="complete"
elif grep -q '^  INSTALL /.*/usr/lib/modules' "$LOG"; then
    PHASE="packaging"
elif [[ "$BTF_MODULES" -gt 0 ]]; then
    PHASE="btf-modules"
elif grep -q '^  BTF     \.tmp_vmlinux1' "$LOG"; then
    PHASE="btf-vmlinux"
elif grep -q '^  LD      vmlinux\.o' "$LOG"; then
    PHASE="link-vmlinux"
elif grep -q '^  CC ' "$LOG"; then
    PHASE="compile"
fi

if grep -q '^  BTF \[M\]' "$LOG" || grep -q '^  INSTALL /.*/usr/lib/modules' "$LOG" || [[ "$PHASE" == "complete" ]]; then
    VMLINUX_BTF="done"
elif grep -q '^  BTF     \.tmp_vmlinux1' "$LOG"; then
    VMLINUX_BTF="running"
else
    VMLINUX_BTF="not-started"
fi

printf '[kernel-ci] phase: %s\n' "$PHASE"
printf '[kernel-ci] vmlinux BTF: %s\n' "$VMLINUX_BTF"
if [[ "$TOTAL_MODULES" -gt 0 ]]; then
    pct="$(awk -v done="$BTF_MODULES" -v total="$TOTAL_MODULES" 'BEGIN { printf "%.1f", (done / total) * 100 }')"
    printf 'BTF=%d of ~%d (%s%%)\n' "$BTF_MODULES" "$TOTAL_MODULES" "$pct"
else
    printf 'BTF=%d (modules.order not available yet)\n' "$BTF_MODULES"
fi
printf '[kernel-ci] log: %s\n' "$LOG"
