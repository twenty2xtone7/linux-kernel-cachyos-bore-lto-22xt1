#!/usr/bin/env bash
# Verify upstream snapshot hashes, package naming and local build prerequisites.
set -euo pipefail
ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=lib.sh
source "$ROOT_DIR/scripts/lib.sh"
load_config "${1:-}"
python3 "$ROOT_DIR/scripts/upstream_sync.py" --root "$ROOT_DIR" --verify
log "upstream check ok"
