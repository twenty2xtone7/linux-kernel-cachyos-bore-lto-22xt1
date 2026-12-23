# Troubleshooting

## Upstream changed layout / sync fails

`scripts/sync-upstream.sh` fails loudly if:

- `linux-cachyos-bore/PKGBUILD` no longer produces
  `pkgbase=linux-cachyos-bore-lto` with BORE+ThinLTO options;
- source/b2sum lengths mismatch beyond the known dynamic
  `misc/dkms-clang.patch` exception;
- detached `.asc` file missing or signed by an untrusted fingerprint;
- patch/config b2sum mismatch.

Inspect `upstream/linux-cachyos-bore/PKGBUILD` and update
`scripts/prepare-pkgbuild.py` markers only after reviewing the official
packaging change. Never disable verification or substitute Arch config.

## Patch conflict

Preparation applies official patches and then `patches/custom/*.patch` via
the upstream `patch -Np1` loop; any rejected hunk or resulting `.rej` aborts
with files named. Resolve/rebase custom patch against the new official
source/patchset; do not add `|| true` or delete the check. Logs are under
`$WORK_ROOT/incremental/logs/` (`prepare.log`, `incremental-prepare.log`).

## Incremental tree not reused / rebuilt from zero

Expected if the compiler toolchain changed, the incremental tree schema/state is
missing/corrupt, or an incremental build failed and triggered the automatic
clean-tree retry. Log lines include:

```
incremental tree schema/toolchain mismatch; falling back to clean build
incremental build failed; automatically retrying with a clean incremental tree
```

Check `$WORK_ROOT/incremental/build-state.json` and
`$WORK_ROOT/incremental/source-state.json`; logs are under
`$WORK_ROOT/incremental/logs/`. `--clean` forces fresh.
`make clean`/`mrproper` are never run by these scripts.

## OOM during LTO link on low-RAM hosts

Use lower limits:

```bash
./scripts/build.sh --jobs 2 --lto-jobs 1 --load 2
```

`LLVM_PARALLEL_LINK_JOBS=1` is default. Build needs significant disk space
(~10+ GB free for full LTO tree/artifacts); scripts warn/fail if source
download or build fails from disk full.

## GPG verification fails

`fetch-source.sh` imports only `upstream/keys/*.asc` into a temporary GPG home
and requires signer fingerprint in `upstream/lock.json` `validpgpkeys`. Check
`$WORK_ROOT/logs/source-verify.log`; ensure `upstream/source/*.asc` matches
lock sha256. Do not use `--skipinteg` or unverified downloads.

## Package validation failed

`validate-packages.sh` names the failed check. Common causes:

- wrong release suffix: generated PKGBUILD must have
  `_kernuname="${pkgver}-cachyos-bore-lto-custom"` and
  `localversion.20-pkgname` from `pkgbase`; run `--dry-run` and inspect
  `scripts/prepare-pkgbuild.py` output;
- config drift: `config/custom.config` entry not present in embedded `.config`;
  verify official `prepare()` selection and `apply-custom-config.sh` log;
- module vermagic mismatch: source tree reused with wrong config/compiler;
  remove build tree (`--clean`) and rebuild;
- extra package files: staging dir must contain exactly main + headers.

No package is published on validation failure.

## Install refused / rollback

`install-local.sh` requires root and validated `validation.json` +
`SHA256SUMS`; run `--dry-run` first. It never removes official kernels; if
DB/signature issue occurs, fix package validation rather than bypassing it.
Previous custom backup under `/var/lib/cachyos-kernel-ci/backups/` supports
`rollback-local.sh`; official fallback kernel remains bootable.

## CI cache invalid

Cache is untrusted; build logs show fallback clean. The cache key is stable
across upstream versions (based only on config/transform scripts/custom
patches), so a restored tree is updated incrementally for a new CachyOS release.
If a toolchain/schema mismatch occurs, `build.sh` wipes only the incremental
tree and rebuilds cleanly; `prune-cache.sh` removes temporary/legacy entries.
Releases/artifacts retain historical successful builds independently of cache.
