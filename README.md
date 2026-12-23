# linux-cachyos-bore-lto-custom

Automated CI/CD for a custom **CachyOS BORE + Clang ThinLTO** kernel on Arch Linux.

- Target: Lenovo ThinkPad X395 — AMD Ryzen 5 PRO 3500U (Picasso), 8 GB RAM.
- Source: official `CachyOS/linux-cachyos` `linux-cachyos-bore` with
  `_use_llvm_lto=thin` + `_use_lto_suffix=yes` (`linux-cachyos-bore-lto`).
- Packages: `linux-cachyos-bore-lto-custom` + `-headers`.
- Kernel release: `7.4.0-1-cachyos-bore-lto-custom`.
- Official Arch/CachyOS kernels are never replaced or removed.

## Layout

- `upstream/` — pinned official PKGBUILD, config, patches, GPG keys, `lock.json`.
- `config/build.conf` — package identity, Picasso tuning, jobs/load limits.
- `config/custom.config` — persistent config overlay (CACHY, BORE, ThinLTO, x86-64-v3).
- `patches/custom/` — optional patches applied after official patches; conflicts abort.
- `scripts/` — sync, build, validate, install/rollback, release notes.
- `.github/workflows/kernel-ci.yml` — scheduled/manual CI, cache, artifacts, releases.

## Local

```bash
./scripts/sync-upstream.sh   # refresh upstream snapshot
./scripts/self-test.sh       # fast checks; no kernel build
./scripts/build.sh --dry-run # inspect plan; no kernel build
./scripts/build.sh           # build + validate + package
sudo ./scripts/install-local.sh
sudo ./scripts/rollback-local.sh
```

Defaults: `MAKE_JOBS=3`, `LTO_LINK_JOBS=1`, `MAKE_LOAD=3`. Override with
`--jobs N --lto-jobs N --load N`. Builds are cached under
`~/.cache/cachyos-kernel-ci/`; validated builds go to `dist/` and previous
builds are retained.

## CI

Workflow checks upstream daily, builds only when relevant files change, uses
the same `scripts/build.sh`, validates before publish, caches/restores build
trees with manifest validation and clean fallback, uploads logs/artifacts, and
creates a GitHub Release only after successful validation.

## Safety

`validate-packages.sh` checks package identity, BORE/ThinLTO/config, module
vermagic, contents and checksums. `install-local.sh` re-validates, backs up the
previous custom kernel, never touches official kernels, and runs `mkinitcpio -P`.

More: `docs/architecture.md`, `docs/upstream.md`, `docs/operations.md`,
`docs/troubleshooting.md`.
