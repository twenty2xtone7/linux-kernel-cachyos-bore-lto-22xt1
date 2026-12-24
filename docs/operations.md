# Operations

## All-in-one TUI

`./scripts/kernel-tui.py` is a single-file curses TUI (stdlib only) wrapping the
repo workflow: live status/progress, background incremental build (with optional
upstream sync), interactive menuconfig/nconfig/xconfig, dependency check,
dry-run, validate latest packages, install/install dry-run, rollback list/restore,
session build settings (jobs/load/LTO jobs/ccache/localmodconfig), self-test,
cache pruning, log viewer, and config editing (`$EDITOR`). Builds start in a
detached session (`/tmp/kernel-tui-build.log`, pid in
`/tmp/kernel-tui-build.pid`) and keep running if the TUI exits. `--status` prints
a one-shot summary; `--help` prints usage.

## Build locally

Quickest local workflow — configure (optional), sync latest CachyOS, incremental
build, install:

```bash
./scripts/configure.sh      # interactive menuconfig; saves minimal overrides
./scripts/update-local.sh
```

`configure.sh` prepares the tree first, then opens menuconfig/nconfig. Required
BORE/ThinLTO settings remain enforced; only changes relative to the baseline are
stored in `config/overrides.config` and re-applied/verified on builds.

Or build without installing:

```bash
./scripts/build.sh --dry-run
./scripts/build.sh --jobs 3 --lto-jobs 1 --load 3
```

The persistent kernel tree is `$WORK_ROOT/incremental/` (default
`~/.cache/cachyos-kernel-ci/incremental/`). A new upstream version updates it
incrementally via `scripts/sync-kernel-tree.py`: unchanged files keep mtimes,
changed files are touched, old object files stay, `make` rebuilds only deltas.
Toolchain mismatch or incremental build failure triggers a clean-tree fallback
once. `--clean` forces a fresh tree.

Environment / flags:

| flag | default | meaning |
|---|---|---|
| `--jobs` / `MAKE_JOBS` | 7 | compile jobs (`-j`) |
| `--lto-jobs` / `LTO_LINK_JOBS` | 1 | `LLVM_PARALLEL_LINK_JOBS` for ThinLTO |
| `--load` / `MAKE_LOAD` | 7 | make load average limit (`MAKEFLAGS=-l`) |
| `USE_CCACHE` | yes | wrap clang with `ccache` (`no` to disable) |
| `CCACHE_DIR` | `~/.cache/ccache` | persistent compiler cache |
| `LOCALMODCFG` | yes | run `localmodconfig` (uses `modprobed-db`, else `lsmod`) |
| `--work-dir` / `WORK_ROOT` | `~/.cache/cachyos-kernel-ci` | downloads/build trees |
| `--dist-dir` / `DIST_ROOT` | `./dist` | validated published builds |
| `--clean` | off | wipe current build tree before build |
| `--sync` | off | refresh upstream snapshot first |
| `--prepare-only` | off | stop after prepare/config validation |
| `--skip-deps` | off | skip dependency check + makepkg `--nodeps` |

Build output directory: `dist/<pkgver>-<pkgrel>-<buildkey>/`; `dist/latest`
symlink points to newest validated build. Previous builds are never deleted.
Local build logs live in `<work>/builds/<...>/logs/` and are copied into the
published directory (`build.log`). While a build runs, `./scripts/build-progress.sh`
prints the current phase and BTF module count, e.g. `BTF=3040 of ~6625 (45.9%)`.

## Install locally

```bash
sudo ./scripts/install-local.sh --dry-run
sudo ./scripts/install-local.sh
sudo ./scripts/install-local.sh --version dist/7.4.0-1-<key>
```

Installer guarantees:

- reruns `validate-packages.sh` and `sha256sum -c SHA256SUMS` before
  `pacman -U`;
- never invokes `pacman -R`/`-U` on official kernels;
- backs up previous custom `/usr/lib/modules/*cachyos-bolt-22xt1*`,
  `/boot` files with that suffix and cached custom packages to
  `/var/lib/cachyos-kernel-ci/backups/<timestamp>-<version>/`;
- runs `mkinitcpio -P`; on systemd-boot/UKI hosts it writes a UKI preset
  `/etc/mkinitcpio.d/linux-cachyos-bolt-22xt1.preset` and generates
  `/boot/EFI/Linux/arch-linux-cachyos-bolt-22xt1.efi` so the kernel appears
  in the systemd-boot menu; runs `grub-mkconfig -o /boot/grub/grub.cfg` only
  when GRUB config exists, preserving entries for official fallback kernels;
- prints reboot/rollback instructions. No automatic bootloader default change
  is made; select the new entry at boot or via your bootloader tool.

Previous custom release backup is retained; rollback:

```bash
sudo ./scripts/rollback-local.sh --list
sudo ./scripts/rollback-local.sh
sudo ./scripts/rollback-local.sh --backup /var/lib/cachyos-kernel-ci/backups/<dir>
```

Rollback restores backup packages/modules/boot files and reruns initramfs
generation; official kernel is untouched.

## CI operation

Workflow `.github/workflows/kernel-ci.yml`:

- **Monitor** job runs on schedule/manual/push, syncs upstream, emits outputs
  `changed`, `pkgver`, `pkgrel`, `fingerprint`, `cache_key`; commits updated
  `upstream/` snapshot when changed and uploads `upstream-snapshot` artifact.
- **Build** job only runs when `build=true` (upstream changed, force input,
  or push). It runs in `archlinux:base-devel` with `--privileged`, restores
  `cache/kernel` and `cache/ccache` via `actions/cache/restore`, installs deps
  (`ccache` included), creates unprivileged `builder` user, runs the same
  `scripts/build.sh` with `USE_CCACHE=yes` and `LOCALMODCFG=no` (CI keeps the
  full module set), collects failure diagnostics (`scripts/collect-diagnostics.sh`), prunes
  temporary/legacy cache entries (`prune-cache.sh`), saves cache only on
  success, uploads logs/dist artifacts. Cache key is stable across upstream
  versions (hash of config/transform scripts/custom patches only), so a new
  CachyOS build updates the restored incremental tree instead of starting from 0.
- **Release** job only after successful build/validation (unless manual
  `release=false`); creates/updates GitHub Release tag
  `custom-kernel-<pkgver>-<pkgrel>-<fingerprint12>` with both `.pkg.tar.zst`,
  `SHA256SUMS`, `validation.json`, `release-notes.md`.

Cache restore validation: cache is just a restored directory. `build.sh`
checks `build-state.json` fields (`source_fingerprint`, `config_fingerprint`,
`custom_patch_fingerprint`, `toolchain_fingerprint`, `prepared_fingerprint`,
`kernel_release`), `.prepared` marker, source `version`, and config; any
mismatch deletes only that build tree and performs a clean build. Cache keys
include version + upstream fingerprint + config/transform hash; cache save is
skipped on failure.

Manual dispatch inputs: `force_build`, `release`, `install_kernel`, `make_jobs`
(default `7`), `lto_jobs`, `upstream_ref` (optional branch/tag/commit).

`install_kernel=true` runs `scripts/install-local.sh` inside the CI build
container after validation, installing the package set with `pacman -U`,
running `mkinitcpio -P`, and verifying `/usr/lib/modules/<release>/vmlinuz` and
`pkgbase`. It validates the installer end to end in CI; GitHub-hosted runners
are ephemeral, so it does not install on your local machine — download the
release artifact and run `sudo ./scripts/install-local.sh --version <dir>` there.

## Custom config changes

Edit `config/custom.config`, run `./scripts/build.sh --dry-run` to verify
identity, then build. Config fingerprint changes -> new build tree -> automatic
clean prerequisite handling; config is re-verified after prepare. Do not edit
`upstream/linux-cachyos-bore/*`; sync overwrites it from official upstream.

## Failure behavior

- Upstream sync failure/patch/config mismatch: abort before build.
- Patch conflict: `patch` failure or `.rej` detection aborts prepare; build
  tree is left with logs for diagnosis, next run detects incomplete state and
  performs clean build; nothing is published.
- Build failure: staging `out/` retained locally for logs; no dist publish.
- Validation failure: reporting tail in log; no dist publish/release.
- `collect-diagnostics.sh` captures environment, logs, build-state, `.rej`.
