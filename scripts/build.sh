#!/usr/bin/env bash
# Build, validate and publish linux-cachyos-bolt-22xt1.
# Same script is used by local builds and GitHub Actions.
#
# Incremental model: one persistent kernel tree under $WORK_ROOT/incremental.
# New upstream versions/patches/configs are prepared in a temporary tree, then
# source files are delta-synced into the persistent tree while unchanged files
# keep their mtimes; existing object files stay and make rebuilds only changes.
# Compiler/tree incompatibilities or an incremental build failure fall back to a
# clean tree automatically. dist/ previous builds are never deleted.
#
# Usage:
#   ./scripts/build.sh [--sync] [--clean] [--dry-run] [--prepare-only]
#                      [--jobs N] [--lto-jobs N] [--load N]
#                      [--work-dir DIR] [--dist-dir DIR] [--profile FILE]
#                      [--skip-deps] [--previous-lock FILE]
#                      [--no-clean-fallback]
set -Eeuo pipefail
ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=lib.sh
source "$ROOT_DIR/scripts/lib.sh"

SYNC=0 CLEAN=0 DRY_RUN=0 PREPARE_ONLY=0 SKIP_DEPS=0 PROFILE="" PREVIOUS_LOCK=""
NO_CLEAN_FALLBACK=0 SKIP_PREPARE=0
ORIG_ARGS=("$@")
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
        --no-clean-fallback) NO_CLEAN_FALLBACK=1; shift ;;
        --skip-prepare) SKIP_PREPARE=1; shift ;;
        -h|--help) sed -n '1,33p' "$0"; exit 0 ;;
        *) die "unknown argument: $1" ;;
    esac
done
if [[ -n "$PROFILE" && "$PROFILE" != /* ]]; then PROFILE="$ROOT_DIR/$PROFILE"; fi
# Hold idle/sleep/lid-switch inhibitor for the lifetime of local builds. Fails
# open silently when systemd-inhibit/logind is unavailable (containers/CI).
if [[ "${KERNEL_CI_INHIBIT:-0}" != "1" ]] && command -v systemd-inhibit >/dev/null 2>&1 \
   && systemd-inhibit --what=idle:sleep:handle-lid-switch --mode=block \
        --who=kernel-build --why="Building linux-cachyos-bolt-22xt1" true >/dev/null 2>&1; then
    export KERNEL_CI_INHIBIT=1
    exec systemd-inhibit --what=idle:sleep:handle-lid-switch --mode=block \
        --who=kernel-build --why="Building linux-cachyos-bolt-22xt1" "$0" "${ORIG_ARGS[@]}"
fi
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
OVERRIDES_CONFIG="$ROOT_DIR/config/overrides.config"
if [[ -f "$OVERRIDES_CONFIG" ]]; then
    OVERRIDES_CONFIG_FP="$(sha256_file "$OVERRIDES_CONFIG")"
else
    OVERRIDES_CONFIG_FP="none"
fi
TRANSFORM_FP="$(files_fingerprint "$ROOT_DIR/scripts/prepare-pkgbuild.py" \
    "$ROOT_DIR/scripts/prepare-source.sh" "$ROOT_DIR/scripts/apply-custom-config.sh" \
    "$ROOT_DIR/scripts/verify-config.sh" "$ROOT_DIR/scripts/sync-kernel-tree.py")"
BUILD_PARAMS_FP="$(sha256_string "pkg=${PKG_NAME}|suffix=${KERNEL_SUFFIX}|variant=${UPSTREAM_VARIANT}|lto=${LTO_MODE}|proc=${PROCESSOR_OPT}|kcf=${CUSTOM_KCFLAGS}|ccache=${USE_CCACHE}|localmodcfg=${LOCALMODCFG}")"
CONFIG_FP="$(sha256_string "${CUSTOM_CONFIG_FP}|${OVERRIDES_CONFIG_FP}|${TRANSFORM_FP}|${BUILD_PARAMS_FP}")"

CUSTOM_PATCHES=()
while IFS= read -r p; do [[ -n "$p" ]] && CUSTOM_PATCHES+=("$p"); done < <(
    find "$ROOT_DIR/patches/custom" -maxdepth 1 -type f -name '*.patch' -print | LC_ALL=C sort
)
if [[ ${#CUSTOM_PATCHES[@]} -eq 0 ]]; then
    CUSTOM_PATCH_FP="none"
else
    CUSTOM_PATCH_FP="$(files_fingerprint "${CUSTOM_PATCHES[@]}")"
    while IFS= read -r p; do
        for up in $(lock_value "$LOCK" '[p["basename"] for p in lock["patches"]]' | tr -d '[]" ' | tr ',' '\n'); do
            [[ "$(basename "$p")" == "$up" ]] && die "custom patch basename collides with upstream: $(basename "$p")"
        done
    done <<<"$(printf '%s\n' "${CUSTOM_PATCHES[@]}")"
fi

if [[ "$DRY_RUN" -eq 1 ]]; then
    TOOLCHAIN_FP="dry-run"
else
    if ! command -v clang >/dev/null 2>&1 || ! command -v ld.lld >/dev/null 2>&1 || \
       ! command -v rustc >/dev/null 2>&1 || ! command -v pahole >/dev/null 2>&1; then
        die "missing toolchain command (run ./scripts/check-deps.sh)"
    fi
    toolchain_blob="$( (clang --version 2>/dev/null | head -1; ld.lld --version 2>/dev/null | head -1; rustc --version 2>/dev/null | head -1; pahole --version 2>/dev/null | head -1; if [[ "$USE_CCACHE" == "yes" ]]; then ccache --version 2>/dev/null | head -1; fi) || true )"
    TOOLCHAIN_FP="$(sha256_string "${toolchain_blob:-unknown}|$(uname -m)")"
fi
PREPARED_FP="$(sha256_string "source=${SOURCE_FP}|config=${CONFIG_FP}|patches=${CUSTOM_PATCH_FP}|toolchain=${TOOLCHAIN_FP}|pkgsource=${SOURCE_B2}")"
EXPECTED_RELEASE="${PKGVER}-${PKGREL}-${KERNEL_SUFFIX}"
EXPECTED_PKG="${PKG_NAME}-${PKGVER}-${PKGREL}-x86_64.pkg.tar.zst"
EXPECTED_HEADERS="${PKG_NAME}-headers-${PKGVER}-${PKGREL}-x86_64.pkg.tar.zst"

INCR_ROOT="$WORK_ROOT/incremental"
KERNEL_TREE="$INCR_ROOT/kernel"
PKGBUILD_DIR="$INCR_ROOT/pkgbuild"
SRC_STAGE_DIR="$PKGBUILD_DIR/src"
PATCH_STAGE="$INCR_ROOT/patch-stage"
SOURCE_STATE="$INCR_ROOT/source-state.json"
BUILD_STATE="$INCR_ROOT/build-state.json"
LOGS_DIR="$INCR_ROOT/logs"
OUT_DIR="$INCR_ROOT/out"

log "package=$PKG_NAME version=$PKGVER-$PKGREL release=$EXPECTED_RELEASE"
log "upstream=$UPSTREAM_PKGBASE ($SOURCE_FILENAME) incremental_tree=$KERNEL_TREE"

if [[ "$DRY_RUN" -eq 1 ]]; then
    state_mode="fresh"
    if [[ -f "$BUILD_STATE" && -d "$KERNEL_TREE" ]]; then
        if python3 - "$BUILD_STATE" <<'PY'
import json, sys
s = json.load(open(sys.argv[1]))
sys.exit(0 if s.get("schema") == 2 and s.get("status") == "prepared" else 1)
PY
        then
            if python3 - "$BUILD_STATE" "$SOURCE_FP" "$CONFIG_FP" "$CUSTOM_PATCH_FP" <<'PY'
import json, sys
s = json.load(open(sys.argv[1]))
sys.exit(0 if (s.get("source_fingerprint") == sys.argv[2] and
               s.get("config_fingerprint") == sys.argv[3] and
               s.get("custom_patch_fingerprint") == sys.argv[4]) else 1)
PY
            then state_mode="reuse"; else state_mode="incremental-update"; fi
        fi
    fi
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
  incremental tree  : $KERNEL_TREE (would: $state_mode)
  output packages   : $EXPECTED_PKG, $EXPECTED_HEADERS
  dist dir          : $DIST_ROOT
EOF
    tmp="$(mktemp -d)"
    trap 'rm -rf "$tmp"' EXIT
    cp_args=()
    for p in "${CUSTOM_PATCHES[@]}"; do cp_args+=(--custom-patch "$p"); done
    python3 "$ROOT_DIR/scripts/prepare-pkgbuild.py" \
        --upstream "$ROOT_DIR/upstream/$UPSTREAM_DIR/PKGBUILD" \
        --output "$tmp/PKGBUILD" --pkg-name "$PKG_NAME" --kernel-suffix "$KERNEL_SUFFIX" \
        --lto-mode "$LTO_MODE" --processor-opt "$PROCESSOR_OPT" \
        --localmodcfg "$LOCALMODCFG" --use-ccache "$USE_CCACHE" "${cp_args[@]}" >/dev/null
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

"$ROOT_DIR/scripts/fetch-source.sh" --work-root "$WORK_ROOT" --profile "${PROFILE:-$ROOT_DIR/config/build.conf}"
ARCHIVE="$WORK_ROOT/downloads/$SOURCE_FILENAME"

if [[ "$CLEAN" -eq 1 ]]; then
    log "--clean requested: removing persistent incremental tree $INCR_ROOT"
    rm -rf "$INCR_ROOT"
fi

write_state() {
    python3 - "$BUILD_STATE" "$SOURCE_FP" "$CONFIG_FP" "$CUSTOM_PATCH_FP" \
        "$TOOLCHAIN_FP" "$PREPARED_FP" "$EXPECTED_RELEASE" "$PKG_NAME" "$PKGVER" "$PKGREL" \
        "$UPSTREAM_COMMIT" "$PATCHES_COMMIT" "$SOURCE_B2" "$CUSTOM_KCFLAGS" "$1" <<'PY'
import json, os, sys, time
(path, source_fp, config_fp, patch_fp, toolchain_fp, prepared_fp, release,
 pkg_name, pkgver, pkgrel, up_commit, p_commit, b2, kcf, tree_updated) = sys.argv[1:]
state = {
    "schema": 2, "status": "prepared", "incremental": True,
    "tree_updated_incrementally": tree_updated == "true",
    "updated_at": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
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
os.makedirs(os.path.dirname(path), exist_ok=True)
tmp = path + ".tmp"
with open(tmp, "w", encoding="utf-8") as f:
    json.dump(state, f, indent=2, sort_keys=True); f.write("\n")
os.replace(tmp, path)
PY
}

stage_patches() {
    rm -rf "$PATCH_STAGE"
    mkdir -p "$PATCH_STAGE"
    while IFS= read -r local_patch; do
        [[ -n "$local_patch" ]] || continue
        cp -f "$ROOT_DIR/$local_patch" "$PATCH_STAGE/$(basename "$local_patch")"
    done < <(lock_value "$LOCK" '[p["local_path"] for p in lock["patches"]]' | python3 -c 'import json,sys; print("\n".join(json.load(sys.stdin)))')
    for p in "${CUSTOM_PATCHES[@]}"; do
        cp -f "$p" "$PATCH_STAGE/$(basename "$p")"
    done
}

stage_pkgbuild_src() {
    mkdir -p "$SRC_STAGE_DIR"
    find "$SRC_STAGE_DIR" -maxdepth 1 -type l -delete
    cp -f "$ROOT_DIR/upstream/$UPSTREAM_DIR/config" "$SRC_STAGE_DIR/config"
    find "$SRC_STAGE_DIR" -maxdepth 1 -type f -name '*.patch' -delete
    cp -f "$PATCH_STAGE"/*.patch "$SRC_STAGE_DIR/"
    # The source tree in pkgbuild/src is a symlink to $INCR_ROOT/kernel. When
    # upstream prepare() runs `cd $_srcname`, its `../config` and `../*.patch`
    # paths resolve relative to the symlink TARGET ($INCR_ROOT), so stage copies
    # there as well.
    cp -f "$ROOT_DIR/upstream/$UPSTREAM_DIR/config" "$INCR_ROOT/config"
    find "$INCR_ROOT" -maxdepth 1 -type f -name '*.patch' -delete
    cp -f "$PATCH_STAGE"/*.patch "$INCR_ROOT/"
    ln -sfn ../../kernel "$SRC_STAGE_DIR/$SRCNAME"
}

generate_pkgbuild() {
    local outfile="$1"
    local cp_args=()
    for p in "${CUSTOM_PATCHES[@]}"; do cp_args+=(--custom-patch "$p"); done
    python3 "$ROOT_DIR/scripts/prepare-pkgbuild.py" \
        --upstream "$ROOT_DIR/upstream/$UPSTREAM_DIR/PKGBUILD" \
        --output "$outfile" --pkg-name "$PKG_NAME" --kernel-suffix "$KERNEL_SUFFIX" \
        --lto-mode "$LTO_MODE" --processor-opt "$PROCESSOR_OPT" \
        --localmodcfg "$LOCALMODCFG" --use-ccache "$USE_CCACHE" "${cp_args[@]}"
}

PREPARE_EXTRA_ARGS=()
if [[ "$SKIP_PREPARE" -eq 1 ]]; then PREPARE_EXTRA_ARGS+=(--skip-prepare); fi

fresh_prepare() {
    log "preparing fresh incremental tree"
    rm -rf "$INCR_ROOT"
    mkdir -p "$KERNEL_TREE" "$PKGBUILD_DIR" "$SRC_STAGE_DIR" "$LOGS_DIR"
    tar -xzf "$ARCHIVE" -C "$KERNEL_TREE" --strip-components=1
    [[ -f "$KERNEL_TREE/Makefile" ]] || die "source extraction did not produce a kernel tree"
    [[ -f "$KERNEL_TREE/scripts/config" ]] || die "source tree missing scripts/config"
    stage_patches
    stage_pkgbuild_src
    generate_pkgbuild "$PKGBUILD_DIR/PKGBUILD" 2>&1 | tee "$LOGS_DIR/pkgbuild.log"
    python3 "$ROOT_DIR/scripts/sync-kernel-tree.py" --tarball "$ARCHIVE" \
        --patch-dir "$PATCH_STAGE" --from-tree "$KERNEL_TREE" --to-tree "$KERNEL_TREE" \
        --state "$SOURCE_STATE" --init-state
    if ! "$ROOT_DIR/scripts/prepare-source.sh" \
            --src-dir "$SRC_STAGE_DIR" \
            --pkgbuild "$PKGBUILD_DIR/PKGBUILD" \
            --upstream-config "$ROOT_DIR/upstream/$UPSTREAM_DIR/config" \
            --custom-config "$ROOT_DIR/config/custom.config" \
            --overrides-config "$OVERRIDES_CONFIG" \
            --baseline-file "$INCR_ROOT/baseline.config" \
            --patches-dir "$PATCH_STAGE" \
            --fingerprint "$PREPARED_FP" "${PREPARE_EXTRA_ARGS[@]}" >"$LOGS_DIR/prepare.log" 2>&1; then
        warn "source preparation failed; log: $LOGS_DIR/prepare.log"
        tail -n 120 "$LOGS_DIR/prepare.log" >&2 || true
        exit 1
    fi
    tail -n 15 "$LOGS_DIR/prepare.log"
    write_state false
}

incremental_update_prepare() {
    local next="$INCR_ROOT/next-$$"
    rm -rf "$next"
    mkdir -p "$next/src/$SRCNAME" "$next/pkgbuild"
    log "preparing new upstream revision in temporary tree $next"
    tar -xzf "$ARCHIVE" -C "$next/src/$SRCNAME" --strip-components=1
    [[ -f "$next/src/$SRCNAME/Makefile" ]] || die "source extraction failed in temporary tree"
    stage_patches
    generate_pkgbuild "$next/pkgbuild/PKGBUILD" 2>&1 | tee "$LOGS_DIR/pkgbuild.log"
    if ! "$ROOT_DIR/scripts/prepare-source.sh" \
            --src-dir "$next/src" \
            --pkgbuild "$next/pkgbuild/PKGBUILD" \
            --upstream-config "$ROOT_DIR/upstream/$UPSTREAM_DIR/config" \
            --custom-config "$ROOT_DIR/config/custom.config" \
            --overrides-config "$OVERRIDES_CONFIG" \
            --baseline-file "$next/baseline.config" \
            --patches-dir "$PATCH_STAGE" \
            --fingerprint "$PREPARED_FP" "${PREPARE_EXTRA_ARGS[@]}" >"$LOGS_DIR/incremental-prepare.log" 2>&1; then
        warn "preparing new revision failed (patch/config conflict); log: $LOGS_DIR/incremental-prepare.log"
        tail -n 120 "$LOGS_DIR/incremental-prepare.log" >&2 || true
        rm -rf "$next"
        exit 1
    fi
    if ! python3 "$ROOT_DIR/scripts/sync-kernel-tree.py" --tarball "$ARCHIVE" \
            --patch-dir "$PATCH_STAGE" --from-tree "$next/src/$SRCNAME" \
            --to-tree "$KERNEL_TREE" --state "$SOURCE_STATE" \
            >"$LOGS_DIR/source-sync.log" 2>&1; then
        warn "source tree delta sync failed; log: $LOGS_DIR/source-sync.log"
        tail -n 80 "$LOGS_DIR/source-sync.log" >&2 || true
        rm -rf "$next"
        return 1
    fi
    tail -n 5 "$LOGS_DIR/source-sync.log"
    cp -f "$next/baseline.config" "$INCR_ROOT/baseline.config" 2>/dev/null || true
    cp -f "$next/pkgbuild/PKGBUILD" "$PKGBUILD_DIR/PKGBUILD"
    stage_pkgbuild_src
    rm -rf "$next"
    if ! "$ROOT_DIR/scripts/prepare-source.sh" --configure-only \
            --src-dir "$SRC_STAGE_DIR" \
            --pkgbuild "$PKGBUILD_DIR/PKGBUILD" \
            --upstream-config "$ROOT_DIR/upstream/$UPSTREAM_DIR/config" \
            --custom-config "$ROOT_DIR/config/custom.config" \
            --overrides-config "$OVERRIDES_CONFIG" \
            --patches-dir "$PATCH_STAGE" \
            --fingerprint "$PREPARED_FP" "${PREPARE_EXTRA_ARGS[@]}" >"$LOGS_DIR/configure.log" 2>&1; then
        warn "refreshing persistent tree config failed; log: $LOGS_DIR/configure.log"
        tail -n 120 "$LOGS_DIR/configure.log" >&2 || true
        return 1
    fi
    tail -n 10 "$LOGS_DIR/configure.log"
    write_state true
    return 0
}

TREE_UPDATED_INCREMENTALLY=0
RESUME=0
NEED_CLEAN=0

if [[ -d "$INCR_ROOT" ]]; then
    if [[ ! -f "$BUILD_STATE" || ! -d "$KERNEL_TREE" || ! -f "$KERNEL_TREE/.config" || ! -f "$SOURCE_STATE" ]]; then
        warn "incremental tree incomplete; falling back to clean build"
        NEED_CLEAN=1
    elif ! python3 - "$BUILD_STATE" "$TOOLCHAIN_FP" <<'PY'
import json, sys
s = json.load(open(sys.argv[1]))
ok = (s.get("schema") == 2 and s.get("status") == "prepared" and
      s.get("toolchain_fingerprint") == sys.argv[2])
sys.exit(0 if ok else 1)
PY
    then
        warn "incremental tree schema/toolchain mismatch; falling back to clean build"
        NEED_CLEAN=1
    fi
fi

if [[ "$NEED_CLEAN" -eq 1 ]]; then
    rm -rf "$INCR_ROOT"
fi

if [[ ! -d "$INCR_ROOT" ]]; then
    fresh_prepare
    RESUME=1
else
    if python3 - "$BUILD_STATE" "$SOURCE_FP" "$CONFIG_FP" "$CUSTOM_PATCH_FP" \
        "$PREPARED_FP" "$EXPECTED_RELEASE" <<'PY'
import json, sys
s = json.load(open(sys.argv[1]))
exp = {"source_fingerprint": sys.argv[2], "config_fingerprint": sys.argv[3],
       "custom_patch_fingerprint": sys.argv[4], "prepared_fingerprint": sys.argv[5],
       "kernel_release": sys.argv[6]}
sys.exit(0 if all(s.get(k) == v for k, v in exp.items()) else 1)
PY
    then
        version_now="$(tr -d '\n' <"$KERNEL_TREE/version" 2>/dev/null || true)"
        if [[ "$version_now" == "$EXPECTED_RELEASE" ]] && \
           "$ROOT_DIR/scripts/verify-config.sh" "$KERNEL_TREE/.config" "$ROOT_DIR/config/custom.config" >/dev/null 2>&1; then
            log "reusing validated incremental tree (upstream/config/patches unchanged)"
            RESUME=1
        else
            warn "cached tree config/version mismatch; falling back to clean build"
            rm -rf "$INCR_ROOT"
            fresh_prepare
            RESUME=1
        fi
    else
        log "upstream/config/patch change detected; updating persistent tree incrementally"
        if incremental_update_prepare; then
            TREE_UPDATED_INCREMENTALLY=1
            RESUME=1
        else
            warn "incremental tree update failed; falling back to clean build"
            fresh_prepare
            RESUME=1
        fi
    fi
fi

if [[ "$PREPARE_ONLY" -eq 1 ]]; then
    log "--prepare-only set; stopping before build"
    exit 0
fi

run_makepkg() {
    rm -rf "$OUT_DIR"
    mkdir -p "$OUT_DIR" "$LOGS_DIR"
    export PKGDEST="$OUT_DIR"
    export LOGDEST="$LOGS_DIR"
    export PKGEXT=".pkg.tar.zst"
    export SOURCE_DATE_EPOCH="$SOURCE_DATE_EPOCH"
    export MAKE_JOBS LLVM_PARALLEL_LINK_JOBS="$LTO_LINK_JOBS" CUSTOM_KCFLAGS
    export KCFLAGS="$CUSTOM_KCFLAGS"
    export MAKEFLAGS="-l${MAKE_LOAD}"
    local makepkg_args=(--noextract --noprepare --noconfirm -f --nosign)
    if [[ "$SKIP_DEPS" -eq 1 ]]; then makepkg_args+=(--nodeps); fi
    (cd "$PKGBUILD_DIR" && makepkg "${makepkg_args[@]}") >"$LOGS_DIR/build.log" 2>&1
}

CLEAN_FALLBACK_DONE=0
while true; do
    log "building/packaging with makepkg (jobs=$MAKE_JOBS, lto_jobs=$LTO_LINK_JOBS, load=$MAKE_LOAD)"
    if run_makepkg; then
        break
    fi
    warn "makepkg build failed; log: $LOGS_DIR/build.log"
    tail -n 160 "$LOGS_DIR/build.log" >&2 || true
    if [[ "$TREE_UPDATED_INCREMENTALLY" -eq 1 && "$CLEAN_FALLBACK_DONE" -eq 0 && "$NO_CLEAN_FALLBACK" -eq 0 ]]; then
        warn "incremental build failed; automatically retrying with a clean incremental tree"
        cp -f "$LOGS_DIR/build.log" "$LOGS_DIR/incremental-failure.log" 2>/dev/null || true
        CLEAN_FALLBACK_DONE=1
        TREE_UPDATED_INCREMENTALLY=0
        fresh_prepare
        continue
    fi
    exit 1
done
tail -n 25 "$LOGS_DIR/build.log"

log "validating packages"
if ! "$ROOT_DIR/scripts/validate-packages.sh" --pkg-dir "$OUT_DIR" \
        --report "$OUT_DIR/validation.json" --profile "${PROFILE:-$ROOT_DIR/config/build.conf}" \
        >"$LOGS_DIR/validation.log" 2>&1; then
    warn "package validation failed; staging directory was not published"
    tail -n 120 "$LOGS_DIR/validation.log" >&2 || true
    exit 1
fi
tail -n 20 "$LOGS_DIR/validation.log"

PREV_LOCK_ARG=()
tmp_prev=""
if [[ -n "$PREVIOUS_LOCK" && -f "$PREVIOUS_LOCK" ]]; then
    PREV_LOCK_ARG=(--previous-lock "$PREVIOUS_LOCK")
else
    tmp_prev="$(mktemp)"
    if git -C "$ROOT_DIR" rev-parse --git-dir >/dev/null 2>&1 && \
       git -C "$ROOT_DIR" show HEAD:upstream/lock.json >"$tmp_prev" 2>/dev/null; then
        PREV_LOCK_ARG=(--previous-lock "$tmp_prev")
    else
        rm -f "$tmp_prev"; tmp_prev=""
    fi
fi
"$ROOT_DIR/scripts/release-notes.sh" --current-lock "$LOCK" "${PREV_LOCK_ARG[@]}" \
    --report "$OUT_DIR/validation.json" --output "$OUT_DIR/release-notes.md" \
    --profile "${PROFILE:-$ROOT_DIR/config/build.conf}" >/dev/null
if [[ -n "$tmp_prev" ]]; then rm -f "$tmp_prev"; fi

PUBLISH_DIR="$DIST_ROOT/${PKGVER}-${PKGREL}-${SOURCE_FP:0:12}"
if [[ -e "$PUBLISH_DIR" ]]; then
    PUBLISH_DIR="${PUBLISH_DIR}-$(date -u +%Y%m%dT%H%M%SZ)"
fi
tmp_pub="${PUBLISH_DIR}.tmp.$$"
mkdir -p "$tmp_pub"
cp -f "$OUT_DIR/$EXPECTED_PKG" "$OUT_DIR/$EXPECTED_HEADERS" \
      "$OUT_DIR/SHA256SUMS" "$OUT_DIR/validation.json" "$OUT_DIR/release-notes.md" \
      "$tmp_pub/"
cp -f "$BUILD_STATE" "$tmp_pub/build-state.json"
cp -f "$LOGS_DIR/build.log" "$tmp_pub/build.log"
cp -f "$WORK_ROOT/logs/source.sha256" "$tmp_pub/source.sha256" 2>/dev/null || true
mv "$tmp_pub" "$PUBLISH_DIR"
ln -sfn "$(basename "$PUBLISH_DIR")" "$DIST_ROOT/latest"

log "published validated build: $PUBLISH_DIR"
log "packages:"
printf '  %s\n  %s\n' "$PUBLISH_DIR/$EXPECTED_PKG" "$PUBLISH_DIR/$EXPECTED_HEADERS"
printf '[kernel-ci] latest=%s\n' "$DIST_ROOT/latest"
