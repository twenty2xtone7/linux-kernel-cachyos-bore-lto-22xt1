#!/usr/bin/env bash
# Sync the official CachyOS linux-cachyos-bore packaging snapshot.
# Usage: ./scripts/sync-upstream.sh [--verify] [--profile FILE]
set -euo pipefail
ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=lib.sh
source "$ROOT_DIR/scripts/lib.sh"

MODE="sync"
PROFILE=""
while [[ $# -gt 0 ]]; do
    case "$1" in
        --verify) MODE="verify"; shift ;;
        --profile) PROFILE="${2:?}"; shift 2 ;;
        -h|--help) sed -n '1,20p' "$0"; exit 0 ;;
        *) die "unknown argument: $1" ;;
    esac
done

load_config "$PROFILE"
require_cmd python3 git curl gpg
if [[ "$MODE" == "verify" ]]; then
    python3 "$ROOT_DIR/scripts/upstream_sync.py" --root "$ROOT_DIR" --verify
else
    python3 "$ROOT_DIR/scripts/upstream_sync.py" --root "$ROOT_DIR"
fi
