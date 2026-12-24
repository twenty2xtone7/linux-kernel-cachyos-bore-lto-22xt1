#!/usr/bin/env bash
# Roll back to the immediately previous custom kernel backup created by
# install-local.sh.  Never touches the official Arch/CachyOS kernel.
# Usage: sudo ./scripts/rollback-local.sh [--backup DIR] [--list]
set -euo pipefail
ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=lib.sh
source "$ROOT_DIR/scripts/lib.sh"
load_config ""
require_cmd pacman mkinitcpio

STATE_DIR="/var/lib/cachyos-kernel-ci/backups"
BACKUP=""
LIST=0
while [[ $# -gt 0 ]]; do
    case "$1" in
        --backup) BACKUP="${2:?}"; shift 2 ;;
        --list) LIST=1; shift ;;
        *) die "unknown argument: $1" ;;
    esac
done
if [[ "$LIST" -eq 1 ]]; then
    [[ -d "$STATE_DIR" ]] && ls -1dt "$STATE_DIR"/*/ 2>/dev/null || echo "no backups"
    exit 0
fi
if [[ -z "$BACKUP" ]]; then
    BACKUP="$(ls -1dt "$STATE_DIR"/*/ 2>/dev/null | head -1 || true)"
fi
[[ -n "$BACKUP" && -d "$BACKUP" ]] || die "no custom kernel backup found under $STATE_DIR"
[[ "$EUID" -eq 0 ]] || die "run as root: sudo ./scripts/rollback-local.sh"

log "rolling back from backup: $BACKUP"
# Restore packages from backup if cached; otherwise restore module tree/boot
# files so the old release is bootable again.
shopt -s nullglob
pkgs=("$BACKUP/"*.pkg.tar.zst)
shopt -u nullglob
if [[ ${#pkgs[@]} -gt 0 ]]; then
    pacman -U --noconfirm "${pkgs[@]}"
fi
if [[ -d "$BACKUP/modules" ]]; then
    for d in "$BACKUP/modules"/*; do
        [[ -d "$d" ]] || continue
        old="$(basename "$d")"
        rm -rf "/usr/lib/modules/$old"
        cp -a "$d" "/usr/lib/modules/$old"
    done
fi
if [[ -d "$BACKUP/boot" ]]; then
    cp -a "$BACKUP/boot/." /boot/ 2>/dev/null || true
fi
if [[ -f "$BACKUP/$(basename "$PKG_NAME").preset" ]]; then
    cp -a "$BACKUP/$(basename "$PKG_NAME").preset" "/etc/mkinitcpio.d/$PKG_NAME.preset"
fi
mkinitcpio -P
if command -v grub-mkconfig >/dev/null 2>&1 && [[ -f /boot/grub/grub.cfg ]]; then
    grub-mkconfig -o /boot/grub/grub.cfg
fi
log "rollback files restored; reboot and choose the previous custom kernel"
log "official Arch/CachyOS kernel was not modified"
