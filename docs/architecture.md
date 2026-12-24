# Architecture

## Flow

```
upstream CachyOS linux-cachyos-bore + kernel-patches
        │  scripts/sync-upstream.sh (upstream_sync.py)
        ▼
upstream/linux-cachyos-bore/{PKGBUILD,config,.SRCINFO}
upstream/patches/7.4/{misc/dkms-clang.patch,sched/0001-bore-cachy.patch}
upstream/source/*.asc       upstream/lock.json (hashes, commits, b2sum)
        │
        │  scripts/build.sh
        ├─ check upstream hashes (lock.json)
        ├─ fetch-source.sh -> GPG signature + b2sum verify -> cached tarball
        ├─ claim persistent build key (source + config + patches + toolchain)
        ├─ extract source once, generate custom PKGBUILD
        ├─ prepare-source.sh:
        │    official PKGBUILD prepare() (patches + upstream config choices)
        │    + config/custom.config overlay + make olddefconfig/prepare
        │    + verify-config.sh (fail on drift) + kernelrelease check
        ├─ makepkg --noextract --noprepare (incremental build/package)
        ├─ validate-packages.sh (config, modules, vermagic, files, metadata)
        └─ atomic publish to dist/<version>-<key>/ + release-notes.md
```

## Build state / cache validity

One persistent kernel tree lives under
`$WORK_ROOT/incremental/{kernel,pkgbuild}`. `build-state.json` records schema
2, status, toolchain fingerprint, source/config/custom-patch fingerprints,
prepared fingerprint, expected kernel release and upstream provenance;
`source-state.json` records the source-path manifest for delta sync.

On every build:

1. Existing tree is reused directly only when schema/status/toolchain and all
   fingerprints match, `version` matches, and `verify-config.sh` passes.
2. If toolchain/schema/tree is invalid/incomplete, the incremental tree is
   wiped and rebuilt cleanly; `make clean`/`mrproper` are never invoked.
3. If upstream source/patches/config changed, the new revision is prepared in a
   temporary tree (official patches/config). Then `scripts/sync-kernel-tree.py`
   copies only changed/added source files into `incremental/kernel`, removes
   deleted source files, preserves mtimes for unchanged files, and leaves build
   artifacts in place. `make` therefore rebuilds only changed files.
4. `.config`/`version`/`localversion.*` are synced and the stable tree is
   refreshed with `olddefconfig`/`prepare`; configuration is re-verified.
5. Package generation writes to a staging dir; `dist/` changes only after
   validation succeeds. Previous retained builds are never deleted.
6. If an incrementally updated tree fails to build, one automatic clean-tree
   retry is attempted before failing (`--no-clean-fallback` disables).
7. CI uses a stable incremental cache key independent of upstream version, so
   new CachyOS releases restore the previous tree and update incrementally.

## Kernel identity

- `pkgbase`: `linux-cachyos-bolt-22xt1`
- headers: `linux-cachyos-bolt-22xt1-headers`
- `pkgver-pkgrel`: tracked from upstream (currently `7.4.0-1`; package pkgrel is
  upstream pkgrel, unique package base avoids colliding with official updates)
- kernel release: `<pkgver>-<pkgrel>-cachyos-bolt-22xt1`
  (e.g. `7.4.0-1-cachyos-bolt-22xt1`)
- `pkgbase` file inside `/usr/lib/modules/<release>/` contains the custom pkgbase
  so mkinitcpio/initramfs integration works independently of the official kernel.

## Custom configuration

`config/custom.config` is applied after the official `prepare()` step, then
normalised with `make olddefconfig` and re-verified. Every entry must remain
present verbatim; otherwise build fails. This pins:

- `CONFIG_CACHY=y`, `CONFIG_SCHED_BORE=y`
- `CONFIG_LTO_CLANG_THIN=y` (full/dist/none forbidden)
- `CONFIG_GENERIC_CPU=y`, `CONFIG_X86_64_VERSION=3`,
  `CONFIG_X86_NATIVE_CPU`/`CONFIG_MZEN4` unset
- custom compiler hint `KCFLAGS=-mtune=znver1` via `CUSTOM_KCFLAGS` in
  `config/build.conf` (Zen+ tuning without changing the ISA baseline).

## Memory / parallel limits

Defaults: `MAKE_JOBS=7`, `MAKE_LOAD=7`, `LTO_LINK_JOBS=1`; local builds use
ccache and localmodconfig, with debug info/BTF disabled in `config/custom.config`.
`CUSTOM_KCFLAGS` and `LLVM_PARALLEL_LINK_JOBS` are appended to the upstream
`BUILD_FLAGS` by `scripts/prepare-pkgbuild.py`, and all `-j$(nproc)` calls in
upstream `build()` are rewritten to `-j${MAKE_JOBS:-$(nproc)}`.

## Custom patches

`patches/custom/*.patch` are appended to generated PKGBUILD `source` after
official patches and applied by the official `patch -Np1` loop. Any failure or
`.rej` file aborts preparation; nothing is silently skipped. Basename collisions
with official patches are rejected.
