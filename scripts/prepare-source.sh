#!/usr/bin/env bash
# Prepare a persistent kernel source tree using the official CachyOS PKGBUILD
# prepare() logic, then apply our persistent custom config overlay and verify
# the result.  Run once per fresh build tree; incremental builds skip this.
#
# Usage: prepare-source.sh --src-dir DIR --pkgbuild FILE --upstream-config FILE \
#          --custom-config FILE --patches-dir DIR --fingerprint FP
set -euo pipefail
ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=lib.sh
source "$ROOT_DIR/scripts/lib.sh"

SRC_DIR="" PKGBUILD="" UPSTREAM_CONFIG="" CUSTOM_CONFIG="" PATCHES_DIR="" FINGERPRINT=""
OVERRIDES_CONFIG="" BASELINE_FILE=""
CONFIG_ONLY=0
SKIP_PREPARE=0
while [[ $# -gt 0 ]]; do
    case "$1" in
        --src-dir) SRC_DIR="${2:?}"; shift 2 ;;
        --pkgbuild) PKGBUILD="${2:?}"; shift 2 ;;
        --upstream-config) UPSTREAM_CONFIG="${2:?}"; shift 2 ;;
        --custom-config) CUSTOM_CONFIG="${2:?}"; shift 2 ;;
        --overrides-config) OVERRIDES_CONFIG="${2:?}"; shift 2 ;;
        --baseline-file) BASELINE_FILE="${2:?}"; shift 2 ;;
        --patches-dir) PATCHES_DIR="${2:?}"; shift 2 ;;
        --fingerprint) FINGERPRINT="${2:?}"; shift 2 ;;
        --configure-only) CONFIG_ONLY=1; shift ;;
        --skip-prepare) SKIP_PREPARE=1; shift ;;
        *) die "unknown argument: $1" ;;
    esac
done

[[ -d "$SRC_DIR" ]] || die "source dir not found: $SRC_DIR"
[[ -f "$PKGBUILD" ]] || die "generated PKGBUILD not found: $PKGBUILD"
[[ -f "$UPSTREAM_CONFIG" ]] || die "upstream config not found: $UPSTREAM_CONFIG"
[[ -f "$CUSTOM_CONFIG" ]] || die "custom config not found: $CUSTOM_CONFIG"
[[ -d "$PATCHES_DIR" ]] || die "patches dir not found: $PATCHES_DIR"

# Staging files expected by the official PKGBUILD prepare().
if [[ "$CONFIG_ONLY" -eq 0 ]]; then
    cp -f "$UPSTREAM_CONFIG" "$SRC_DIR/config"
    staged_patches=()
    shopt -s nullglob
    for p in "$PATCHES_DIR"/*.patch; do
        cp -f "$p" "$SRC_DIR/$(basename "$p")"
        staged_patches+=("$(basename "$p")")
    done
    shopt -u nullglob
    [[ ${#staged_patches[@]} -gt 0 ]] || die "no patches staged in $PATCHES_DIR"
fi

# makepkg helper functions used by the PKGBUILD functions; provide minimal
# versions when sourcing the PKGBUILD outside makepkg.
error()   { printf 'ERROR: %s\n' "$*" >&2; }
warning() { printf 'WARNING: %s\n' "$*" >&2; }
msg2()    { printf '  -> %s\n' "$*"; }
plain()   { printf '%s\n' "$*"; }

# These variables are normally set by makepkg before source/build/package.
export srcdir="$SRC_DIR"
export startdir="$(dirname "$PKGBUILD")"
export pkgdir="$startdir/pkg"
mkdir -p "$pkgdir"

# Make sure our build environment is exported for the PKGBUILD top-level.
export MAKE_JOBS="${MAKE_JOBS:-3}"
export CUSTOM_KCFLAGS="${CUSTOM_KCFLAGS:-}"
export LLVM_PARALLEL_LINK_JOBS="${LTO_LINK_JOBS:-1}"

# shellcheck disable=SC1090
# Upstream PKGBUILD references XDG_DATA_HOME with nounset enabled.
export XDG_DATA_HOME="${XDG_DATA_HOME:-$HOME/.local/share}"
source "$PKGBUILD"

[[ "$pkgbase" == "$PKG_NAME" ]] || die "generated PKGBUILD pkgbase=$pkgbase, expected $PKG_NAME"
[[ "$_cpusched" == "bore" ]] || die "generated PKGBUILD cpusched=$_cpusched, expected bore"
[[ "$_use_llvm_lto" != "none" ]] || die "refusing to build without LTO"

cd "$SRC_DIR"
if [[ "$CONFIG_ONLY" -eq 0 ]]; then
    log "running official CachyOS prepare()"
    if [[ "$SKIP_PREPARE" -eq 1 ]]; then
        # Interactive configuration only needs patches + .config; upstream
        # prepare() calls `make prepare` and `make config`, which compile host
        # tools/Rust bindings and can be slow or OOM. Skip just those two.
        make() {
            local last=""
            if [[ $# -gt 0 ]]; then last="${!#}"; fi
            case "$last" in
                prepare|config) return 0 ;;
                *) command make "$@" ;;
            esac
        }
    fi
    # Upstream prepare() uses `yes "" | make config`; with pipefail that can
    # report 141 (SIGPIPE) even when make succeeds, so mirror makepkg's shell.
    set +o pipefail
    if ! prepare; then
        set -o pipefail
        die "official CachyOS prepare() failed"
    fi
    set -o pipefail
    if [[ "$SKIP_PREPARE" -eq 1 ]]; then unset -f make; fi

    # Apply persistent custom config overlay after upstream selections.
    "$ROOT_DIR/scripts/apply-custom-config.sh" "$CUSTOM_CONFIG" "$SRC_DIR/$_srcname"
    make -C "$SRC_DIR/$_srcname" "${BUILD_FLAGS[@]}" olddefconfig
    if [[ "$SKIP_PREPARE" -eq 0 ]]; then
        make -C "$SRC_DIR/$_srcname" "${BUILD_FLAGS[@]}" prepare
    fi
    "$ROOT_DIR/scripts/verify-config.sh" "$SRC_DIR/$_srcname/.config" "$CUSTOM_CONFIG" none

    # Baseline without interactive overrides, used by configure.sh to compute
    # a minimal persistent diff.
    if [[ -n "$BASELINE_FILE" ]]; then
        mkdir -p "$(dirname "$BASELINE_FILE")"
        cp -f "$SRC_DIR/$_srcname/.config" "$BASELINE_FILE"
    fi

    if [[ -f "$OVERRIDES_CONFIG" ]]; then
        if grep -qE '^(CONFIG_[A-Za-z0-9_]+=|# CONFIG_[A-Za-z0-9_]+ is not set$)' "$OVERRIDES_CONFIG"; then
            log "applying persistent interactive config overrides"
            "$ROOT_DIR/scripts/apply-custom-config.sh" "$OVERRIDES_CONFIG" "$SRC_DIR/$_srcname"
            make -C "$SRC_DIR/$_srcname" "${BUILD_FLAGS[@]}" olddefconfig
            if [[ "$SKIP_PREPARE" -eq 0 ]]; then
                make -C "$SRC_DIR/$_srcname" "${BUILD_FLAGS[@]}" prepare
            fi
        fi
    fi
else
    log "refreshing configuration in persistent incremental tree"
    make -C "$SRC_DIR/$_srcname" "${BUILD_FLAGS[@]}" olddefconfig
    if [[ "$SKIP_PREPARE" -eq 0 ]]; then
        make -C "$SRC_DIR/$_srcname" "${BUILD_FLAGS[@]}" prepare
    fi
fi
make -C "$SRC_DIR/$_srcname" -s kernelrelease >"$SRC_DIR/$_srcname/version"
if [[ -n "$OVERRIDES_CONFIG" && -f "$OVERRIDES_CONFIG" ]]; then
    "$ROOT_DIR/scripts/verify-config.sh" "$SRC_DIR/$_srcname/.config" "$CUSTOM_CONFIG" "$OVERRIDES_CONFIG"
else
    "$ROOT_DIR/scripts/verify-config.sh" "$SRC_DIR/$_srcname/.config" "$CUSTOM_CONFIG" none
fi

# Any rejected hunk is a hard conflict; never continue with a partial patchset.
if find -L "$SRC_DIR/$_srcname" -type f -name '*.rej' -print -quit | grep -q .; then
    find -L "$SRC_DIR/$_srcname" -type f -name '*.rej' -print >&2 || true
    die "patch conflicts detected (.rej files); resolve patch set before building"
fi

release="$(tr -d '\n' <"$SRC_DIR/$_srcname/version")"
expected_suffix="${KERNEL_SUFFIX:-cachyos-bore-lto-custom}"
[[ "$release" == *"$expected_suffix"* ]] || die "kernel release '$release' missing custom suffix '$expected_suffix'"
[[ "$release" == "${pkgver}-${pkgrel}-${expected_suffix}" ]] || \
    die "unexpected kernel release '$release' (expected ${pkgver}-${pkgrel}-${expected_suffix})"

if [[ -n "$FINGERPRINT" ]]; then
    printf '%s\n' "$FINGERPRINT" >"$startdir/.prepared"
fi
log "prepared $pkgbase kernel release $release"
