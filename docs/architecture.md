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

`build-state.json` records:

- schema, status
- `source_fingerprint` (upstream PKGBUILD/config/.SRCINFO/source b2sum/patches)
- `config_fingerprint` (custom config + transform/prepare scripts + build
  params)
- `custom_patch_fingerprint`
- `toolchain_fingerprint` (clang, ld.lld, rustc, pahole versions + arch)
- `prepared_fingerprint`
- expected `kernel_release`
- upstream/patches commit + source b2sum + custom KCFLAGS

On every build:

1. Existing build tree is reused only if the manifest matches all fingerprints,
   `pkgbuild/.prepared` matches, the source `version` matches, and
   `verify-config.sh` passes.
2. Any mismatch, incomplete tree, or `--clean` wipes only that build tree and
   starts fresh. `make mrproper`/`make clean` are never invoked.
3. CI cache restore is treated as untrusted input: same validation runs inside
   `build.sh` after restore.
4. `makepkg --noextract --noprepare` avoids source re-extraction/patch replay
   and lets `make` incrementally rebuild changed objects.
5. Package generation writes to a staging dir; `dist/` is only modified after
   validation succeeds.
6. Source/config/patch/compiler changes naturally produce a new build key
   (clean fallback); repeated builds with identical inputs reuse the tree.

## Kernel identity

- `pkgbase`: `linux-cachyos-bore-lto-custom`
- headers: `linux-cachyos-bore-lto-custom-headers`
- `pkgver-pkgrel`: tracked from upstream (currently `7.4.0-1`; package pkgrel is
  upstream pkgrel, unique package base avoids colliding with official updates)
- kernel release: `<pkgver>-<pkgrel>-cachyos-bore-lto-custom`
  (e.g. `7.4.0-1-cachyos-bore-lto-custom`)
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
  `config/build.conf` (Picasso/Zen+ tuning without changing ISA baseline).

## Memory / parallel limits

Defaults for target laptop: `MAKE_JOBS=3`, `MAKE_LOAD=3`, `LTO_LINK_JOBS=1`.
`CUSTOM_KCFLAGS` and `LLVM_PARALLEL_LINK_JOBS` are appended to the upstream
`BUILD_FLAGS` by `scripts/prepare-pkgbuild.py`, and all `-j$(nproc)` calls in
upstream `build()` are rewritten to `-j${MAKE_JOBS:-$(nproc)}`.

## Custom patches

`patches/custom/*.patch` are appended to generated PKGBUILD `source` after
official patches and applied by the official `patch -Np1` loop. Any failure or
`.rej` file aborts preparation; nothing is silently skipped. Basename collisions
with official patches are rejected.
