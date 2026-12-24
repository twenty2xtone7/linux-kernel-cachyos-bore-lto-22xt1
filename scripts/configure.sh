#!/usr/bin/env bash
# Prepare/refresh the persistent kernel tree and open an interactive kernel
# configuration UI (menuconfig by default). Only changes relative to the
# baseline are saved to config/overrides.config; required BORE/LTO settings in
# config/custom.config are enforced and cannot be disabled.
#
# Usage: ./scripts/configure.sh [--menuconfig|--nconfig|--xconfig] [--skip-deps]
set -euo pipefail
ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=lib.sh
source "$ROOT_DIR/scripts/lib.sh"

MENU="menuconfig"
SKIP_DEPS=0
while [[ $# -gt 0 ]]; do
    case "$1" in
        --menuconfig) MENU="menuconfig"; shift ;;
        --nconfig) MENU="nconfig"; shift ;;
        --xconfig) MENU="xconfig"; shift ;;
        --skip-deps) SKIP_DEPS=1; shift ;;
        -h|--help) sed -n '1,12p' "$0"; exit 0 ;;
        *) die "unknown argument: $1" ;;
    esac
done
load_config ""
if [[ ! -t 0 || ! -t 1 ]]; then
    die "interactive configuration needs a terminal (run ./scripts/configure.sh from your terminal)"
fi

BUILD_ARGS=(--prepare-only --skip-prepare)
if [[ "$SKIP_DEPS" -eq 1 ]]; then BUILD_ARGS+=(--skip-deps); fi
log "preparing kernel tree for interactive configuration"
"$ROOT_DIR/scripts/build.sh" "${BUILD_ARGS[@]}"

INCR_ROOT="$WORK_ROOT/incremental"
KERNEL_TREE="$INCR_ROOT/kernel"
PKGBUILD_DIR="$INCR_ROOT/pkgbuild"
BASELINE="$INCR_ROOT/baseline.config"
OVERRIDES="$ROOT_DIR/config/overrides.config"

[[ -f "$KERNEL_TREE/.config" ]] || die "kernel .config missing after prepare"
[[ -f "$BASELINE" ]] || die "baseline config missing after prepare: $BASELINE"
[[ -f "$PKGBUILD_DIR/PKGBUILD" ]] || die "generated PKGBUILD missing after prepare"

log "opening $MENU (changes are saved to config/overrides.config after exit)"
(
    export srcdir="$PKGBUILD_DIR/src"
    export startdir="$PKGBUILD_DIR"
    export pkgdir="$startdir/pkg"
    export MAKE_JOBS="${MAKE_JOBS:-7}"
    export CUSTOM_KCFLAGS="${CUSTOM_KCFLAGS:-}"
    export LLVM_PARALLEL_LINK_JOBS="${LTO_LINK_JOBS:-1}"
    export SOURCE_DATE_EPOCH="${SOURCE_DATE_EPOCH:-0}"
    export XDG_DATA_HOME="${XDG_DATA_HOME:-$HOME/.local/share}"
    error()   { printf 'ERROR: %s\n' "$*" >&2; }
    warning() { printf 'WARNING: %s\n' "$*" >&2; }
    msg2()    { printf '  -> %s\n' "$*"; }
    plain()   { printf '%s\n' "$*"; }
    # shellcheck disable=SC1090
    source "$PKGBUILD_DIR/PKGBUILD"
    cd "$srcdir"
    cd "$_srcname"
    make "${BUILD_FLAGS[@]}" "$MENU"
)

# Required CachyOS/BORE/ThinLTO options must remain intact.
if ! "$ROOT_DIR/scripts/verify-config.sh" "$KERNEL_TREE/.config" "$ROOT_DIR/config/custom.config" none; then
    die "required BORE/LTO/kernel baseline options changed; overrides not saved (re-run configure and keep them enabled)"
fi

python3 "$ROOT_DIR/scripts/config-diff.py" \
    --baseline "$BASELINE" --config "$KERNEL_TREE/.config" --output "$OVERRIDES"
"$ROOT_DIR/scripts/verify-config.sh" "$KERNEL_TREE/.config" "$ROOT_DIR/config/custom.config" "$OVERRIDES"
log "configuration saved. Commit config/overrides.config if you want it tracked."
log "next: ./scripts/update-local.sh --no-install   (or ./scripts/build.sh)"
