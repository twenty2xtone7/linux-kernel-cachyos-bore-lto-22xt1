#!/usr/bin/env bash
# Build, validate and publish linux-cachyos-bore-lto-custom.
# Same script is used by local builds and GitHub Actions.
#
# Usage:
#   ./scripts/build.sh [--sync] [--clean] [--dry-run] [--prepare-only]
#                      [--jobs N] [--lto-jobs N] [--load N]
#                      [--work-dir DIR] [--dist-dir DIR] [--profile FILE]
#                      [--skip-deps] [--previous-lock FILE]
set -Eeuo pipefail
ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=lib.sh
source "$ROOT_DIR/scripts/lib.sh"

SYNC=0 CLEAN=0 DRY_RUN=0 PREPARE_ONLY=0 SKIP_DEPS=0 PROFILE="" PREVIOUS_LOCK=""
while [[ $# -gt 0 ]]; do
    case "$1" in
        --sync) SYNC=1; shift ;;
        --clean) CLEAN=1; shift ;;
        --dry-run) DRY_RUN=1; shift ;;
        --prepare-only) PREPARE_ONLY=1; shift ;;
        --jobs) export MAKE_JOBS="${2:?}"; shift 2 ;;
        --lto-jobs) export LTO_LINK_JOBS="${2:?}"; shift 2 ;;
        --load) export MAKE_LOAD="${2:?}"; shift 2 ;;
        --work-dir) export WORK_ROOT="${2:?}"; shift 2 ;;
        --dist-dir) export DIST_ROOT="${2:?}"; shift 2 ;;
        --profile) PROFILE="${2:?}"; shift 2 ;;
        --skip-deps) SKIP_DEPS=1; shift ;;
        --previous-lock) PREVIOUS_LOCK="${2:?}"; shift 2 ;;
        -h|--help) sed -n '1,30p' "$0"; exit 0 ;;
        *) die "unknown argument: $1" ;;
    esac
done
if [[ -n "$PROFILE" && "$PROFILE" != /* ]]; then PROFILE="$ROOT_DIR/$PROFILE"; fi
load_config "$PROFILE"
if [[ -n "$PREVIOUS_LOCK" && "$PREVIOUS_LOCK" != /* ]]; then PREVIOUS_LOCK="$ROOT_DIR/$PREVIOUS_LOCK"; fi
ensure_work_dirs

if [[ "$SYNC" -eq 1 ]]; then
    "$ROOT_DIR/scripts/sync-upstream.sh" --profile "${PROFILE:-$ROOT_DIR/config/build.conf}"
fi

LOCK="$(require_lock)"
require_cmd python3 sha256sum b2sum
log "checking upstream snapshot integrity"
python3 "$ROOT_DIR/scripts/upstream_sync.py" --root "$ROOT_DIR" --verify

PKGVER="$(lock_value "$LOCK" 'lock["pkgver"]')"
PKGREL="$(lock_value "$LOCK" 'lock["pkgrel"]')"
SRCNAME="$(lock_value "$LOCK" 'lock["srcname"]')"
UPSTREAM_PKGBASE="$(lock_value "$LOCK" 'lock["upstream_pkgbase"]')"
SOURCE_B2="$(lock_value "$LOCK" 'lock["kernel_source"]["b2sum"]')"
SOURCE_URL="$(lock_value "$LOCK" 'lock["kernel_source"]["url"]')"
SOURCE_FILENAME="$(lock_value "$LOCK" 'lock["kernel_source"]["filename"]')"
SOURCE_DATE_EPOCH="$(lock_value "$LOCK" 'lock["kernel_source"]["source_date_epoch"]')"
SOURCE_FP="$(lock_value "$LOCK" 'lock["fingerprint"]')"
UPSTREAM_COMMIT="$(lock_value "$LOCK" 'lock["upstream_commit"]')"
PATCHES_COMMIT="$(lock_value "$LOCK" 'lock["patches_commit"]')"

[[ "$UPSTREAM_PKGBASE" == "linux-cachyos-bore-lto" ]] || \
    die "tracked upstream variant must be linux-cachyos-bore-lto, got $UPSTREAM_PKGBASE"
[[ "$SOURCE_DATE_EPOCH" =~ ^[0-9]+$ ]] || SOURCE_DATE_EPOCH=0
export SOURCE_DATE_EPOCH

# Persistent custom configuration + transform fingerprints.
CUSTOM_CONFIG_FP="$(sha256_file "$ROOT_DIR/config/custom.config")"
TRANSFORM_FP="$(files_fingerprint "$ROOT_DIR/scripts/prepare-pkgbuild.py" \
    "$ROOT_DIR/scripts/prepare-source.sh" "$ROOT_DIR/scripts/apply-custom-config.sh" \
    "$ROOT_DIR/scripts/verify-config.sh")"
BUILD_PARAMS_FP="$(sha256_string "pkg=${PKG_NAME}|suffix=${KERNEL_SUFFIX}|variant=${UPSTREAM_VARIANT}|lto=${LTO_MODE}|proc=${PROCESSOR_OPT}|kcf=${CUSTOM_KCFLAGS}")"
CONFIG_FP="$(sha256_string "${CUSTOM_CONFIG_FP}|${TRANSFORM_FP}|${BUILD_PARAMS_FP}")"

CUSTOM_PATCHES=()
while IFS= read -r p; do [[ -n "$p" ]] && CUSTOM_PATCHES+=("$p"); done < <(
    find "$ROOT_DIR/patches/custom" -maxdepth 1 -type f -name '*.patch' -print | LC_ALL=C sort
)
CUSTOM_PATCH_FP="$(files_fingerprint "${CUSTOM_PATCHES[@]}" 2>/dev/null || true)"
if [[ ${#CUSTOM_PATCHES[@]} -eq 0 ]]; then
    CUSTOM_PATCH_FP="none"
fi
if [[ ${#CUSTOM_PATCHES[@]} -gt 0 ]]; then
    # Reject basename collisions with upstream patches.
    while IFS= read -r p; do
        for up in $(lock_value "$LOCK" '[p["basename"] for p in lock["patches"]]' | tr -d '[]" ' | tr ',' '\n'); do
            [[ "$(basename "$p")" == "$up" ]] && die "custom patch basename collides with upstream: $(basename "$p")"
        done
    done <<<"$(printf '%s\n' "${CUSTOM_PATCHES[@]}")"
fi

if [[ "$DRY_RUN" -eq 1 ]]; then
    TOOLCHAIN_FP="dry-run"
else
    require_cmd clang ld.lld rustc pahole || true
    toolchain_blob="$( (clang --version 2>/dev/null | head -1; ld.lld --version 2>/dev/null | head -1; rustc --version 2>/dev/null | head -1; pahole --version 2>/dev/null | head -1) || true )"
    TOOLCHAIN_FP="$(sha256_string "${toolchain_blob:-unknown}|$(uname -m)")"
fi
BUILD_KEY="$(
    printf '%s\n' "${SOURCE_FP}|${CONFIG_FP}|${CUSTOM_PATCH_FP}|${TOOLCHAIN_FP}" |
        sha256sum | awk '{print substr($1,1,16)}'
)"
BUILD_DIR="$WORK_ROOT/builds/${PKG_NAME}-${PKGVER}-${PKGREL}-${BUILD_KEY}"
PREPARED_FP="$(sha256_string "source=${SOURCE_FP}|config=${CONFIG_FP}|patches=${CUSTOM_PATCH_FP}|toolchain=${TOOLCHAIN_FP}|pkgsource=${SOURCE_B2}")"
EXPECTED_RELEASE="${PKGVER}-${PKGREL}-${KERNEL_SUFFIX}"
EXPECTED_PKG="${PKG_NAME}-${PKGVER}-${PKGREL}-x86_64.pkg.tar.zst"
EXPECTED_HEADERS="${PKG_NAME}-headers-${PKGVER}-${PKGREL}-x86_64.pkg.tar.zst"

log "package=$PKG_NAME version=$PKGVER-$PKGREL release=$EXPECTED_RELEASE"
log "upstream=$UPSTREAM_PKGBASE ($SOURCE_FILENAME)"
log "build_key=$BUILD_KEY work=$WORK_ROOT build_dir=$BUILD_DIR"

if [[ "$DRY_RUN" -eq 1 ]]; then
    cat <<EOF
[kernel-ci] DRY RUN — no compilation or packaging performed
  upstream PKGBUILD : upstream/${UPSTREAM_DIR}/PKGBUILD @ $UPSTREAM_COMMIT
  upstream patches  : $(lock_value "$LOCK" 'len(lock["patches"])') official, $PATCHES_COMMIT
  source tarball    : $SOURCE_URL
  source b2sum      : $SOURCE_B2
  custom config     : config/custom.config (sha256 $CUSTOM_CONFIG_FP)
  custom patches    : ${#CUSTOM_PATCHES[@]}
  compiler flags    : $CUSTOM_KCFLAGS
  jobs / lto jobs   : $MAKE_JOBS / $LTO_LINK_JOBS (load $MAKE_LOAD)
  output packages   : $EXPECTED_PKG, $EXPECTED_HEADERS
  build dir         : $BUILD_DIR
  dist dir          : $DIST_ROOT
EOF
    # Validate PKGBUILD generation in a scratch directory without touching source.
    tmp="$(mktemp -d)"
    trap 'rm -rf "$tmp"' EXIT
    cp_args=()
    for p in "${CUSTOM_PATCHES[@]}"; do cp_args+=(--custom-patch "$p"); done
    python3 "$ROOT_DIR/scripts/prepare-pkgbuild.py" \
        --upstream "$ROOT_DIR/upstream/$UPSTREAM_DIR/PKGBUILD" \
        --output "$tmp/PKGBUILD" --pkg-name "$PKG_NAME" --kernel-suffix "$KERNEL_SUFFIX" \
        --lto-mode "$LTO_MODE" --processor-opt "$PROCESSOR_OPT" "${cp_args[@]}" >/dev/null
    grep -qx "pkgbase=\"$PKG_NAME\"" "$tmp/PKGBUILD" || die "generated PKGBUILD package name check failed"
    log "dry run ok"
    exit 0
fi

if [[ "$EUID" -eq 0 ]]; then
    die "build.sh must run as a non-root user (makepkg refuses root)"
fi
if [[ "$SKIP_DEPS" -eq 0 ]]; then
    "$ROOT_DIR/scripts/check-deps.sh" --profile "${PROFILE:-$ROOT_DIR/config/build.conf}"
fi

# Fetch/verify the official source tarball (cached and reverified each time).
"$ROOT_DIR/scripts/fetch-source.sh" --work-root "$WORK_ROOT" --profile "${PROFILE:-$ROOT_DIR/config/build.conf}"
ARCHIVE="$WORK_ROOT/downloads/$SOURCE_FILENAME"

# Decide reuse vs clean.  Explicit --clean always starts fresh; otherwise the
# manifest validation below decides whether existing artifacts are valid.
if [[ "$CLEAN" -eq 1 ]]; then
    log "--clean requested: removing persistent build tree $BUILD_DIR"
    rm -rf "$BUILD_DIR"
fi

RESUME=0
if [[ -d "$BUILD_DIR" ]]; then
    if [[ -f "$BUILD_DIR/build-state.json" && -f "$BUILD_DIR/pkgbuild/.prepared" && -f "$BUILD_DIR/src/$SRCNAME/.config" ]]; then
        if python3 - "$BUILD_DIR/build-state.json" "$SOURCE_FP" "$CONFIG_FP" "$CUSTOM_PATCH_FP" \
            "$TOOLCHAIN_FP" "$PREPARED_FP" "$EXPECTED_RELEASE" <<'PY'
import json, sys
state_path, source_fp, config_fp, patch_fp, toolchain_fp, prepared_fp, release = sys.argv[1:]
s = json.load(open(state_path))
expected = {
    "schema": 1, "status": "prepared",
    "source_fingerprint": source_fp,
    "config_fingerprint": config_fp,
    "custom_patch_fingerprint": patch_fp,
    "toolchain_fingerprint": toolchain_fp,
    "prepared_fingerprint": prepared_fp,
    "kernel_release": release,
}
bad = [k for k, v in expected.items() if s.get(k) != v]
if bad:
    print("[kernel-ci] cache invalid fields: " + ", ".join(bad), file=sys.stderr)
    sys.exit(1)
PY
        then
            prepared_marker="$(tr -d '\n' <"$BUILD_DIR/pkgbuild/.prepared" 2>/dev/null || true)"
            version_file="$(tr -d '\n' <"$BUILD_DIR/src/$SRCNAME/version" 2>/dev/null || true)"
            if [[ "$prepared_marker" == "$PREPARED_FP" && "$version_file" == "$EXPECTED_RELEASE" ]] && \
               "$ROOT_DIR/scripts/verify-config.sh" "$BUILD_DIR/src/$SRCNAME/.config" "$ROOT_DIR/config/custom.config" >/dev/null 2>&1; then
                RESUME=1
                log "reusing validated persistent build tree (source/config/compiler match)"
            else
                warn "build tree marker/config mismatch; falling back to clean build"
            fi
        else
            warn "build tree manifest mismatch; falling back to clean build"
        fi
    else
        warn "incomplete build tree; falling back to clean build"
    fi
    if [[ "$RESUME" -ne 1 ]]; then
        rm -rf "$BUILD_DIR"
    fi
fi

mkdir -p "$BUILD_DIR/logs" "$BUILD_DIR/pkgbuild" "$WORK_ROOT/logs"
ln -sfn ../src "$BUILD_DIR/pkgbuild/src"

if [[ "$RESUME" -eq 0 ]]; then
    log "fresh build tree: extracting $SOURCE_FILENAME"
    rm -rf "$BUILD_DIR/src" "$BUILD_DIR/patch-stage"
    mkdir -p "$BUILD_DIR/src/$SRCNAME" "$BUILD_DIR/patch-stage"
    tar -xzf "$ARCHIVE" -C "$BUILD_DIR/src/$SRCNAME" --strip-components=1
    [[ -f "$BUILD_DIR/src/$SRCNAME/Makefile" ]] || die "source extraction did not produce a kernel tree"
    [[ -f "$BUILD_DIR/src/$SRCNAME/scripts/config" ]] || die "source tree missing scripts/config"

    # Stage a flat patch directory with upstream + custom patches.
    while IFS= read -r local_patch; do
        [[ -n "$local_patch" ]] || continue
        cp -f "$ROOT_DIR/$local_patch" "$BUILD_DIR/patch-stage/$(basename "$local_patch")"
    done < <(lock_value "$LOCK" '[p["local_path"] for p in lock["patches"]]' | python3 -c 'import json,sys; print("\n".join(json.load(sys.stdin)))')
    for p in "${CUSTOM_PATCHES[@]}"; do
        cp -f "$p" "$BUILD_DIR/patch-stage/$(basename "$p")"
    done

    cp_args=()
    for p in "${CUSTOM_PATCHES[@]}"; do cp_args+=(--custom-patch "$p"); done
    log "generating custom PKGBUILD from verified upstream $UPSTREAM_DIR/PKGBUILD"
    python3 "$ROOT_DIR/scripts/prepare-pkgbuild.py" \
        --upstream "$ROOT_DIR/upstream/$UPSTREAM_DIR/PKGBUILD" \
        --output "$BUILD_DIR/pkgbuild/PKGBUILD" \
        --pkg-name "$PKG_NAME" --kernel-suffix "$KERNEL_SUFFIX" \
        --lto-mode "$LTO_MODE" --processor-opt "$PROCESSOR_OPT" "${cp_args[@]}" \
        2>&1 | tee "$BUILD_DIR/logs/pkgbuild.log"

    log "preparing source tree (official CachyOS prepare + custom config overlay)"
    if ! "$ROOT_DIR/scripts/prepare-source.sh" \
            --src-dir "$BUILD_DIR/src" \
            --pkgbuild "$BUILD_DIR/pkgbuild/PKGBUILD" \
            --upstream-config "$ROOT_DIR/upstream/$UPSTREAM_DIR/config" \
            --custom-config "$ROOT_DIR/config/custom.config" \
            --patches-dir "$BUILD_DIR/patch-stage" \
            --fingerprint "$PREPARED_FP" >"$BUILD_DIR/logs/prepare.log" 2>&1; then
        warn "source preparation failed; log: $BUILD_DIR/logs/prepare.log"
        tail -n 120 "$BUILD_DIR/logs/prepare.log" >&2 || true
        exit 1
    fi
    tail -n 20 "$BUILD_DIR/logs/prepare.log"

    python3 - "$BUILD_DIR/build-state.json" "$SOURCE_FP" "$CONFIG_FP" "$CUSTOM_PATCH_FP" \
        "$TOOLCHAIN_FP" "$PREPARED_FP" "$EXPECTED_RELEASE" "$PKG_NAME" "$PKGVER" "$PKGREL" \
        "$UPSTREAM_COMMIT" "$PATCHES_COMMIT" "$SOURCE_B2" "$CUSTOM_KCFLAGS" <<'PY'
import json, os, sys, tempfile, time
(path, source_fp, config_fp, patch_fp, toolchain_fp, prepared_fp, release,
 pkg_name, pkgver, pkgrel, up_commit, p_commit, b2, kcf) = sys.argv[1:]
state = {
    "schema": 1, "status": "prepared",
    "prepared_at": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
    "source_fingerprint": source_fp,
    "config_fingerprint": config_fp,
    "custom_patch_fingerprint": patch_fp,
    "toolchain_fingerprint": toolchain_fp,
    "prepared_fingerprint": prepared_fp,
    "kernel_release": release,
    "package_name": pkg_name,
    "pkgver": pkgver, "pkgrel": pkgrel,
    "upstream_commit": up_commit, "patches_commit": p_commit,
    "source_b2sum": b2, "custom_kcflags": kcf,
}
tmp = path + ".tmp"
with open(tmp, "w", encoding="utf-8") as f:
    json.dump(state, f, indent=2, sort_keys=True); f.write("\n")
os.replace(tmp, path)
PY
    log "source tree prepared"
fi

if [[ "$PREPARE_ONLY" -eq 1 ]]; then
    log "--prepare-only set; stopping before build"
    exit 0
fi

log "building/packaging with makepkg (jobs=$MAKE_JOBS, lto_jobs=$LTO_LINK_JOBS, load=$MAKE_LOAD)"
OUT_DIR="$BUILD_DIR/out"
rm -rf "$OUT_DIR"
mkdir -p "$OUT_DIR" "$BUILD_DIR/logs"
export PKGDEST="$OUT_DIR"
export LOGDEST="$BUILD_DIR/logs"
export PKGEXT=".pkg.tar.zst"
export SOURCE_DATE_EPOCH="$SOURCE_DATE_EPOCH"
export MAKE_JOBS LLVM_PARALLEL_LINK_JOBS="$LTO_LINK_JOBS" CUSTOM_KCFLAGS
export KCFLAGS="$CUSTOM_KCFLAGS"
export MAKEFLAGS="-l${MAKE_LOAD}"

makepkg_args=(--noextract --noprepare --noconfirm -f --nosign)
if [[ "$SKIP_DEPS" -eq 1 ]]; then makepkg_args+=(--nodeps); fi
if ! (cd "$BUILD_DIR/pkgbuild" && makepkg "${makepkg_args[@]}") \
        >"$BUILD_DIR/logs/build.log" 2>&1; then
    warn "makepkg build failed; log: $BUILD_DIR/logs/build.log"
    tail -n 160 "$BUILD_DIR/logs/build.log" >&2 || true
    exit 1
fi
tail -n 25 "$BUILD_DIR/logs/build.log"

log "validating packages"
if ! "$ROOT_DIR/scripts/validate-packages.sh" --pkg-dir "$OUT_DIR" \
        --report "$OUT_DIR/validation.json" --profile "${PROFILE:-$ROOT_DIR/config/build.conf}" \
        >"$BUILD_DIR/logs/validation.log" 2>&1; then
    warn "package validation failed; staging directory was not published"
    tail -n 120 "$BUILD_DIR/logs/validation.log" >&2 || true
    exit 1
fi
tail -n 20 "$BUILD_DIR/logs/validation.log"

# Release notes (compare against previous lock when available).
PREV_LOCK_ARG=()
if [[ -n "$PREVIOUS_LOCK" && -f "$PREVIOUS_LOCK" ]]; then
    PREV_LOCK_ARG=(--previous-lock "$PREVIOUS_LOCK")
else
    tmp_prev="$(mktemp)"
    if git -C "$ROOT_DIR" rev-parse --git-dir >/dev/null 2>&1 && \
       git -C "$ROOT_DIR" show HEAD:upstream/lock.json >"$tmp_prev" 2>/dev/null; then
        PREV_LOCK_ARG=(--previous-lock "$tmp_prev")
    else
        rm -f "$tmp_prev"
    fi
fi
"$ROOT_DIR/scripts/release-notes.sh" --current-lock "$LOCK" "${PREV_LOCK_ARG[@]}" \
    --report "$OUT_DIR/validation.json" --output "$OUT_DIR/release-notes.md" \
    --profile "${PROFILE:-$ROOT_DIR/config/build.conf}" >/dev/null
if [[ -n "${tmp_prev:-}" ]]; then rm -f "$tmp_prev"; fi

# Publish only after validation succeeds; keep every previous successful build.
PUBLISH_DIR="$DIST_ROOT/${PKGVER}-${PKGREL}-${BUILD_KEY:0:12}"
if [[ -e "$PUBLISH_DIR" ]]; then
    PUBLISH_DIR="${PUBLISH_DIR}-$(date -u +%Y%m%dT%H%M%SZ)"
fi
tmp_pub="${PUBLISH_DIR}.tmp.$$"
mkdir -p "$tmp_pub"
cp -f "$OUT_DIR/$EXPECTED_PKG" "$OUT_DIR/$EXPECTED_HEADERS" \
      "$OUT_DIR/SHA256SUMS" "$OUT_DIR/validation.json" "$OUT_DIR/release-notes.md" \
      "$tmp_pub/"
cp -f "$BUILD_DIR/build-state.json" "$tmp_pub/build-state.json"
cp -f "$BUILD_DIR/logs/build.log" "$tmp_pub/build.log"
cp -f "$BUILD_DIR/logs/source.sha256" "$tmp_pub/source.sha256" 2>/dev/null || true
mv "$tmp_pub" "$PUBLISH_DIR"
ln -sfn "$(basename "$PUBLISH_DIR")" "$DIST_ROOT/latest"

log "published validated build: $PUBLISH_DIR"
log "packages:"
printf '  %s\n  %s\n' "$PUBLISH_DIR/$EXPECTED_PKG" "$PUBLISH_DIR/$EXPECTED_HEADERS"
printf '[kernel-ci] latest=%s\n' "$DIST_ROOT/latest"
