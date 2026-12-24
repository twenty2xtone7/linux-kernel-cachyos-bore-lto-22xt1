#!/usr/bin/env bash
# Shared shell helpers.  Source this file from repository scripts.

set -euo pipefail

ROOT_DIR="${ROOT_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"

log()  { printf '[kernel-ci] %s\n' "$*"; }
warn() { printf '[kernel-ci] WARNING: %s\n' "$*" >&2; }
die()  { printf '[kernel-ci] ERROR: %s\n' "$*" >&2; exit 1; }

# load_config [profile-file]
# Sources config/build.conf, then an optional profile file, and normalises
# paths.  Environment variables and profile values override build.conf.
load_config() {
    local profile="${1:-}"
    # shellcheck source=../config/build.conf
    source "$ROOT_DIR/config/build.conf"
    if [[ -n "$profile" ]]; then
        [[ -f "$profile" ]] || die "profile not found: $profile"
        # shellcheck disable=SC1090
        source "$profile"
    fi

    : "${PKG_NAME:=linux-cachyos-bolt-22xt1}"
    : "${KERNEL_SUFFIX:=cachyos-bolt-22xt1}"
    : "${UPSTREAM_REPO:=CachyOS/linux-cachyos}"
    : "${UPSTREAM_BRANCH:=master}"
    : "${UPSTREAM_DIR:=linux-cachyos-bore}"
    : "${UPSTREAM_PATCHES_REPO:=CachyOS/kernel-patches}"
    : "${UPSTREAM_PATCHES_BRANCH:=master}"
    : "${UPSTREAM_VARIANT:=bore}"
    : "${LTO_MODE:=thin}"
    : "${LTO_SUFFIX:=yes}"
    : "${GCC_SUFFIX:=no}"
    : "${PROCESSOR_OPT:=generic_v3}"
    : "${CUSTOM_KCFLAGS:=-mtune=znver1}"
    : "${MAKE_JOBS:=7}"
    : "${MAKE_LOAD:=7}"
    : "${LTO_LINK_JOBS:=1}"
    : "${USE_CCACHE:=yes}"
    : "${CCACHE_DIR:=${XDG_CACHE_HOME:-$HOME/.cache}/ccache}"
    : "${LOCALMODCFG:=yes}"
    : "${WORK_ROOT:=${XDG_CACHE_HOME:-$HOME/.cache}/cachyos-kernel-ci}"
    : "${DIST_ROOT:=$ROOT_DIR/dist}"

    # This repository builds ONLY the BORE + Clang LTO kernel.  Refuse profiles
    # that silently turn it into a non-LTO or non-BORE kernel.
    [[ "$UPSTREAM_VARIANT" == "bore" ]] || die "only the BORE scheduler is supported (UPSTREAM_VARIANT=$UPSTREAM_VARIANT)"
    [[ "$LTO_MODE" != "none" ]] || die "LTO must stay enabled for linux-cachyos-bolt-22xt1"
    [[ "$LTO_SUFFIX" == "yes" ]] || die "LTO package suffix must stay enabled"
    [[ "$PKG_NAME" == *bolt* || "$PKG_NAME" == *bore-lto* ]] || \
        die "PKG_NAME must identify the BOLT/BORE+LTO variant: $PKG_NAME"
    [[ "$KERNEL_SUFFIX" == *bolt* || "$KERNEL_SUFFIX" == *bore-lto* ]] || \
        die "KERNEL_SUFFIX must identify the BOLT/BORE+LTO variant: $KERNEL_SUFFIX"

    # Keep paths stable even when scripts are invoked from another cwd.
    if [[ "$WORK_ROOT" != /* ]]; then WORK_ROOT="$ROOT_DIR/$WORK_ROOT"; fi
    if [[ "$DIST_ROOT" != /* ]]; then DIST_ROOT="$ROOT_DIR/$DIST_ROOT"; fi
    if [[ "$CCACHE_DIR" != /* ]]; then CCACHE_DIR="$ROOT_DIR/$CCACHE_DIR"; fi
    case "$USE_CCACHE" in yes|no) ;; *) die "USE_CCACHE must be yes or no: $USE_CCACHE" ;; esac
    case "$LOCALMODCFG" in yes|no) ;; *) die "LOCALMODCFG must be yes or no: $LOCALMODCFG" ;; esac
    export PKG_NAME KERNEL_SUFFIX UPSTREAM_REPO UPSTREAM_BRANCH UPSTREAM_DIR
    export UPSTREAM_PATCHES_REPO UPSTREAM_PATCHES_BRANCH UPSTREAM_VARIANT
    export LTO_MODE LTO_SUFFIX GCC_SUFFIX PROCESSOR_OPT CUSTOM_KCFLAGS
    export MAKE_JOBS MAKE_LOAD LTO_LINK_JOBS WORK_ROOT DIST_ROOT
    export USE_CCACHE CCACHE_DIR LOCALMODCFG
    export ROOT_DIR
}

require_cmd() {
    local c
    for c in "$@"; do
        command -v "$c" >/dev/null 2>&1 || die "required command not found: $c"
    done
}

sha256_file() {
    sha256sum "$1" | awk '{print $1}'
}

sha256_string() {
    printf '%s' "$1" | sha256sum | awk '{print $1}'
}

b2sum_file() {
    b2sum "$1" | awk '{print $1}'
}

# lock_value <lock.json> <python-expression over `lock`>
lock_value() {
    python3 - "$1" "$2" <<'PY'
import json, sys
path, expr = sys.argv[1], sys.argv[2]
with open(path, encoding="utf-8") as f:
    lock = json.load(f)
val = eval(expr, {"__builtins__": {}}, {"lock": lock, "len": len, "sorted": sorted, "str": str})
if isinstance(val, (dict, list)):
    print(json.dumps(val, sort_keys=True, separators=(",", ":")))
elif isinstance(val, bool):
    print("true" if val else "false")
elif val is None:
    print("")
else:
    print(val)
PY
}

# Fingerprint of a file list (stable sorted sha256 values).
files_fingerprint() {
    local f
    for f in "$@"; do
        [[ -f "$f" ]] || die "fingerprint input missing: $f"
        printf '%s  %s\n' "$(sha256_file "$f")" "${f#"$ROOT_DIR"/}"
    done | LC_ALL=C sort | sha256sum | awk '{print $1}'
}

ensure_work_dirs() {
    mkdir -p "$WORK_ROOT/downloads" "$WORK_ROOT/builds"
    mkdir -p "$DIST_ROOT"
    if [[ "$USE_CCACHE" == "yes" ]]; then
        mkdir -p "$CCACHE_DIR"
    fi
}

# Read the lock and print one value or fail with a readable error.
require_lock() {
    local lock="$ROOT_DIR/upstream/lock.json"
    [[ -f "$lock" ]] || die "upstream/lock.json missing; run ./scripts/sync-upstream.sh"
    printf '%s\n' "$lock"
}

run_logged() {
    local logfile="$1"; shift
    mkdir -p "$(dirname "$logfile")"
    : >"$logfile"
    if ! "$@" >>"$logfile" 2>&1; then
        warn "command failed; last 80 log lines ($logfile):"
        tail -n 80 "$logfile" >&2 || true
        return 1
    fi
}
