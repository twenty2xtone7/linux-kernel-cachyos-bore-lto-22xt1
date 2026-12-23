#!/usr/bin/env bash
# Apply config/custom.config onto an existing kernel .config using the kernel's
# own scripts/config.  Strict: unknown/malformed lines or failed settings abort.
# Usage: apply-custom-config.sh <custom.config> <kernel-source-dir>
set -euo pipefail
ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=lib.sh
source "$ROOT_DIR/scripts/lib.sh"

CUSTOM_CONFIG="${1:?usage: apply-custom-config.sh <custom.config> <kernel-source-dir>}"
SRC_DIR="${2:?usage: apply-custom-config.sh <custom.config> <kernel-source-dir>}"
CONFIG_FILE="$SRC_DIR/.config"
SCRIPTS_CONFIG="$SRC_DIR/scripts/config"

[[ -f "$CUSTOM_CONFIG" ]] || die "custom config not found: $CUSTOM_CONFIG"
[[ -f "$CONFIG_FILE" ]] || die "kernel .config not found: $CONFIG_FILE"
[[ -x "$SCRIPTS_CONFIG" || -f "$SCRIPTS_CONFIG" ]] || die "kernel scripts/config not found in $SRC_DIR"

apply_line() {
    local line="$1" name val
    if [[ "$line" =~ ^#\ ([A-Z0-9_]+)\ is\ not\ set$ ]]; then
        name="${BASH_REMATCH[1]}"
        "$SCRIPTS_CONFIG" --file "$CONFIG_FILE" --disable "$name"
    elif [[ "$line" =~ ^(CONFIG_[A-Z0-9_]+)=y$ ]]; then
        name="${BASH_REMATCH[1]}"
        "$SCRIPTS_CONFIG" --file "$CONFIG_FILE" --enable "$name"
    elif [[ "$line" =~ ^(CONFIG_[A-Z0-9_]+)=m$ ]]; then
        name="${BASH_REMATCH[1]}"
        "$SCRIPTS_CONFIG" --file "$CONFIG_FILE" --module "$name"
    elif [[ "$line" =~ ^(CONFIG_[A-Z0-9_]+)="(.*)"$ ]]; then
        name="${BASH_REMATCH[1]}"; val="${BASH_REMATCH[2]}"
        "$SCRIPTS_CONFIG" --file "$CONFIG_FILE" --set-str "$name" "$val"
    elif [[ "$line" =~ ^(CONFIG_[A-Z0-9_]+)=(-?[0-9]+)$ ]]; then
        name="${BASH_REMATCH[1]}"; val="${BASH_REMATCH[2]}"
        "$SCRIPTS_CONFIG" --file "$CONFIG_FILE" --set-val "$name" "$val"
    else
        die "malformed custom config line: $line"
    fi
}

while IFS= read -r raw || [[ -n "$raw" ]]; do
    line="${raw%$'\r'}"
    if [[ -z "$line" ]]; then continue; fi
    if [[ "$line" =~ ^[[:space:]]*# ]] && [[ ! "$line" =~ ^#\ CONFIG_[A-Z0-9_]+\ is\ not\ set$ ]]; then
        continue
    fi
    apply_line "$line"
done <"$CUSTOM_CONFIG"

log "applied custom config overlay from $CUSTOM_CONFIG"
