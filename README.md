# linux-cachyos-bore-lto-custom

Fully automated build/maintenance repository for a **custom CachyOS BORE +
Clang ThinLTO** kernel on Arch Linux.

- Target machine: Lenovo ThinkPad X395, AMD Ryzen 5 PRO 3500U (Picasso,
  4C/8T), 8 GB RAM, Radeon Vega 8.
- Built **only** from CachyOS's `linux-cachyos-bore` packaging with LLVM LTO
  enabled (`_use_llvm_lto=thin`, `_use_lto_suffix=yes`), producing the
  upstream-equivalent `linux-cachyos-bore-lto` variant.
- Package names are unique: `linux-cachyos-bore-lto-custom` and
  `linux-cachyos-bore-lto-custom-headers`.
- The official `linux-cachyos-bore-lto`, `linux-cachyos-bore`, Arch `linux`
  and `linux-lts` packages are never replaced, rebuilt or removed.

## What is tracked

Official upstream sources:

- Repository: <https://github.com/CachyOS/linux-cachyos>
- Tracked variant directory: `linux-cachyos-bore/`
- Files: `PKGBUILD`, `config`, `.SRCINFO`
- Patchset: <https://github.com/CachyOS/kernel-patches> (pinned by commit and
  verified hashes)
- Kernel source: official CachyOS GitHub release tarball + detached GPG
  signature + official `b2sum`
- Current lock: see `upstream/lock.json` (generated/verified by
  `scripts/sync-upstream.sh`)

CachyOS now unifies scheduler variants in `linux-cachyos-bore/PKGBUILD`; the
`-lto` package name comes from `_use_llvm_lto=thin` + `_use_lto_suffix=yes`.
There is no separate upstream `linux-cachyos-bore-lto` directory. This repo
keeps `UPSTREAM_VARIANT=bore` and `LTO_MODE=thin` and refuses to build a
non-LTO or non-BORE kernel.

Custom state, kept separate from upstream files:

- `config/build.conf` — profile: package identity, target CPU, jobs/memory
  limits, work/dist roots.
- `config/custom.config` — persistent kernel config overlay (`CONFIG_CACHY`,
  `CONFIG_SCHED_BORE`, `CONFIG_LTO_CLANG_THIN`, x86-64-v3/Picasso baseline).
- `patches/custom/*.patch` — optional custom patches applied after official
  CachyOS patches; conflicts abort the build.
- `scripts/` — sync, prepare, build, validation, install/rollback, release notes.

## Quick start (local Arch)

```bash
# Sync upstream metadata/patch snapshot (also done by --sync)
./scripts/sync-upstream.sh

# Inspect plan without downloading/building kernel
./scripts/build.sh --dry-run

# Repository self-test (no kernel build, no network, no root)
./scripts/self-test.sh

# Build + validate + package (same scripts as CI)
./scripts/build.sh

# Install latest validated build (validates again, backs up previous custom
# kernel, never touches official kernel)
sudo ./scripts/install-local.sh

# Roll back previous custom kernel
sudo ./scripts/rollback-local.sh
```

Default local limits: `MAKE_JOBS=3`, `LTO_LINK_JOBS=1`, `MAKE_LOAD=3`
(8 GB RAM safe). Override with `./scripts/build.sh --jobs 2 --lto-jobs 1`.
Newer/older retained builds can be installed explicitly with
`sudo ./scripts/install-local.sh --version dist/<build-dir>`.

Build outputs go to `dist/` (previous successful builds are retained;
`dist/latest` points to the newest validated build). Persistent build trees and
downloads go to `~/.cache/cachyos-kernel-ci/`.

## GitHub Actions

Workflow: `.github/workflows/kernel-ci.yml`

- Daily scheduled upstream check (`cron: 23 3 * * *`) plus
  `workflow_dispatch` and pushes touching config/patches/scripts/workflow.
- `monitor`: runs `scripts/sync-upstream.sh`; compares lock fingerprint. If
  nothing relevant changed (`CHANGED=false`), the build job is skipped.
- `build`: Arch Linux container (`archlinux:base-devel`), installs build deps,
  restores persistent build cache (`actions/cache/restore`), runs the exact
  same `./scripts/build.sh --previous-lock previous-lock.json`, validates
  packages, uploads logs/diagnostics/artifacts, saves cache.
- Cache key includes upstream fingerprint + version + custom config/transform
  hash. On restore, `build-state.json` fingerprints (source, config, custom
  patches, toolchain, prepared marker, kernel release) are validated; any
  mismatch or incomplete tree triggers a clean rebuild automatically.
- Cache saves only successful builds and `prune-cache.sh --keep 2` bounds stale
  build trees; downloads/source are retained.
- `release`: only after successful build+validation; creates a GitHub Release
  with both packages, `SHA256SUMS`, `validation.json`, and generated
  `release-notes.md` (upstream changes, patch changes, custom config and
  validation results).
- Failed builds upload logs/diagnostics artifacts but never publish packages
  or releases.

## Validation and safety

Before publishing or installing, `scripts/validate-packages.sh` checks:

- exactly two packages (`linux-cachyos-bore-lto-custom` + `-headers`);
- unique name/version/arch, no `Replaces` of official `linux-cachyos-bore-lto`;
- kernel release `7.4.0-1-cachyos-bore-lto-custom` (no collision with official);
- `vmlinuz`, `pkgbase` content, headers build files, embedded `.config`;
- config has `CONFIG_CACHY=y`, `CONFIG_SCHED_BORE=y`,
  `CONFIG_LTO_CLANG_THIN=y`, x86-64-v3 generic CPU baseline, no full/LTO-none/Zen4/native;
- module `vermagic` matches the custom release;
- archive integrity, checksums, and machine-readable `validation.json`.

Build/failed/incomplete packages are never published: build writes to a staging
directory, validates, then atomically moves to `dist/<version>-<key>/`.
The installer re-validates before `pacman -U`, refuses to replace the official
kernel, backs up the previous custom kernel modules/boot files to
`/var/lib/cachyos-kernel-ci/backups/`, installs only the custom package set,
and runs `mkinitcpio -P` (plus `grub-mkconfig` only if a GRUB config exists).
Previous retained builds are never deleted.

More detail:

- [docs/architecture.md](docs/architecture.md)
- [docs/upstream.md](docs/upstream.md)
- [docs/operations.md](docs/operations.md)
- [docs/troubleshooting.md](docs/troubleshooting.md)
