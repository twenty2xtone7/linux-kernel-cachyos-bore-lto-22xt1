#!/usr/bin/env bash
# Check Arch build dependencies from upstream lock makedepends + toolchain.
# Usage: check-deps.sh [--profile FILE] [--quiet]
set -euo pipefail
ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=lib.sh
source "$ROOT_DIR/scripts/lib.sh"

QUIET=0
PROFILE=""
while [[ $# -gt 0 ]]; do
    case "$1" in
        --quiet) QUIET=1; shift ;;
        --profile) PROFILE="${2:?}"; shift 2 ;;
        *) die "unknown argument: $1" ;;
    esac
done
load_config "$PROFILE"
require_cmd pacman python3

LOCK="$(require_lock)"
mapfile -t deps < <(python3 - "$LOCK" <<'PY'
import json, sys
lock = json.load(open(sys.argv[1]))
for d in lock.get("makedepends", []):
    print(d)
PY
)
deps+=("base-devel")
if [[ "$USE_CCACHE" == "yes" ]]; then
    deps+=("ccache")
fi
missing_pkgs=()
for dep in "${deps[@]}"; do
    if ! pacman -T "$dep" >/dev/null 2>&1; then
        missing_pkgs+=("$dep")
    fi
done

missing_cmds=()
required_cmds=(bash make bzip2 gzip xz zstd tar patch curl git gpg b2sum sha256sum
         python3 bsdtar modinfo clang ld.lld llvm-ar llvm-nm llvm-objcopy llvm-strip
         pahole bc bison flex openssl perl rustc cargo bindgen cpio fakeroot
         makepkg file)
if [[ "$USE_CCACHE" == "yes" ]]; then required_cmds+=(ccache); fi
if [[ "$LOCALMODCFG" == "yes" ]]; then required_cmds+=(lsmod); fi
for c in "${required_cmds[@]}"; do
    if ! command -v "$c" >/dev/null 2>&1; then
        missing_cmds+=("$c")
    fi
done

if [[ ${#missing_pkgs[@]} -gt 0 || ${#missing_cmds[@]} -gt 0 ]]; then
    printf '[kernel-ci] ERROR: missing build dependencies:\n' >&2
    if [[ ${#missing_pkgs[@]} -gt 0 ]]; then
        printf '  packages: %s\n' "${missing_pkgs[*]}" >&2
    fi
    if [[ ${#missing_cmds[@]} -gt 0 ]]; then
        printf '  commands: %s\n' "${missing_cmds[*]}" >&2
    fi
    if [[ ${#missing_pkgs[@]} -gt 0 ]]; then
        install_pkgs=()
        for dep in "${missing_pkgs[@]}"; do
            pkg="${dep%%[<>=]*}"
            [[ -n "$pkg" ]] && install_pkgs+=("$pkg")
        done
        printf '[kernel-ci] Refresh repos and install: sudo pacman -Syu --needed %s\n' "${install_pkgs[*]}" >&2
        if [[ " ${missing_pkgs[*]} " == *" pahole"* ]]; then
            printf '[kernel-ci] If extra/pahole is older than required, install the CachyOS build explicitly: sudo pacman -S cachyos/pahole\n' >&2
        fi
        printf '[kernel-ci] (version constraints like >= are enforced by pacman -T, not passed to the shell unquoted)\n' >&2
    fi
    exit 1
fi
if [[ "$QUIET" -eq 0 ]]; then
    log "all build dependencies present"
fi
