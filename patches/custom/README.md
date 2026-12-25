# Custom patches

Drop `*.patch` files here (unified diffs, `-p1`, against the CachyOS kernel
source tree). Files are sorted by filename and appended to the generated
PKGBUILD's `source` array after all official CachyOS patches.

Build preparation applies every patch with the official `patch -Np1` path and
aborts if any hunk fails or leaves a `.rej` file. Patches are never skipped or
silently dropped. Keep each patch small and document its purpose in the commit
message; config-only changes belong in `config/custom.config`.

## Active patches

| File | Source | Purpose |
|---|---|---|
| `0001-le9uo-1.15-linux7.4.patch` | `firelzrd/le9uo` @ `82c8554`, v1.15 base | Working-set protection under memory pressure (MGLRU + classic LRU). Ported to Linux 7.4: MGLRU `get_type_to_scan()` now takes `scan_control`, preserves proactive `SWAPPINESS_ANON_ONLY`, and `shrink_one()` hook adapted. |
| `0002-le9uo-on-by-default.patch` | `firelzrd/le9uo`, 0002 | Enables `vm.workingset_protection=1` by default. Disable at runtime with `sysctl vm.workingset_protection=0`. |
| `0003-reflex-v0.4.0-linux7.4.patch` | `firelzrd/reflex` @ `f0a6678`, v0.4.0 7.3-rc1 patch | `reflex` CPUFreq governor (schedutil + fast rise path). Applies cleanly to 7.4; added `CPU_FREQ_DEFAULT_GOV_REFLEX` choice so it is built-in and selected as the default governor. Requires amd_pstate/intel_pstate passive or guided mode to actually drive frequency. |
| `0004-poc-selector-v3.0.2-linux7.4.patch` | `firelzrd/poc-selector` @ `e8c1e88`, v3.0.2 7.4-rc7 patch | Bitmap-based O(1) idle CPU selector in CFS wakeup path. Default `CONFIG_SCHED_POC_SELECTOR=y`; runtime toggle `kernel.sched_poc_selector`. |
| `0005-reflex-zenplus-picasso.patch` | local `22xt1` work on Reflex v0.4.0 | Zen+ (family 17h models 0x08/0x18, 4C/8T) tuning: positive-demand trend prediction, asymmetric sustained/burst decay, measured workload classes, SMT-sibling demand sharing, per-CPU cacheline alignment. Governor name, sysfs ABI, and inputs remain upstream Reflex. |
| `0006-lru_cast-v0.3.2-linux7.4.patch` | `firelzrd/lru_cast` @ `63cb2b1`, v0.3.2 7.4-rc7 patch, ported to 7.4.0 and rebased after le9uo | Cost-aware self-tuning LRFU page replacement (`CONFIG_LRU_CAST=y`); replaces active/inactive LRU lists, measures decay/window/anon-file split, includes le9uo clean-file floor and kcompressd async swapout. Port fixed 7.4.0 context drift (filemap/memory/page_io/shmem/mm_inline), removed duplicate `mm_inline.h` include and duplicate `clean_below_min` field already added by le9uo. MGLRU stays built; CAST on at boot, toggle in `/sys/kernel/mm/lru_cast/`. |
| `0007-therm-runtime-toggle.patch` | local `22xt1` work on acpi-cpufreq | Runtime thermal/BIOS limit toggle `therm_ignore` (one rw attr in every `/sys/devices/system/cpu/cpufreq/policyN/`): `1` ignores _PPC/_TPC and forces T0 immediately, `0` re-reads _PPC/_TPC and re-applies the platform caps, then `cpufreq_update_limits` pushes the new limits live. No reboot and no kernel commandline change needed. |

Re-verify custom patches whenever upstream CachyOS kernel source is updated; a
failed hunk must stop preparation and be re-ported, never skipped.
