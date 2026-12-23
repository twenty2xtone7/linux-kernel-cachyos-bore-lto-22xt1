#!/usr/bin/env bash
# Generate release notes describing upstream + custom changes and package
# validation results.  Usage:
#   release-notes.sh --current-lock upstream/lock.json --report validation.json \
#       [--previous-lock prev.json] --output release-notes.md [--profile FILE]
set -euo pipefail
ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=lib.sh
source "$ROOT_DIR/scripts/lib.sh"

CURRENT_LOCK="" PREVIOUS_LOCK="" REPORT="" OUTPUT="" PROFILE=""
while [[ $# -gt 0 ]]; do
    case "$1" in
        --current-lock) CURRENT_LOCK="${2:?}"; shift 2 ;;
        --previous-lock) PREVIOUS_LOCK="${2:?}"; shift 2 ;;
        --report) REPORT="${2:?}"; shift 2 ;;
        --output) OUTPUT="${2:?}"; shift 2 ;;
        --profile) PROFILE="${2:?}"; shift 2 ;;
        *) die "unknown argument: $1" ;;
    esac
done
load_config "$PROFILE"
[[ -f "$CURRENT_LOCK" ]] || die "current lock missing: $CURRENT_LOCK"
[[ -f "$REPORT" ]] || die "validation report missing: $REPORT"
[[ -n "$OUTPUT" ]] || die "--output required"
require_cmd python3

python3 - "$CURRENT_LOCK" "$PREVIOUS_LOCK" "$REPORT" "$OUTPUT" \
    "$PKG_NAME" "$KERNEL_SUFFIX" "$ROOT_DIR" <<'PY'
import json, os, sys
cur_path, prev_path, report_path, out_path, pkg_name, suffix, root = sys.argv[1:]
cur = json.load(open(cur_path))
prev = json.load(open(prev_path)) if prev_path and os.path.isfile(prev_path) else None
rep = json.load(open(report_path))
ks = cur["kernel_source"]

def pkg_lines():
    lines = []
    for name, info in sorted(rep.get("packages", {}).items()):
        lines.append(f"- `{name}` — sha256 `{info['sha256']}` ({info['size']} bytes)")
    return "\n".join(lines)

def upstream_changes():
    if not prev:
        return "- Initial tracked build (no previous lock supplied)."
    out = []
    if prev.get("pkgver") != cur.get("pkgver") or prev.get("pkgrel") != cur.get("pkgrel"):
        out.append(f"- Upstream version: `{prev.get('pkgver')}-{prev.get('pkgrel')}` → `{cur.get('pkgver')}-{cur.get('pkgrel')}`")
    if prev.get("upstream_pkgbase") != cur.get("upstream_pkgbase"):
        out.append(f"- Upstream package base: `{prev.get('upstream_pkgbase')}` → `{cur.get('upstream_pkgbase')}`")
    if prev.get("srcname") != cur.get("srcname"):
        out.append(f"- Kernel source tag: `{prev.get('srcname')}` → `{cur.get('srcname')}`")
    pfiles = set(prev.get("upstream_files", {}))
    cfiles = set(cur.get("upstream_files", {}))
    changed_files = [f for f in sorted(pfiles | cfiles)
                     if prev.get("upstream_files", {}).get(f) != cur.get("upstream_files", {}).get(f)]
    if changed_files:
        out.append("- Upstream packaging/config files changed: " + ", ".join(f"`{f}`" for f in changed_files))
    pp = {p["path"]: p["sha256"] for p in prev.get("patches", [])}
    cp = {p["path"]: p["sha256"] for p in cur.get("patches", [])}
    added = sorted(set(cp) - set(pp))
    removed = sorted(set(pp) - set(cp))
    modified = sorted(k for k in set(cp) & set(pp) if cp[k] != pp[k])
    if added: out.append("- Patches added: " + ", ".join(f"`{x}`" for x in added))
    if modified: out.append("- Patches updated: " + ", ".join(f"`{x}`" for x in modified))
    if removed: out.append("- Patches removed: " + ", ".join(f"`{x}`" for x in removed))
    if prev.get("patches_commit") != cur.get("patches_commit"):
        out.append(f"- Patchset repository commit: `{prev.get('patches_commit', '')[:12]}` → `{cur.get('patches_commit', '')[:12]}`")
    if not out:
        out.append("- No relevant upstream version, packaging, config or patch changes detected.")
    return "\n".join(out)

patches = "\n".join(f"- `{p['path']}` — sha256 `{p['sha256']}`" for p in cur.get("patches", []))
import glob
custom_patch_paths = sorted(glob.glob(os.path.join(root, "patches/custom/*.patch")))
custom_patches = "\n".join(f"- `patches/custom/{os.path.basename(p)}`" for p in custom_patch_paths) or "- None in this revision."
checks = "\n".join(f"- {k}: {'PASS' if v is True else 'FAIL' if v is False else v}"
                   for k, v in sorted(rep.get("checks", {}).items()))
notes = f"""# {pkg_name} {cur['pkgver']}-{cur['pkgrel']}

Custom CachyOS **BORE + Clang ThinLTO** kernel for the Lenovo ThinkPad X395
(AMD Ryzen 5 PRO 3500U, Picasso, 8 GB RAM). The official Arch/CachyOS
`linux-cachyos-bore-lto` kernel is never replaced, removed or modified.

## Build identity

- Package: `{pkg_name}` (headers: `{pkg_name}-headers`)
- Upstream base: `{cur['upstream_pkgbase']}` {cur['pkgver']}-{cur['pkgrel']}
- Kernel release: `{rep.get('kernel_release', '')}`
- Upstream repository: `{cur['upstream_repo']}` @ `{cur['upstream_commit']}`
- Patchset repository: `{cur['patches_repo']}` @ `{cur['patches_commit']}`
- Source tarball: `{ks['filename']}`
- Official source b2sum: `{ks['b2sum']}`
- Source signature: valid, fingerprint `{ks.get('signing_fpr', '')}`
- Config baseline: official `{cur['upstream_dir']}/config`
- Custom config overlay: `config/custom.config` (pinned BORE, CACHY, Clang ThinLTO, x86-64-v3)
- Compiler tuning: `{os.environ.get('CUSTOM_KCFLAGS', '')}`

## Upstream changes

{upstream_changes()}

## Official CachyOS patches applied

{patches}

## Custom patches

{custom_patches}

## Validation

{checks}

## Packages

{pkg_lines()}

## Install / rollback

Build locally with:

```
./scripts/build.sh
./scripts/install-local.sh   # validates packages first; keeps official kernel untouched
```

Previous successful builds are retained under `dist/` (local) and GitHub
Actions artifacts/releases (CI). Roll back with `./scripts/rollback-local.sh`.
"""
with open(out_path, "w", encoding="utf-8") as f:
    f.write(notes)
print(f"[kernel-ci] wrote release notes: {out_path}")
PY
