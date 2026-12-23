#!/usr/bin/env bash
# Verify final kernel .config matches the persistent custom configuration and
# required CachyOS BORE + ThinLTO settings.  Usage: verify-config.sh <config> [custom.config]
set -euo pipefail
ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=lib.sh
source "$ROOT_DIR/scripts/lib.sh"

CONFIG="${1:?usage: verify-config.sh <config> [custom.config]}"
CUSTOM_CONFIG="${2:-$ROOT_DIR/config/custom.config}"
[[ -f "$CONFIG" ]] || die "config not found: $CONFIG"

fail=0
check_exact() {
    local expected="$1" desc="$2"
    if ! grep -qxF "$expected" "$CONFIG"; then
        warn "config check failed: $desc (expected: $expected)"
        fail=1
    fi
}

# Required CachyOS / BORE / LTO settings.
check_exact "CONFIG_CACHY=y" "CachyOS config"
check_exact "CONFIG_SCHED_BORE=y" "BORE scheduler"
check_exact "CONFIG_LTO_CLANG_THIN=y" "Clang ThinLTO"
check_exact "CONFIG_GENERIC_CPU=y" "generic CPU baseline"
check_exact "# CONFIG_MZEN4 is not set" "not Zen4-only"
check_exact "# CONFIG_X86_NATIVE_CPU is not set" "not native-only"
check_exact "CONFIG_X86_64_VERSION=3" "x86-64-v3 baseline"

for forbidden in "CONFIG_LTO_NONE=y" "CONFIG_LTO_CLANG_FULL=y" "CONFIG_LTO_CLANG_THIN_DIST=y" \
                 "CONFIG_X86_NATIVE_CPU=y" "CONFIG_MZEN4=y"; do
    if grep -qxF "$forbidden" "$CONFIG"; then
        warn "forbidden config option enabled: $forbidden"
        fail=1
    fi
done

# Every custom overlay entry must survive olddefconfig unchanged.
if [[ -f "$CUSTOM_CONFIG" ]]; then
    while IFS= read -r raw || [[ -n "$raw" ]]; do
        line="${raw%$'\r'}"
        if [[ -z "$line" ]]; then continue; fi
        if [[ "$line" =~ ^[[:space:]]*# ]] && [[ ! "$line" =~ ^#\ CONFIG_[A-Z0-9_]+\ is\ not\ set$ ]]; then
            continue
        fi
        check_exact "$line" "custom config overlay"
    done <"$CUSTOM_CONFIG"
else
    warn "custom config file not found: $CUSTOM_CONFIG"
    fail=1
fi

if [[ "$fail" -ne 0 ]]; then
    die "kernel configuration validation failed"
fi
log "kernel configuration validation passed"
