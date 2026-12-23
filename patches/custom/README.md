# Custom patches

Drop `*.patch` files here (unified diffs, `-p1`, against the CachyOS kernel
source tree). Files are sorted by filename and appended to the generated
PKGBUILD's `source` array after all official CachyOS patches.

Build preparation applies every patch with the official `patch -Np1` path and
aborts if any hunk fails or leaves a `.rej` file. Patches are never skipped or
silently dropped. Keep each patch small and document its purpose in the commit
message; config-only changes belong in `config/custom.config`.
