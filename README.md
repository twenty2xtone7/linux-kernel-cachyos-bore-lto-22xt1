# linux-cachyos-bolt-22xt1

Automated CI/CD for a custom **CachyOS BORE + Clang ThinLTO** kernel on Arch Linux.

- Target: generic x86-64-v3 kernel with Zen+ (`znver1`) compiler tuning.
- Source: official `CachyOS/linux-cachyos` `linux-cachyos-bore` with
  `_use_llvm_lto=thin` + `_use_lto_suffix=yes` (`linux-cachyos-bore-lto`).
- Packages: `linux-cachyos-bolt-22xt1` + `-headers`.
- Kernel release: `7.4.0-1-cachyos-bolt-22xt1`.
- Official Arch/CachyOS kernels are never replaced or removed.

## Layout

- `upstream/` — pinned official PKGBUILD, config, patches, GPG keys, `lock.json`.
- `config/build.conf` — package identity, compiler tuning, jobs/load limits.
- `config/custom.config` — persistent config overlay (CACHY, BORE, ThinLTO, x86-64-v3).
- `config/overrides.config` — saved interactive `configure.sh` changes.
- `patches/custom/` — optional patches applied after official patches; conflicts abort.
- `scripts/` — sync, build, validate, install/rollback, release notes.
- `.github/workflows/kernel-ci.yml` — scheduled/manual CI, cache, artifacts, releases.

## Local

```bash
./scripts/kernel-tui.py     # all-in-one TUI: status, configure, build, validate, install, rollback
./scripts/configure.sh      # CLI: prepare tree + open menuconfig; saves overrides
./scripts/update-local.sh    # sync latest CachyOS → incremental build → install
./scripts/update-local.sh --no-install   # build/validate/package only
./scripts/self-test.sh       # fast checks; no kernel build
./scripts/build-progress.sh  # live phase + BTF module progress from build log
./scripts/build.sh --dry-run # inspect plan; no kernel build
./scripts/build.sh           # build current snapshot only
sudo ./scripts/rollback-local.sh
```

One persistent kernel tree lives under `~/.cache/cachyos-kernel-ci/incremental/`.
On a new CachyOS release the new source is prepared in a temporary tree and
delta-synced in: unchanged files keep their mtimes, changed files are touched,
existing object files stay, so `make` rebuilds only what changed. Compiler/tree
mismatches or a failed incremental build automatically fall back to a clean tree.
Defaults: `MAKE_JOBS=7`, `LTO_LINK_JOBS=1`, `MAKE_LOAD=7`; override with
`--jobs N --lto-jobs N --load N`. Local builds use `ccache` (`USE_CCACHE=yes`,
`CCACHE_DIR=~/.cache/ccache`) and `localmodconfig` (`LOCALMODCFG=yes`, uses
`modprobed-db` if present or falls back to `lsmod`). Debug info/BTF are disabled
in `config/custom.config` for fast builds. Validated builds go to `dist/`
(previous builds retained).

## CI

Workflow checks upstream daily, builds only when relevant files change, uses
the same `scripts/build.sh`, validates before publish, and creates a GitHub
Release only after successful validation. Manual dispatch supports
`install_kernel=true`, which runs `scripts/install-local.sh` inside the CI
Arch container to verify installation/initramfs (ephemeral; doesn't touch your
local machine). The Actions cache uses a stable
incremental key (not tied to the upstream version), so a new CachyOS release
restores the earlier build tree and rebuilds incrementally; cache state is
validated and falls back cleanly if incompatible.

## Safety

`validate-packages.sh` checks package identity, BORE/ThinLTO/config, module
vermagic, contents and checksums. `install-local.sh` re-validates, backs up the
previous custom kernel, never touches official kernels, and runs `mkinitcpio -P`.

More: `docs/architecture.md`, `docs/upstream.md`, `docs/operations.md`,
`docs/troubleshooting.md`.
