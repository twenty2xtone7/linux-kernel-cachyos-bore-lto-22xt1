#!/usr/bin/env bash
# Fast repository self-test: no kernel download/compile, no root, no network.
set -euo pipefail
ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=lib.sh
source "$ROOT_DIR/scripts/lib.sh"
load_config ""

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
log "self-test: syntax checks"
for f in "$ROOT_DIR"/scripts/*.sh; do bash -n "$f"; done
for f in "$ROOT_DIR"/scripts/*.py; do python3 -m py_compile "$f"; done
python3 - "$ROOT_DIR" <<'PY'
import json, sys
from pathlib import Path
root = Path(sys.argv[1])
sys.path.insert(0, str(root / "scripts"))
import upstream_sync
lock = json.loads((root / "upstream/lock.json").read_text())
assert lock["upstream_pkgbase"] == "linux-cachyos-bore-lto", lock["upstream_pkgbase"]
assert lock["fingerprint"] == upstream_sync.canonical_fingerprint(lock)
assert any("0001-bore-cachy.patch" in p["path"] for p in lock["patches"])
assert any("dkms-clang.patch" in p["path"] for p in lock["patches"])
print("lock fingerprint + BORE/LTO patch assertions ok")
PY
"$ROOT_DIR/scripts/check-upstream.sh" >/dev/null

log "self-test: generated PKGBUILD identity + custom patch injection"
cp_file="$TMP/0001-self-test.patch"
cat >"$cp_file" <<'EOF'
--- a/README
+++ b/README
@@ -1 +1 @@
-test
+test
EOF
gen="$TMP/PKGBUILD"
python3 "$ROOT_DIR/scripts/prepare-pkgbuild.py" \
    --upstream "$ROOT_DIR/upstream/linux-cachyos-bore/PKGBUILD" \
    --output "$gen" --pkg-name "$PKG_NAME" --kernel-suffix "$KERNEL_SUFFIX" \
    --lto-mode "$LTO_MODE" --processor-opt "$PROCESSOR_OPT" \
    --custom-patch "$cp_file" >/dev/null
python3 - "$gen" "$PKG_NAME" "$KERNEL_SUFFIX" <<'PY'
import subprocess, sys, os
gen, pkg, suffix = sys.argv[1:]
script = r'''
set -euo pipefail
source "$1"
printf 'pkgbase=%s\n' "$pkgbase"
printf 'kernuname=%s\n' "$_kernuname"
printf 'pkgname=%s\n' "${pkgname[*]}"
printf 'cpusched=%s\n' "$_cpusched"
printf 'lto=%s\n' "$_use_llvm_lto"
printf 'lto_suffix=%s\n' "$_use_lto_suffix"
printf 'processor=%s\n' "$_processor_opt"
printf 'has_sched_bore=%s\n' "$(declare -f prepare | grep -c SCHED_BORE)"
printf 'custom_patch=%s\n' "$(printf '%s\n' "${source[@]}" | grep -c 'custom-patches/0001-self-test.patch')"
printf 'flags=%s\n' "${BUILD_FLAGS[*]}"
'''
env = os.environ.copy()
env.update({"XDG_DATA_HOME": os.path.expanduser("~/.local/share"), "MAKE_JOBS": "3",
            "CUSTOM_KCFLAGS": "-mtune=znver1", "LLVM_PARALLEL_LINK_JOBS": "1"})
p = subprocess.run(["bash", "--noprofile", "--norc", "-c", script, "_", gen],
                   env=env, text=True, capture_output=True)
if p.returncode:
    print(p.stdout, p.stderr, file=sys.stderr); sys.exit(1)
vals = dict(line.split("=", 1) for line in p.stdout.splitlines())
assert vals["pkgbase"] == pkg
assert vals["kernuname"].endswith("-" + suffix), vals
assert vals["pkgname"].split() == [pkg, pkg + "-headers"], vals
assert vals["cpusched"] == "bore"
assert vals["lto"] in ("thin", "full", "thin-dist")
assert vals["lto_suffix"] == "yes"
assert vals["processor"] == "generic_v3"
assert int(vals["has_sched_bore"]) >= 1
assert int(vals["custom_patch"]) == 1
assert "KCFLAGS=-mtune=znver1" in vals["flags"]
assert "LLVM_PARALLEL_LINK_JOBS=1" in vals["flags"]
print("generated PKGBUILD assertions ok")
PY

log "self-test: custom config apply + verify"
mkdir -p "$TMP/ksrc/scripts"
cat >"$TMP/ksrc/scripts/config" <<'EOF'
#!/usr/bin/env bash
set -e
file=""
args=()
while [[ $# -gt 0 ]]; do
    case "$1" in
        --file) file="$2"; shift 2 ;;
        --enable) args+=("enable $2"); shift 2 ;;
        --disable) args+=("disable $2"); shift 2 ;;
        --module) args+=("module $2"); shift 2 ;;
        --set-str) args+=("setstr $2 $3"); shift 3 ;;
        --set-val) args+=("setval $2 $3"); shift 3 ;;
        *) echo "mock scripts/config: unknown $1" >&2; exit 2 ;;
    esac
done
for a in "${args[@]}"; do
    set -- $a
    op="$1"; name="$2"; val="${3:-}"
    python3 - "$file" "$op" "$name" "$val" <<'PY'
import sys
f, op, name, val = sys.argv[1:]
lines = open(f).read().splitlines() if __import__('os').path.exists(f) else []
out = [l for l in lines if not (l.startswith(name + "=") or l == f"# {name} is not set")]
if op == "enable": out.append(f"{name}=y")
elif op == "disable": out.append(f"# {name} is not set")
elif op == "module": out.append(f"{name}=m")
elif op == "setstr": out.append(f'{name}="{val}"')
elif op == "setval": out.append(f"{name}={val}")
open(f, "w").write("\n".join(out) + "\n")
PY
done
EOF
chmod +x "$TMP/ksrc/scripts/config"
cp "$ROOT_DIR/upstream/linux-cachyos-bore/config" "$TMP/ksrc/.config"
# Make the fixture lighter while keeping all symbols our overlay touches.
python3 - "$TMP/ksrc/.config" <<'PY'
import sys, re
p = sys.argv[1]
lines = open(p).read().splitlines()
keep = []
for l in lines:
    if "CONFIG_LTO_NONE" in l:
        continue
    if any(s in l for s in ("CONFIG_CACHY", "CONFIG_SCHED_BORE", "CONFIG_LTO_", "CONFIG_GENERIC_CPU=", "CONFIG_MZEN4", "CONFIG_X86_NATIVE_CPU", "CONFIG_X86_64_VERSION")):
        keep.append(l)
open(p, "w").write("\n".join(keep) + "\n")
PY
"$ROOT_DIR/scripts/apply-custom-config.sh" "$ROOT_DIR/config/custom.config" "$TMP/ksrc"
"$ROOT_DIR/scripts/verify-config.sh" "$TMP/ksrc/.config" "$ROOT_DIR/config/custom.config" >/dev/null
printf 'CONFIG_LTO_NONE=y\n' >>"$TMP/ksrc/.config"
if "$ROOT_DIR/scripts/verify-config.sh" "$TMP/ksrc/.config" "$ROOT_DIR/config/custom.config" >/dev/null 2>&1; then
    die "verify-config accepted a forbidden LTO_NONE config"
fi

log "self-test: dry-run plan"
"$ROOT_DIR/scripts/build.sh" --dry-run --skip-deps >/dev/null

log "self-test: validation fails closed on empty directory"
mkdir -p "$TMP/empty"
if "$ROOT_DIR/scripts/validate-packages.sh" --pkg-dir "$TMP/empty" >/dev/null 2>&1; then
    die "validate-packages accepted an empty directory"
fi

log "self-test: workflow structure"
python3 - "$ROOT_DIR/.github/workflows/kernel-ci.yml" <<'PY'
import sys
text = open(sys.argv[1]).read()
for needle in ("jobs:", "monitor:", "build:", "release:", "actions/cache/restore@v4",
               "actions/upload-artifact@v4", "workflow_dispatch:", "schedule:"):
    assert needle in text, needle
try:
    import yaml
    yaml.safe_load(text)
    print("workflow YAML parsed ok")
except ImportError:
    print("PyYAML not installed; workflow text checks ok")
PY

log "ALL SELF-TESTS PASSED"
