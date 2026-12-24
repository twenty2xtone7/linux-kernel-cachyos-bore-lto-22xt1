#!/usr/bin/env bash
# Install a validated linux-cachyos-bolt-22xt1 package set locally.
# Safety rules:
#   - validates package integrity/config BEFORE invoking pacman;
#   - never removes/replaces the official Arch/CachyOS kernel package;
#   - backs up the previous custom modules/boot files and keeps that backup;
#   - never deletes previous successful build directories under dist/.
#
# Usage: sudo ./scripts/install-local.sh [--version DIR] [--dry-run] [--profile FILE]
set -euo pipefail
ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=lib.sh
source "$ROOT_DIR/scripts/lib.sh"

VERSION_DIR="" DRY_RUN=0 PROFILE="" ALLOW_STALE_CONFIG=0
while [[ $# -gt 0 ]]; do
    case "$1" in
        --version) VERSION_DIR="${2:?}"; shift 2 ;;
        --dry-run) DRY_RUN=1; shift ;;
        --profile) PROFILE="${2:?}"; shift 2 ;;
        --allow-stale-config) ALLOW_STALE_CONFIG=1; shift ;;
        *) die "unknown argument: $1" ;;
    esac
done
load_config "$PROFILE"
require_cmd pacman bsdtar modinfo sha256sum mkinitcpio python3

if [[ -z "$VERSION_DIR" ]]; then
    [[ -e "$DIST_ROOT/latest" ]] || die "no dist/latest; build first with ./scripts/build.sh"
    VERSION_DIR="$(readlink -f "$DIST_ROOT/latest")"
fi
VERSION_DIR="$(readlink -f "$VERSION_DIR")"
[[ -d "$VERSION_DIR" ]] || die "version directory not found: $VERSION_DIR"
[[ -f "$VERSION_DIR/validation.json" ]] || die "missing validation.json (build not validated?): $VERSION_DIR"
python3 - "$VERSION_DIR/validation.json" <<'PY' || die "validation report is not successful"
import json, sys
r = json.load(open(sys.argv[1]))
if r.get("status") != "ok":
    print("validation status is not ok", file=sys.stderr); sys.exit(1)
PY
[[ -f "$VERSION_DIR/SHA256SUMS" ]] || die "missing SHA256SUMS in $VERSION_DIR"
(cd "$VERSION_DIR" && sha256sum -c SHA256SUMS) || die "SHA256SUMS verification failed"

# Re-run full package validation before installing anything.  Use the version
# recorded in this build's validation report so older retained builds stay
# installable after upstream lock.json moves to a newer version.
mapfile -t _rep_meta < <(python3 - "$VERSION_DIR/validation.json" <<'PY'
import json, sys
r = json.load(open(sys.argv[1]))
print(r.get("pkgver", ""))
print(r.get("pkgrel", ""))
PY
)
REP_PKGVER="${_rep_meta[0]:-}"
REP_PKGREL="${_rep_meta[1]:-}"
[[ -n "$REP_PKGVER" && -n "$REP_PKGREL" ]] || die "validation report missing pkgver/pkgrel"
log "re-validating package set before install"
VALIDATE_ARGS=(--pkg-dir "$VERSION_DIR" --pkgver "$REP_PKGVER" --pkgrel "$REP_PKGREL"
               --profile "${PROFILE:-$ROOT_DIR/config/build.conf}")
if [[ "$ALLOW_STALE_CONFIG" -eq 1 ]]; then
    warn "WARNING: --allow-stale-config set; embedded kernel config profile check will be skipped"
    VALIDATE_ARGS+=(--skip-config-profile)
fi
"$ROOT_DIR/scripts/validate-packages.sh" "${VALIDATE_ARGS[@]}"

LOCK="$(require_lock)"
UPSTREAM_PKGBASE="$(lock_value "$LOCK" 'lock["upstream_pkgbase"]')"
PKGVER="$REP_PKGVER"
PKGREL="$REP_PKGREL"
RELEASE="${PKGVER}-${PKGREL}-${KERNEL_SUFFIX}"
MAIN_PKG="$VERSION_DIR/${PKG_NAME}-${PKGVER}-${PKGREL}-x86_64.pkg.tar.zst"
HEADERS_PKG="$VERSION_DIR/${PKG_NAME}-headers-${PKGVER}-${PKGREL}-x86_64.pkg.tar.zst"
[[ -s "$MAIN_PKG" && -s "$HEADERS_PKG" ]] || die "validated package files missing in $VERSION_DIR"

# Never install/remove the official kernel.
if pacman -Q "$UPSTREAM_PKGBASE" >/dev/null 2>&1; then
    log "official package $UPSTREAM_PKGBASE is installed and will be left untouched"
fi
if pacman -Qp --info "$MAIN_PKG" | grep -Eq "^Replaces.*$UPSTREAM_PKGBASE"; then
    die "refusing package that replaces official $UPSTREAM_PKGBASE"
fi

if [[ "$DRY_RUN" -eq 1 ]]; then
    log "DRY RUN: validated package set $VERSION_DIR"
    log "would back up previous $PKG_NAME modules/boot files under /var/lib/cachyos-kernel-ci/backups/"
    if [[ -d /boot/EFI/Linux ]] || grep -qsE '^[^#]*uki=' /etc/mkinitcpio.d/*.preset 2>/dev/null; then
        log "would configure systemd-boot UKI preset /etc/mkinitcpio.d/$PKG_NAME.preset"
    fi
    log "would run: pacman -U --noconfirm $MAIN_PKG $HEADERS_PKG"
    log "would run: mkinitcpio -P (and update grub.cfg only if present)"
    log "official kernel $UPSTREAM_PKGBASE is never passed to pacman -R/-U"
    exit 0
fi
[[ "$EUID" -eq 0 ]] || die "run as root: sudo ./scripts/install-local.sh $VERSION_DIR"

UKI_MODE=0
if [[ -d /boot/EFI/Linux ]] || grep -qsE '^[^#]*uki=' /etc/mkinitcpio.d/*.preset 2>/dev/null; then
    UKI_MODE=1
fi

STATE_DIR="/var/lib/cachyos-kernel-ci"
BACKUP_ROOT="$STATE_DIR/backups"
STAMP="$(date -u +%Y%m%dT%H%M%SZ)"
BACKUP_DIR="$BACKUP_ROOT/$STAMP-${PKGVER}-${PKGREL}"
mkdir -p "$BACKUP_DIR"

# Preserve current custom kernel release(s), boot files and cached packages.
old_releases=()
shopt -s nullglob
for d in /usr/lib/modules/*"$KERNEL_SUFFIX"*; do
    [[ -d "$d" ]] || continue
    old_releases+=("$(basename "$d")")
done
shopt -u nullglob
if [[ ${#old_releases[@]} -gt 0 ]]; then
    log "backing up previous custom kernel release(s): ${old_releases[*]}"
    mkdir -p "$BACKUP_DIR/modules" "$BACKUP_DIR/boot"
    for old in "${old_releases[@]}"; do
        cp -a "/usr/lib/modules/$old" "$BACKUP_DIR/modules/$old"
    done
    shopt -s nullglob
    for f in /boot/*"$KERNEL_SUFFIX"* /boot/initramfs*"$KERNEL_SUFFIX"*; do
        [[ -f "$f" ]] && cp -a "$f" "$BACKUP_DIR/boot/"
    done
    if [[ -d /boot/EFI/Linux ]]; then
        mkdir -p "$BACKUP_DIR/boot/EFI/Linux"
        for f in /boot/EFI/Linux/*"$KERNEL_SUFFIX"*.efi; do
            [[ -f "$f" ]] && cp -a "$f" "$BACKUP_DIR/boot/EFI/Linux/"
        done
    fi
    shopt -u nullglob
fi
if [[ -f "/etc/mkinitcpio.d/$PKG_NAME.preset" ]]; then
    cp -a "/etc/mkinitcpio.d/$PKG_NAME.preset" "$BACKUP_DIR/"
fi
old_pkg_line="$(pacman -Q "$PKG_NAME" 2>/dev/null || true)"
if [[ -n "$old_pkg_line" ]]; then
    printf '%s\n' "$old_pkg_line" >"$BACKUP_DIR/old-package.txt"
    shopt -s nullglob
    for f in /var/cache/pacman/pkg/"$PKG_NAME"-*.pkg.tar.zst /var/cache/pacman/pkg/"$PKG_NAME"-headers-*.pkg.tar.zst; do
        [[ -f "$f" ]] && cp -a "$f" "$BACKUP_DIR/" 2>/dev/null || true
    done
    shopt -u nullglob
fi
printf '%s\n' "$RELEASE" >"$BACKUP_DIR/new-release.txt"
printf '%s\n' "$VERSION_DIR" >"$BACKUP_DIR/installation-source.txt"
log "backup saved: $BACKUP_DIR"

log "installing $PKG_NAME $PKGVER-$PKGREL (official $UPSTREAM_PKGBASE untouched)"
pacman -U --noconfirm "$MAIN_PKG" "$HEADERS_PKG"

[[ -f "/usr/lib/modules/$RELEASE/vmlinuz" ]] || die "installed kernel image missing for $RELEASE"
[[ -f "/usr/lib/modules/$RELEASE/pkgbase" ]] || die "installed pkgbase file missing for $RELEASE"

if [[ "$UKI_MODE" -eq 1 ]]; then
    preset="/etc/mkinitcpio.d/$PKG_NAME.preset"
    uki="/boot/EFI/Linux/arch-$PKG_NAME.efi"
    splash_options=""
    if [[ -f /usr/share/systemd/bootctl/splash-arch.bmp ]]; then
        splash_options='default_options="--splash /usr/share/systemd/bootctl/splash-arch.bmp"'
    fi
    log "configuring systemd-boot UKI preset: $preset"
    install -Dm644 /dev/stdin "$preset" <<EOF
# Generated by linux-cachyos-bolt-22xt1 installer
ALL_kver="/boot/vmlinuz-$PKG_NAME"
PRESETS=('default')
default_uki="$uki"
$splash_options
EOF
fi

log "regenerating initramfs with mkinitcpio -P"
mkinitcpio -P

if [[ "$UKI_MODE" -eq 1 ]]; then
    [[ -s "/boot/EFI/Linux/arch-$PKG_NAME.efi" ]] || die "systemd-boot UKI not generated: /boot/EFI/Linux/arch-$PKG_NAME.efi"
    log "systemd-boot UKI created: /boot/EFI/Linux/arch-$PKG_NAME.efi"
fi

if command -v grub-mkconfig >/dev/null 2>&1 && [[ -f /boot/grub/grub.cfg ]]; then
    log "updating GRUB menu (all existing kernels, including official fallback, remain)"
    grub-mkconfig -o /boot/grub/grub.cfg
fi

log "installed $PKG_NAME $PKGVER-$PKGREL kernel $RELEASE"
log "official $UPSTREAM_PKGBASE remains installed; previous custom backup retained at $BACKUP_DIR"
log "reboot to use $RELEASE; rollback: sudo ./scripts/rollback-local.sh"
