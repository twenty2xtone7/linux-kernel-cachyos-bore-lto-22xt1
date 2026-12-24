#!/usr/bin/env python3
"""Generate our custom PKGBUILD from the verified upstream CachyOS PKGBUILD.

The official upstream file stays untouched under upstream/.  This transform is
deliberately narrow and fails loudly if upstream markers disappear, so a
packaging change cannot silently turn this into a non-LTO or vanilla kernel.
"""

from __future__ import annotations

import argparse
import hashlib
import re
import subprocess
import sys
from pathlib import Path


def die(msg: str) -> None:
    print(f"[kernel-ci] ERROR: {msg}", file=sys.stderr)
    sys.exit(1)


def replace_exact(text: str, old: str, new: str, count: int = 1) -> str:
    if text.count(old) < count:
        die(f"upstream PKGBUILD marker missing (expected {count}): {old!r}")
    return text.replace(old, new, count)


def b2sum_file(path: Path) -> str:
    p = subprocess.run(["b2sum", str(path)], stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    if p.returncode != 0:
        die(f"b2sum failed for {path}")
    return p.stdout.decode().split()[0]


def main() -> None:
    ap = argparse.ArgumentParser()
    ap.add_argument("--upstream", required=True, type=Path)
    ap.add_argument("--output", required=True, type=Path)
    ap.add_argument("--pkg-name", required=True)
    ap.add_argument("--kernel-suffix", required=True)
    ap.add_argument("--lto-mode", required=True)
    ap.add_argument("--processor-opt", required=True)
    ap.add_argument("--localmodcfg", choices=("yes", "no"), default="no")
    ap.add_argument("--use-ccache", choices=("yes", "no"), default="no")
    ap.add_argument("--custom-patch", action="append", default=[], type=Path)
    ap.add_argument("--custom-config", type=Path,
                    default=Path(__file__).resolve().parent.parent / "config/custom.config")
    args = ap.parse_args()

    if args.lto_mode not in ("thin", "full", "thin-dist"):
        die(f"LTO must be enabled for linux-cachyos-bolt-22xt1; got {args.lto_mode!r}")
    if args.processor_opt not in ("generic_v1", "generic_v2", "generic_v3", "generic_v4",
                                  "zen4", "native"):
        die(f"unsupported PROCESSOR_OPT: {args.processor_opt!r}")

    text = args.upstream.read_text(encoding="utf-8")

    # 1. Force the exact BORE + LTO variant options, independent of upstream
    # defaults.  The upstream unified PKGBUILD defaults to _use_llvm_lto=none.
    text, n = re.subn(r'^: "\$\{_cpusched:=.*\}"$', ': "${_cpusched:=bore}"', text, flags=re.M)
    if n != 1:
        die(f"could not pin _cpusched (matches={n})")
    text, n = re.subn(r'^: "\$\{_use_llvm_lto:=.*\}"$', f': "${{_use_llvm_lto:={args.lto_mode}}}"', text, flags=re.M)
    if n != 1:
        die(f"could not pin _use_llvm_lto (matches={n})")
    text, n = re.subn(r'^: "\$\{_use_lto_suffix:=.*\}"$', ': "${_use_lto_suffix:=yes}"', text, flags=re.M)
    if n != 1:
        die(f"could not pin _use_lto_suffix (matches={n})")
    text, n = re.subn(r'^: "\$\{_use_gcc_suffix:=.*\}"$', ': "${_use_gcc_suffix:=no}"', text, flags=re.M)
    if n != 1:
        die(f"could not pin _use_gcc_suffix (matches={n})")
    text, n = re.subn(r'^: "\$\{_processor_opt:=.*\}"$', f': "${{_processor_opt:={args.processor_opt}}}"', text, flags=re.M)
    if n != 1:
        die(f"could not pin _processor_opt (matches={n})")

    # localmodconfig: trim modules to the local machine when enabled.  The
    # generated prepare() uses modprobed.db when present and falls back to a
    # snapshot of lsmod otherwise.
    text = replace_exact(text, ': "${_localmodcfg:=no}"',
                         f': "${{_localmodcfg:={args.localmodcfg}}}"')

    # BTF is off when DEBUG_INFO_NONE is pinned and no overlay enables debug/BTF.
    # pahole is then unused, and an older distro pahole must not fail makepkg's
    # versioned makedepends check (extra/pahole may lag CachyOS).
    def btf_disabled() -> bool:
        files = [args.custom_config, args.custom_config.parent / "overrides.config"]
        custom = args.custom_config
        if not custom.is_file():
            return False
        if not any(l.strip() == "CONFIG_DEBUG_INFO_NONE=y" for l in custom.read_text().splitlines()):
            return False
        for f in files:
            if not f.is_file():
                continue
            for l in f.read_text().splitlines():
                if re.match(r"^CONFIG_DEBUG_INFO(_BTF|_BTF_MODULES)?=y$|^CONFIG_DEBUG_INFO_BTF(_MODULES)?=y$", l.strip()):
                    return False
        return True

    if btf_disabled():
        text = replace_exact(
            text,
            "    makedepends+=(clang llvm lld 'pahole>=1:1.32-2')",
            "    makedepends+=(clang llvm lld)",
        )
        # No .BTF section when BTF is off, so bpftool cannot dump vmlinux.h.
        # Skip header generation and omit vmlinux.h from the headers package.
        text = replace_exact(
            text,
            "    make -C tools/bpf/bpftool vmlinux.h feature-clang-bpf-co-re=1\n",
            "    # BTF disabled: skip tools/bpf/bpftool vmlinux.h generation\n",
        )
        text = replace_exact(
            text,
            "        localversion.* version vmlinux tools/bpf/bpftool/vmlinux.h\n",
            "        localversion.* version vmlinux\n",
        )

    # Optional ccache wrapper for clang.  Keep the rest of BUILD_FLAGS intact
    # so ThinLTO, lld and LLVM_IAS behavior stay unchanged.
    if args.use_ccache == "yes":
        text = replace_exact(
            text,
            '    BUILD_FLAGS=(\n        CC=clang\n        LD=ld.lld\n        LLVM=1\n        LLVM_IAS=1\n    )',
            '    BUILD_FLAGS=(\n        "CC=ccache clang"\n        LD=ld.lld\n        LLVM=1\n        LLVM_IAS=1\n    )',
        )

    old_localmod = '''    if [ "$_localmodcfg" = "yes" ]; then
        if [ -e "$_localmodcfg_path" ]; then
            echo "Running Steven Rostedt's make localmodconfig now"
            make "${BUILD_FLAGS[@]}" LSMOD="${_localmodcfg_path}" localmodconfig
        else
            _die "No modprobed.db data found"
        fi
    fi'''
    new_localmod = '''    if [ "$_localmodcfg" = "yes" ]; then
        if [ ! -s "$_localmodcfg_path" ]; then
            echo "No modprobed.db data found; capturing current lsmod"
            _localmodcfg_path="$srcdir/lsmod.localmodconfig"
            lsmod > "$_localmodcfg_path"
        fi
        if [ -s "$_localmodcfg_path" ]; then
            echo "Running Steven Rostedt's make localmodconfig now"
            make "${BUILD_FLAGS[@]}" LSMOD="${_localmodcfg_path}" localmodconfig < /dev/null
        else
            _die "No modprobed.db data found and lsmod snapshot is empty"
        fi
    fi'''
    text = replace_exact(text, old_localmod, new_localmod)

    # 2. Unique package base and kernel uname.  Keep upstream's pkgname array
    # construction (main + headers) and package functions intact.
    text = replace_exact(text, 'pkgbase="linux-$_pkgsuffix"', f'pkgbase="{args.pkg_name}"')
    text = replace_exact(text, '_kernuname="${pkgver}-${_pkgsuffix}"',
                         f'_kernuname="${{pkgver}}-{args.kernel_suffix}"')

    # 3. Configurable parallel build + custom compiler tuning.  Upstream
    # hardcodes -j"$(nproc)" in build(); replace every occurrence.
    jobs_before = text.count('-j"$(nproc)"')
    if jobs_before == 0:
        die("upstream PKGBUILD no longer contains -j\"$(nproc)\" build markers")
    text = text.replace('-j"$(nproc)"', '-j"${MAKE_JOBS:-$(nproc)}"')

    # Inject custom flags after the LTO BUILD_FLAGS block.  This is applied to
    # the kernel make invocations, including prepare/build and module builds.
    marker = "\n# WARNING The ZFS module doesn't build with selected RT sched due to licensing issues.\n"
    if marker not in text:
        die("upstream PKGBUILD BUILD_FLAGS marker missing")
    inject = """
# --- custom CI build settings (appended by scripts/prepare-pkgbuild.py) ---
: "${MAKE_JOBS:=7}"
: "${CUSTOM_KCFLAGS:=-mtune=znver1}"
: "${LLVM_PARALLEL_LINK_JOBS:=1}"
if [ -n "${CUSTOM_KCFLAGS:-}" ]; then
    BUILD_FLAGS+=("KCFLAGS=${CUSTOM_KCFLAGS}")
fi
if [ -n "${LLVM_PARALLEL_LINK_JOBS:-}" ]; then
    BUILD_FLAGS+=("LLVM_PARALLEL_LINK_JOBS=${LLVM_PARALLEL_LINK_JOBS}")
fi
# --- end custom CI build settings ---
"""
    text = text.replace(marker, inject + marker, 1)

    # 4. Custom patches are appended to the source array in sorted order.  The
    # official prepare() loop applies every *.patch entry with patch -Np1; we
    # fail on conflicts instead of dropping a patch.
    custom_lines = ["\n# --- custom patches (managed; do not edit generated file) ---\n"]
    for patch in sorted(args.custom_patch, key=lambda p: p.name):
        if not patch.is_file():
            die(f"custom patch missing: {patch}")
        base = patch.name
        if not base.endswith(".patch"):
            die(f"custom patch must end in .patch: {patch}")
        # Stage name uses custom-patches/<basename>; prepare-source copies the
        # file to srcdir/<basename>, which upstream prepare reads as ../<basename>.
        source_entry = f"custom-patches/{base}"
        custom_lines.append(f"source+=({source_entry!r})\n")
        custom_lines.append(f"b2sums+=({b2sum_file(patch)!r})\n")
    if args.custom_patch:
        custom_lines.append("# --- end custom patches ---\n")
        text = text.rstrip() + "\n" + "".join(custom_lines)

    # 5. Basic safety assertions on the generated script.
    for required in (
        f'pkgbase="{args.pkg_name}"',
        f'_kernuname="${{pkgver}}-{args.kernel_suffix}"',
        ': "${_use_llvm_lto:=' + args.lto_mode + '}"',
        ': "${_cpusched:=bore}"',
        f': "${{_localmodcfg:={args.localmodcfg}}}"',
        "SCHED_BORE",
        "LTO_CLANG",
        "CC=ccache clang" if args.use_ccache == "yes" else "CC=clang",
    ):
        if required not in text:
            die(f"generated PKGBUILD missing required marker: {required!r}")

    args.output.parent.mkdir(parents=True, exist_ok=True)
    args.output.write_text(text, encoding="utf-8")
    # Syntax check generated PKGBUILD.
    p = subprocess.run(["bash", "-n", str(args.output)], stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    if p.returncode != 0:
        sys.stderr.write(p.stderr.decode())
        die("generated PKGBUILD failed bash -n")
    print(f"[kernel-ci] generated {args.output} "
          f"(custom patches={len(args.custom_patch)}, jobs markers={jobs_before})")


if __name__ == "__main__":
    main()
