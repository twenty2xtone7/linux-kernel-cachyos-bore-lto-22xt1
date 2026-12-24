#!/usr/bin/env bash
# Verify final kernel .config matches the persistent custom configuration and
# required CachyOS BORE + ThinLTO settings.  Usage: verify-config.sh <config> [custom.config]
set -euo pipefail
ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=lib.sh
source "$ROOT_DIR/scripts/lib.sh"

CONFIG="${1:?usage: verify-config.sh <config> [custom.config] [overrides.config|none]}"
CUSTOM_CONFIG="${2:-$ROOT_DIR/config/custom.config}"
OVERRIDES_CONFIG="${3-__auto__}"
if [[ "$OVERRIDES_CONFIG" == "__auto__" ]]; then
    if [[ -f "$ROOT_DIR/config/overrides.config" ]]; then
        OVERRIDES_CONFIG="$ROOT_DIR/config/overrides.config"
    else
        OVERRIDES_CONFIG="none"
    fi
fi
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
check_exact "CONFIG_DEBUG_INFO_NONE=y" "debug info disabled"

for forbidden in "CONFIG_LTO_NONE=y" "CONFIG_LTO_CLANG_FULL=y" "CONFIG_LTO_CLANG_THIN_DIST=y" \
                 "CONFIG_X86_NATIVE_CPU=y" "CONFIG_MZEN4=y" \
                 "CONFIG_DEBUG_INFO=y" "CONFIG_DEBUG_INFO_BTF=y" "CONFIG_DEBUG_INFO_BTF_MODULES=y"; do
    if grep -qxF "$forbidden" "$CONFIG"; then
        warn "forbidden config option enabled: $forbidden"
        fail=1
    fi
done

# Every custom overlay entry must survive olddefconfig unchanged.
overlay_files=("$CUSTOM_CONFIG")
if [[ "$OVERRIDES_CONFIG" != "none" && -f "$OVERRIDES_CONFIG" ]]; then
    overlay_files+=("$OVERRIDES_CONFIG")
fi
for overlay_file in "${overlay_files[@]}"; do
    [[ -f "$overlay_file" ]] || continue
    while IFS= read -r raw || [[ -n "$raw" ]]; do
        line="${raw%$'\r'}"
        if [[ -z "$line" ]]; then continue; fi
        if [[ "$line" =~ ^[[:space:]]*# ]] && [[ ! "$line" =~ ^#\ CONFIG_[A-Z0-9_]+\ is\ not\ set$ ]]; then
            continue
        fi
        check_exact "$line" "config overlay ($(basename "$overlay_file"))"
    done <"$overlay_file"
done
if [[ ! -f "$CUSTOM_CONFIG" ]]; then
    warn "custom config file not found: $CUSTOM_CONFIG"
    fail=1
fi

if [[ "$fail" -ne 0 ]]; then
    die "kernel configuration validation failed"
fi
log "kernel configuration validation passed"
