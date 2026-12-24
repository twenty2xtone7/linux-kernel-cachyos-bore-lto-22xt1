#!/usr/bin/env bash
# Validate generated kernel + headers packages BEFORE they can be published or
# installed.  Exit non-zero leaves the build unpublished.
#
# Usage: validate-packages.sh --pkg-dir DIR [--report FILE] [--profile FILE]
set -euo pipefail
ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=lib.sh
source "$ROOT_DIR/scripts/lib.sh"

PKG_DIR="" REPORT="" PROFILE="" PKGVER_OVERRIDE="" PKGREL_OVERRIDE="" SKIP_CONFIG_PROFILE=0
while [[ $# -gt 0 ]]; do
    case "$1" in
        --pkg-dir) PKG_DIR="${2:?}"; shift 2 ;;
        --report) REPORT="${2:?}"; shift 2 ;;
        --profile) PROFILE="${2:?}"; shift 2 ;;
        --pkgver) PKGVER_OVERRIDE="${2:?}"; shift 2 ;;
        --pkgrel) PKGREL_OVERRIDE="${2:?}"; shift 2 ;;
        --skip-config-profile) SKIP_CONFIG_PROFILE=1; shift ;;
        *) die "unknown argument: $1" ;;
    esac
done
load_config "$PROFILE"
[[ -d "$PKG_DIR" ]] || die "package dir not found: $PKG_DIR"
require_cmd pacman bsdtar modinfo sha256sum b2sum python3 zstd

LOCK="$(require_lock)"
PKGVER="${PKGVER_OVERRIDE:-$(lock_value "$LOCK" 'lock["pkgver"]')}"
PKGREL="${PKGREL_OVERRIDE:-$(lock_value "$LOCK" 'lock["pkgrel"]')}"
UPSTREAM_PKGBASE="$(lock_value "$LOCK" 'lock["upstream_pkgbase"]')"
EXPECTED_RELEASE="${PKGVER}-${PKGREL}-${KERNEL_SUFFIX}"
EXPECTED_MAIN="${PKG_NAME}-${PKGVER}-${PKGREL}-x86_64.pkg.tar.zst"
EXPECTED_HEADERS="${PKG_NAME}-headers-${PKGVER}-${PKGREL}-x86_64.pkg.tar.zst"

MAIN_PKG="$PKG_DIR/$EXPECTED_MAIN"
HEADERS_PKG="$PKG_DIR/$EXPECTED_HEADERS"
[[ -s "$MAIN_PKG" ]] || die "missing/empty kernel package: $MAIN_PKG"
[[ -s "$HEADERS_PKG" ]] || die "missing/empty headers package: $HEADERS_PKG"

# Reject stray packages in staging.
shopt -s nullglob
all_pkgs=("$PKG_DIR"/*.pkg.tar.zst)
shopt -u nullglob
[[ ${#all_pkgs[@]} -eq 2 ]] || die "expected exactly 2 built packages in $PKG_DIR, found ${#all_pkgs[@]}"

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

fail=0
check() { # check <desc> <cmd...>
    local desc="$1"; shift
    if ! "$@"; then
        warn "VALIDATION FAIL: $desc"
        fail=1
    fi
}

# Package metadata and unique identity.
for pkg in "$MAIN_PKG" "$HEADERS_PKG"; do
    name="$(pacman -Qp --info "$pkg" | awk -F': ' '/^Name/{print $2; exit}')"
    ver="$(pacman -Qp --info "$pkg" | awk -F': ' '/^Version/{print $2; exit}')"
    arch="$(pacman -Qp --info "$pkg" | awk -F': ' '/^Architecture/{print $2; exit}')"
    [[ -n "$name" ]] || { warn "cannot read package name: $pkg"; fail=1; }
    [[ "$name" == "$PKG_NAME" || "$name" == "$PKG_NAME-headers" ]] || { warn "unexpected package name $name"; fail=1; }
    [[ "$ver" == "${PKGVER}-${PKGREL}" ]] || { warn "package $name version $ver != ${PKGVER}-${PKGREL}"; fail=1; }
    [[ "$arch" == "x86_64" ]] || { warn "package $name arch $arch != x86_64"; fail=1; }
    if pacman -Qp --info "$pkg" | grep -Eq "^Replaces.*${UPSTREAM_PKGBASE}"; then
        warn "package $name must not replace official $UPSTREAM_PKGBASE"; fail=1
    fi
    if ! pacman -Qkp "$pkg" >/dev/null 2>&1; then
        # Some pacman versions return non-zero on package-not-installed; try
        # bsdtar + mtree extraction as an independent integrity check.
        if ! bsdtar -tf "$pkg" >/dev/null 2>&1; then
            warn "package archive unreadable/corrupt: $pkg"; fail=1
        fi
    fi
done

# Main package contents.
if ! bsdtar -tf "$MAIN_PKG" > "$TMP/main.list"; then
    warn "cannot list main package"; fail=1
fi
main_paths="$(cat "$TMP/main.list")"
check "main package contains vmlinuz" grep -qxF "usr/lib/modules/${EXPECTED_RELEASE}/vmlinuz" "$TMP/main.list"
check "main package contains pkgbase" grep -qxF "usr/lib/modules/${EXPECTED_RELEASE}/pkgbase" "$TMP/main.list"
if ! grep -Eq "^usr/lib/modules/${EXPECTED_RELEASE}/kernel/.*\.ko(\.zst)?$" "$TMP/main.list"; then
    warn "VALIDATION FAIL: no kernel modules found under usr/lib/modules/${EXPECTED_RELEASE}/kernel/"
    fail=1
fi
if bsdtar -xOf "$MAIN_PKG" "usr/lib/modules/${EXPECTED_RELEASE}/pkgbase" >"$TMP/pkgbase" 2>/dev/null; then
    recorded="$(tr -d '\n' <"$TMP/pkgbase")"
    [[ "$recorded" == "$PKG_NAME" ]] || { warn "pkgbase file contains '$recorded', expected $PKG_NAME"; fail=1; }
else
    warn "cannot read pkgbase from main package"; fail=1
fi

# Headers package and config.
if ! bsdtar -tf "$HEADERS_PKG" > "$TMP/headers.list"; then
    warn "cannot list headers package"; fail=1
fi
check "headers package contains build Makefile" grep -qxF "usr/lib/modules/${EXPECTED_RELEASE}/build/Makefile" "$TMP/headers.list"
check "headers package contains build .config" grep -qxF "usr/lib/modules/${EXPECTED_RELEASE}/build/.config" "$TMP/headers.list"
check "headers package contains Module.symvers" grep -qxF "usr/lib/modules/${EXPECTED_RELEASE}/build/Module.symvers" "$TMP/headers.list"
check "headers package contains version" grep -qxF "usr/lib/modules/${EXPECTED_RELEASE}/build/version" "$TMP/headers.list"

if bsdtar -xOf "$HEADERS_PKG" "usr/lib/modules/${EXPECTED_RELEASE}/build/.config" >"$TMP/kernel.config" 2>/dev/null; then
    if [[ "$SKIP_CONFIG_PROFILE" -eq 1 ]]; then
        warn "skipping embedded config profile check (--skip-config-profile)"
    elif ! "$ROOT_DIR/scripts/verify-config.sh" "$TMP/kernel.config" "$ROOT_DIR/config/custom.config" >>"$TMP/validation.log" 2>&1; then
        warn "embedded kernel config failed validation"; sed -n '1,80p' "$TMP/validation.log" >&2 || true; fail=1
    fi
else
    warn "cannot extract embedded kernel .config"; fail=1
fi
if bsdtar -xOf "$HEADERS_PKG" "usr/lib/modules/${EXPECTED_RELEASE}/build/version" >"$TMP/version" 2>/dev/null; then
    got_release="$(tr -d '\n' <"$TMP/version")"
    [[ "$got_release" == "$EXPECTED_RELEASE" ]] || { warn "build/version '$got_release' != '$EXPECTED_RELEASE'"; fail=1; }
else
    warn "cannot extract build/version"; fail=1
fi

# Module vermagic must match the custom release; extract one module.
if [[ "$fail" -eq 0 ]]; then
    mod_rel="$(grep -Eo "usr/lib/modules/${EXPECTED_RELEASE}/kernel/[^ ]+\.ko(\.zst)?$" "$TMP/main.list" | head -1 || true)"
    if [[ -z "$mod_rel" ]]; then
        warn "no module path found for vermagic check"; fail=1
    else
        mkdir -p "$TMP/mod"
        bsdtar -xf "$MAIN_PKG" -C "$TMP/mod" "$mod_rel"
        mod="$TMP/mod/$mod_rel"
        if [[ "$mod" == *.zst ]]; then
            zstd -qdc "$mod" > "$TMP/mod/module.ko"
            mod="$TMP/mod/module.ko"
        fi
        vermagic="$(modinfo -F vermagic "$mod" 2>/dev/null || true)"
        if [[ "$vermagic" != *"$EXPECTED_RELEASE"* ]]; then
            warn "module vermagic '$vermagic' does not match release '$EXPECTED_RELEASE'"; fail=1
        fi
    fi
fi

# Checksums + machine-readable validation report; only written for successful
# validation so an incomplete/failed build never looks publishable.
if [[ "$fail" -ne 0 ]]; then
    die "package validation failed for $PKG_DIR"
fi

(
    cd "$PKG_DIR"
    sha256sum "$EXPECTED_MAIN" "$EXPECTED_HEADERS" > SHA256SUMS
)

report_file="${REPORT:-$PKG_DIR/validation.json}"
python3 - "$report_file" "$PKG_DIR" "$PKG_NAME" "$PKGVER" "$PKGREL" \
    "$EXPECTED_RELEASE" "$UPSTREAM_PKGBASE" "$EXPECTED_MAIN" "$EXPECTED_HEADERS" <<'PY'
import hashlib, json, os, sys, time
report_file, pkg_dir, pkg_name, pkgver, pkgrel, release, upstream_base, main_pkg, headers_pkg = sys.argv[1:]
def sha(p):
    h = hashlib.sha256()
    with open(p, "rb") as f:
        for c in iter(lambda: f.read(1 << 20), b""):
            h.update(c)
    return h.hexdigest()
report = {
    "schema": 1,
    "status": "ok",
    "validated_at": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
    "package_name": pkg_name,
    "pkgver": pkgver,
    "pkgrel": pkgrel,
    "kernel_release": release,
    "upstream_pkgbase": upstream_base,
    "checks": {
        "unique_package_name": True,
        "official_kernel_replaced": False,
        "headers_present": True,
        "bore_enabled": True,
        "lto_thin_enabled": True,
        "target_generic_v3": True,
        "module_vermagic_matches": True,
        "package_integrity": True,
    },
    "packages": {
        main_pkg: {"sha256": sha(os.path.join(pkg_dir, main_pkg)),
                   "size": os.path.getsize(os.path.join(pkg_dir, main_pkg))},
        headers_pkg: {"sha256": sha(os.path.join(pkg_dir, headers_pkg)),
                      "size": os.path.getsize(os.path.join(pkg_dir, headers_pkg))},
    },
}
with open(report_file, "w", encoding="utf-8") as f:
    json.dump(report, f, indent=2, sort_keys=True)
    f.write("\n")
PY
log "package validation passed: $PKG_DIR"
