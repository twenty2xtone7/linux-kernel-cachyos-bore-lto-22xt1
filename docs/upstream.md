# Upstream CachyOS tracking

## Official workflow inspected

- Packaging repo: `CachyOS/linux-cachyos`, branch `master`, path
  `linux-cachyos-bore/`.
- Current upstream packaging is unified: `linux-cachyos-bore/PKGBUILD` contains
  `_cpusched:=bore` and `_use_llvm_lto:=none` by default; setting
  `_use_llvm_lto=thin` and `_use_lto_suffix=yes` produces package base
  `linux-cachyos-bore-lto` with headers `linux-cachyos-bore-lto-headers`.
  There is no separate `linux-cachyos-bore-lto/` directory upstream.
- Source tarball: `https://github.com/CachyOS/linux/releases/download/cachyos-<ver>/cachyos-<ver>.tar.gz`
  plus detached `.asc`; verified with `validpgpkeys` in PKGBUILD.
- Patches: `https://raw.githubusercontent.com/cachyos/kernel-patches/master/<major>/...`
  (currently `sched/0001-bore-cachy.patch` and LTO-only `misc/dkms-clang.patch`).
- Official upstream config file is copied by prepare() and upstream `scripts/config`
  choices enable `CACHY`, `SCHED_BORE`, `LTO_CLANG_THIN`, tick/preempt/O3/THP,
  CPU baseline via `_processor_opt`, etc.

Upstream detail discovered during sync: the unified PKGBUILD appends
`misc/dkms-clang.patch` dynamically for LTO but the literal bottom `b2sums`
array has only the default non-LTO entries. Our sync handles this explicitly:
it maps checksums by source order while treating that known dynamic patch as
checksum-less in the PKGBUILD literal, and pins/verifies its content hash via
the recorded `kernel-patches` commit in `upstream/lock.json`. All other files
are verified against official b2sums.

## Sync behavior (`scripts/sync-upstream.sh`)

1. Resolve latest commit of `CachyOS/linux-cachyos@master` and
   `CachyOS/kernel-patches@master` (or `UPSTREAM_REF` override).
2. Fetch `linux-cachyos-bore/{PKGBUILD,config,.SRCINFO}` pinned to that commit.
3. Source PKGBUILD in controlled bash with BORE + ThinLTO options to obtain the
   exact source list and makedepends; fail if upstream no longer yields
   `linux-cachyos-bore-lto`.
4. Fetch detached `.asc`, inspect signing fingerprint, require it in
   `validpgpkeys`; store asc sha256 and signature timestamp for
   `SOURCE_DATE_EPOCH`.
5. Fetch each patch pinned to the `kernel-patches` commit; verify against
   upstream b2sum when present; store path/sha256/size.
6. Verify upstream `config` b2sum.
7. Write `upstream/lock.json` with canonical fingerprint of relevant content
   (upstream files, source URL/b2sum/asc, patches, valid keys, version). Commit
   hashes are recorded for provenance but excluded from the change fingerprint
   so unrelated upstream commits do not trigger builds.
8. If `CHANGED=false` the workflow skips build; if changed, workflow commits
   the snapshot to `upstream/` and builds.

## Reproducibility / integrity

- Kernel tarball: detached GPG verify using only `upstream/keys/*.asc`, signer
  fingerprint must be in lock `validpgpkeys`, and official b2sum must match.
- Archive cached in `$WORK_ROOT/downloads`; re-verified each build.
- Patches/config/PKGBUILD hashes checked on every build before preparation.
- `SOURCE_DATE_EPOCH` derives from the source signature creation time; upstream
  PKGBUILD exports `KBUILD_BUILD_USER/HOST/TIMESTAMP` with it.
- No vanilla Arch kernel config is ever applied; only official CachyOS config
  + explicit persistent overlay.

## Updating manually

```bash
./scripts/update-local.sh            # sync latest + incremental build + install
./scripts/update-local.sh --no-install
./scripts/build.sh --dry-run         # inspect plan
```

A new upstream release is prepared in a temporary tree and delta-synced into
`$WORK_ROOT/incremental/kernel`; unchanged files keep their mtimes so make
reuses existing objects. Patch conflicts or PKGBUILD layout changes fail loudly
during sync/prepare, never silently. CI restores the same incremental tree from
a stable cache key across upstream versions.
