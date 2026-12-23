#!/usr/bin/env python3
"""Synchronize the official CachyOS linux-cachyos-bore packaging snapshot.

Tracks ONLY the files that affect the BORE + LTO kernel we build:
  - upstream/linux-cachyos-bore/{PKGBUILD,config,.SRCINFO}
  - every patch referenced by the selected BORE+LTO PKGBUILD source list
  - the detached GPG signature for the kernel source release

The source tarball itself is downloaded/cached by the build step and verified
with GPG + the official b2sum before extraction.
"""

from __future__ import annotations

import argparse
import hashlib
import json
import os
import re
import shutil
import subprocess
import sys
import time
import urllib.error
import urllib.request
from pathlib import Path

SCHEMA = 1


def log(msg: str) -> None:
    print(f"[kernel-ci] {msg}")


def die(msg: str) -> None:
    print(f"[kernel-ci] ERROR: {msg}", file=sys.stderr)
    sys.exit(1)


def run(cmd: list[str], *, timeout: int = 120, check: bool = True, env: dict | None = None,
        text: bool = True) -> subprocess.CompletedProcess:
    p = subprocess.run(cmd, timeout=timeout, env=env, text=text,
                       stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    if check and p.returncode != 0:
        sys.stderr.write(p.stderr if isinstance(p.stderr, str) else p.stderr.decode("utf-8", "replace"))
        die(f"command failed ({p.returncode}): {' '.join(cmd)}")
    return p


def fetch(url: str, dest: Path | None = None, timeout: int = 60) -> bytes:
    headers = {"User-Agent": "cachyos-kernel-ci/1"}
    tok = os.environ.get("GITHUB_TOKEN")
    if tok and "api.github.com" in url:
        headers["Authorization"] = f"Bearer {tok}"
    last = None
    for attempt in range(1, 6):
        try:
            req = urllib.request.Request(url, headers=headers)
            with urllib.request.urlopen(req, timeout=timeout) as r:
                data = r.read()
            if dest is not None:
                dest.parent.mkdir(parents=True, exist_ok=True)
                tmp = dest.with_name(dest.name + ".tmp")
                tmp.write_bytes(data)
                tmp.replace(dest)
            return data
        except Exception as e:  # noqa: BLE001 - retry all network failures
            last = e
            if attempt < 5:
                time.sleep(min(2 ** attempt, 15))
    die(f"download failed after retries: {url}: {last}")


def resolve_commit(repo: str, ref: str) -> str:
    if re.fullmatch(r"[0-9a-fA-F]{40}", ref):
        return ref.lower()
    url = f"https://github.com/{repo}.git"
    # Try branch, then tag.
    for candidate in (f"refs/heads/{ref}", f"refs/tags/{ref}", ref):
        p = run(["git", "ls-remote", url, candidate], timeout=60, check=False)
        if p.returncode == 0 and p.stdout.strip():
            return p.stdout.splitlines()[0].split()[0].lower()
    die(f"cannot resolve upstream ref {ref!r} in {repo}")


def source_pkgbuild(pkgbuild: Path, env_extra: dict[str, str]) -> dict[str, object]:
    """Source the official PKGBUILD in a controlled bash and extract metadata.

    The PKGBUILD only defines variables/functions at top level; no build code is
    executed.  We still set explicit build-option env values so the source list
    corresponds to our BORE + ThinLTO variant.
    """
    script = r'''
set -euo pipefail
source "$1"
printf 'pkgbase\t%s\n' "$pkgbase"
printf 'pkgver\t%s\n' "$pkgver"
printf 'pkgrel\t%s\n' "$pkgrel"
printf 'srcname\t%s\n' "$_srcname"
printf 'patchsource\t%s\n' "$_patchsource"
printf 'major\t%s\n' "$_major"
printf 'minor\t%s\n' "$_minor"
printf 'tagrel\t%s\n' "$_tagrel"
printf 'kernuname\t%s\n' "$_kernuname"
printf 'llvm_lto\t%s\n' "$_use_llvm_lto"
printf 'cpusched\t%s\n' "$_cpusched"
printf 'pkgsuffix\t%s\n' "$_pkgsuffix"
for x in "${source[@]}"; do printf 'source\t%s\n' "$x"; done
for x in "${b2sums[@]}"; do printf 'b2sum\t%s\n' "$x"; done
for x in "${validpgpkeys[@]}"; do printf 'pgpkey\t%s\n' "$x"; done
for x in "${makedepends[@]}"; do printf 'makedep\t%s\n' "$x"; done
for x in "${pkgname[@]}"; do printf 'pkgname\t%s\n' "$x"; done
'''
    env = os.environ.copy()
    env.update(env_extra)
    p = subprocess.run(["bash", "--noprofile", "--norc", "-c", script, "_", str(pkgbuild)],
                       env=env, text=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                       timeout=60)
    if p.returncode != 0:
        sys.stderr.write(p.stderr)
        die("failed to source upstream PKGBUILD (upstream packaging syntax changed?)")
    out: dict[str, object] = {}
    lists: dict[str, list[str]] = {"source": [], "b2sum": [], "pgpkey": [], "makedep": [], "pkgname": []}
    for line in p.stdout.splitlines():
        if "\t" not in line:
            continue
        k, v = line.split("\t", 1)
        if k in lists:
            lists[k].append(v)
        else:
            out[k] = v
    out.update(lists)
    return out


def gpg_signature_info(asc: Path) -> tuple[str, int]:
    p = run(["gpg", "--list-packets", str(asc)], timeout=30)
    text = p.stdout
    m_fpr = re.search(r"issuer fpr v4 ([0-9A-Fa-f]{40})", text)
    m_created = re.search(r"created (\d+)", text)
    if not m_fpr:
        die(f"cannot find issuer fingerprint in {asc}")
    return m_fpr.group(1).upper(), int(m_created.group(1)) if m_created else 0


def sha256_bytes(b: bytes) -> str:
    return hashlib.sha256(b).hexdigest()


def sha256_file(p: Path) -> str:
    h = hashlib.sha256()
    with p.open("rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def b2sum_bytes(b: bytes) -> str:
    p = subprocess.run(["b2sum"], input=b, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    if p.returncode != 0:
        die("b2sum failed")
    return p.stdout.decode().split()[0]


def canonical_fingerprint(lock: dict) -> str:
    relevant = {
        "schema": lock["schema"],
        "upstream_repo": lock["upstream_repo"],
        "upstream_branch": lock["upstream_branch"],
        "upstream_dir": lock["upstream_dir"],
        "upstream_files": lock["upstream_files"],
        "kernel_source": {k: lock["kernel_source"][k] for k in
                          ("url", "asc_url", "filename", "b2sum", "asc_sha256", "signing_fpr")},
        "patches": lock["patches"],
        "validpgpkeys": lock["validpgpkeys"],
        "pkgver": lock["pkgver"],
        "pkgrel": lock["pkgrel"],
        "srcname": lock["srcname"],
        "upstream_pkgbase": lock["upstream_pkgbase"],
    }
    blob = json.dumps(relevant, sort_keys=True, separators=(",", ":")).encode()
    return hashlib.sha256(blob).hexdigest()


def verify_snapshot(root: Path, lock: dict) -> None:
    errors: list[str] = []
    for name, rel in (("PKGBUILD", "upstream/linux-cachyos-bore/PKGBUILD"),
                      ("config", "upstream/linux-cachyos-bore/config"),
                      (".SRCINFO", "upstream/linux-cachyos-bore/.SRCINFO")):
        p = root / rel
        if not p.is_file():
            errors.append(f"missing {rel}")
        elif sha256_file(p) != lock["upstream_files"][name]:
            errors.append(f"hash mismatch: {rel}")
    for patch in lock["patches"]:
        p = root / patch["local_path"]
        if not p.is_file():
            errors.append(f"missing {patch['local_path']}")
        elif sha256_file(p) != patch["sha256"]:
            errors.append(f"hash mismatch: {patch['local_path']}")
    asc = root / lock["kernel_source"]["asc_local_path"]
    if not asc.is_file():
        errors.append(f"missing {lock['kernel_source']['asc_local_path']}")
    elif sha256_file(asc) != lock["kernel_source"]["asc_sha256"]:
        errors.append(f"hash mismatch: {lock['kernel_source']['asc_local_path']}")
    if errors:
        for e in errors:
            print(f"[kernel-ci] ERROR: {e}", file=sys.stderr)
        die("upstream snapshot verification failed; run ./scripts/sync-upstream.sh")
    log("upstream snapshot hashes verified")


def sync(args: argparse.Namespace, cfg: dict[str, str]) -> dict:
    root = Path(args.root).resolve()
    out_dir = root / "upstream"
    up_files_dir = out_dir / "linux-cachyos-bore"
    up_files_dir.mkdir(parents=True, exist_ok=True)
    out_dir.mkdir(parents=True, exist_ok=True)

    repo = cfg.get("UPSTREAM_REPO", "CachyOS/linux-cachyos")
    branch = os.environ.get("UPSTREAM_REF") or cfg.get("UPSTREAM_BRANCH", "master")
    up_dir = cfg.get("UPSTREAM_DIR", "linux-cachyos-bore")
    patches_repo = cfg.get("UPSTREAM_PATCHES_REPO", "CachyOS/kernel-patches")
    patches_branch = cfg.get("UPSTREAM_PATCHES_BRANCH", "master")

    log(f"resolving {repo}@{branch} and {patches_repo}@{patches_branch}")
    upstream_commit = resolve_commit(repo, branch)
    patches_commit = resolve_commit(patches_repo, patches_branch)
    log(f"upstream commit {upstream_commit}, patches commit {patches_commit}")

    raw_base = f"https://raw.githubusercontent.com/{repo}/{upstream_commit}/{up_dir}"
    upstream_files: dict[str, str] = {}
    for name in ("PKGBUILD", "config", ".SRCINFO"):
        url = f"{raw_base}/{name}"
        dest = up_files_dir / name
        log(f"fetching {name}")
        data = fetch(url, dest)
        upstream_files[name] = sha256_bytes(data)

    # Extract the source list for our build options.  These values mirror
    # config/build.conf; a build profile that changes variant/LTO must keep the
    # sync inputs explicit so we never track the wrong variant.
    env_extra = {
        "_cpusched": cfg.get("UPSTREAM_VARIANT", "bore"),
        "_use_llvm_lto": cfg.get("LTO_MODE", "thin"),
        "_use_lto_suffix": cfg.get("LTO_SUFFIX", "yes"),
        "_use_gcc_suffix": cfg.get("GCC_SUFFIX", "no"),
        "_processor_opt": cfg.get("PROCESSOR_OPT", "generic_v3"),
        "_cachy_config": "yes",
        "_makenconfig": "no",
        "_makexconfig": "no",
        "_localmodcfg": "no",
        "_use_current": "no",
        "_use_kcfi": "no",
        "_build_zfs": "no",
        "_build_nvidia_open": "no",
        "_build_nvidia_580xx": "no",
        "_build_r8125": "no",
        "_build_debug": "no",
        "_autofdo": "no",
        "_propeller": "no",
        "XDG_DATA_HOME": os.environ.get("XDG_DATA_HOME", os.path.expanduser("~/.local/share")),
    }
    meta = source_pkgbuild(up_files_dir / "PKGBUILD", env_extra)
    expected_pkgbase = "linux-cachyos-bore-lto"
    if meta.get("pkgbase") != expected_pkgbase:
        die(f"upstream PKGBUILD produced pkgbase={meta.get('pkgbase')!r}, expected {expected_pkgbase!r}")
    if meta.get("cpusched") != "bore" or meta.get("llvm_lto") not in ("thin", "full", "thin-dist"):
        die("upstream PKGBUILD is not using BORE + LLVM LTO with the requested options")

    sources: list[str] = list(meta["source"])  # type: ignore[arg-type]
    b2sums: list[str] = list(meta["b2sum"])    # type: ignore[arg-type]
    # CachyOS's unified PKGBUILD adds the LTO-only dkms-clang.patch to source[]
    # dynamically, while the literal b2sums array at the bottom still matches
    # the default non-LTO source order.  Map checksums by source order while
    # treating that known dynamic patch as checksum-less; its pinned content is
    # still hashed into lock.json and verified on every sync/build.
    lto_dynamic = [u for u in sources if "dkms-clang.patch" in u]
    sources_for_sums = [u for u in sources if u not in lto_dynamic]
    if len(sources_for_sums) != len(b2sums):
        die(f"upstream PKGBUILD source/b2sums length mismatch: {len(sources)} vs {len(b2sums)}")
    checksum_by_url = dict(zip(sources_for_sums, b2sums))
    for u in lto_dynamic:
        checksum_by_url.setdefault(u, "")

    # Separate source tarball/.asc/config/patch files.
    tarball_url = next((u for u in sources if u.endswith(".tar.gz")), None)
    if not tarball_url:
        die("no .tar.gz kernel source found in upstream source list")
    asc_url = tarball_url + ".asc"
    if asc_url not in sources:
        asc_url = next((u for u in sources if u.endswith(".tar.gz.asc")), "")
    if not asc_url:
        die("no detached .asc signature found in upstream source list")
    expected_tarball_b2sum = checksum_by_url.get(tarball_url, "")
    if not re.fullmatch(r"[0-9a-f]{128}", expected_tarball_b2sum):
        die(f"invalid upstream b2sum for kernel tarball: {expected_tarball_b2sum!r}")
    filename = tarball_url.rsplit("/", 1)[-1]
    asc_filename = filename + ".asc"
    asc_local_rel = f"upstream/source/{asc_filename}"
    asc_local = root / asc_local_rel
    log(f"fetching detached signature {asc_filename}")
    asc_bytes = fetch(asc_url, asc_local)
    asc_sha = sha256_bytes(asc_bytes)
    signing_fpr, sig_created = gpg_signature_info(asc_local)
    valid_pgpkeys = [k.upper() for k in meta["pgpkey"]]  # type: ignore[arg-type]
    if signing_fpr not in valid_pgpkeys:
        die(f"detached signature issuer {signing_fpr} not in upstream validpgpkeys {valid_pgpkeys}")

    # Validate config file against its PKGBUILD b2sum.
    cfg_checksum = checksum_by_url.get("config", "")
    config_path = up_files_dir / "config"
    if cfg_checksum and not cfg_checksum.startswith("SKIP"):
        actual = b2sum_bytes(config_path.read_bytes())
        if actual != cfg_checksum:
            die(f"upstream config b2sum mismatch: expected {cfg_checksum}, got {actual}")

    # Patches: download pinned to the recorded kernel-patches commit.
    patch_entries: list[dict] = []
    patch_names: set[str] = set()
    for url in sources:
        if ".patch" not in url or not url.endswith(".patch"):
            continue
        # Rewrite the branch component to the pinned commit for stable fetch.
        path_part = url.split("/master/", 1)[1] if "/master/" in url else url.split("/", 8)[-1]
        pinned_url = f"https://raw.githubusercontent.com/{patches_repo}/{patches_commit}/{path_part}"
        local_rel = f"upstream/patches/{path_part}"
        dest = root / local_rel
        log(f"fetching patch {path_part}")
        data = fetch(pinned_url, dest)
        sha = sha256_bytes(data)
        expected = checksum_by_url.get(url, "")
        if expected and expected != "SKIP":
            actual_b2 = b2sum_bytes(data)
            if actual_b2 != expected:
                die(f"patch b2sum mismatch for {url}: PKGBUILD has {expected}, downloaded {actual_b2}")
        base = path_part.rsplit("/", 1)[-1]
        if base in patch_names:
            die(f"duplicate patch basename in upstream source list: {base}")
        patch_names.add(base)
        patch_entries.append({
            "url": url,
            "download_url": pinned_url,
            "path": path_part,
            "local_path": local_rel,
            "basename": base,
            "sha256": sha,
            "size": len(data),
            "b2sum": checksum_by_url.get(url, ""),
        })

    if not patch_entries:
        die("upstream BORE+LTO source list has no patches")

    # Preserve any existing generated_at? Always update timestamp; fingerprint excludes it.
    lock: dict = {
        "schema": SCHEMA,
        "generated_at": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
        "upstream_repo": repo,
        "upstream_branch": branch,
        "upstream_dir": up_dir,
        "upstream_commit": upstream_commit,
        "patches_repo": patches_repo,
        "patches_branch": patches_branch,
        "patches_commit": patches_commit,
        "upstream_pkgbase": meta["pkgbase"],
        "pkgver": meta["pkgver"],
        "pkgrel": str(meta["pkgrel"]),
        "srcname": meta["srcname"],
        "patchsource": meta["patchsource"],
        "major": meta["major"],
        "minor": meta["minor"],
        "tagrel": meta["tagrel"],
        "validpgpkeys": valid_pgpkeys,
        "upstream_files": upstream_files,
        "kernel_source": {
            "url": tarball_url,
            "asc_url": asc_url,
            "filename": filename,
            "asc_filename": asc_filename,
            "asc_local_path": asc_local_rel,
            "b2sum": expected_tarball_b2sum,
            "asc_sha256": asc_sha,
            "signing_fpr": signing_fpr,
            "source_date_epoch": sig_created,
        },
        "patches": patch_entries,
        "makedepends": meta["makedep"],  # type: ignore[dict-item]
        "upstream_pkgname": meta["pkgname"],  # type: ignore[dict-item]
    }
    lock["fingerprint"] = canonical_fingerprint(lock)
    lock_path = out_dir / "lock.json"
    old_fp = None
    old_lock = None
    if lock_path.exists():
        try:
            old_lock = json.loads(lock_path.read_text())
            old_fp = old_lock.get("fingerprint")
        except Exception:
            old_fp = None
    # If nothing relevant changed, keep the existing lock file untouched so a
    # scheduled check does not churn provenance/generated_at fields.
    if old_lock and old_fp == lock["fingerprint"]:
        lock = old_lock
        verify_snapshot(root, lock)
        log(f"no relevant upstream changes (fingerprint {lock['fingerprint'][:12]})")
        print("CHANGED=false")
        print(f"FINGERPRINT={lock['fingerprint']}")
        print(f"PKGVER={lock['pkgver']}")
        print(f"PKGREL={lock['pkgrel']}")
        print(f"UPSTREAM_COMMIT={lock['upstream_commit']}")
        print(f"PATCHES_COMMIT={lock['patches_commit']}")
        return lock
    text = json.dumps(lock, indent=2, sort_keys=True) + "\n"
    if not lock_path.exists() or lock_path.read_text() != text:
        lock_path.write_text(text)
    verify_snapshot(root, lock)
    log(f"lock updated: {meta['pkgbase']} {meta['pkgver']}-{meta['pkgrel']} "
        f"(fingerprint {lock['fingerprint'][:12]})")
    print("CHANGED=true")
    print(f"FINGERPRINT={lock['fingerprint']}")
    print(f"PKGVER={meta['pkgver']}")
    print(f"PKGREL={meta['pkgrel']}")
    print(f"UPSTREAM_COMMIT={upstream_commit}")
    print(f"PATCHES_COMMIT={patches_commit}")
    return lock


def main() -> None:
    ap = argparse.ArgumentParser()
    ap.add_argument("--root", default=Path(__file__).resolve().parent.parent)
    ap.add_argument("--verify", action="store_true", help="verify existing snapshot only")
    args = ap.parse_args()
    root = Path(args.root).resolve()

    # Configuration is passed through the environment by sync-upstream.sh.
    cfg = {k: os.environ[k] for k in (
        "UPSTREAM_REPO", "UPSTREAM_BRANCH", "UPSTREAM_DIR",
        "UPSTREAM_PATCHES_REPO", "UPSTREAM_PATCHES_BRANCH",
        "UPSTREAM_VARIANT", "LTO_MODE", "LTO_SUFFIX", "GCC_SUFFIX",
        "PROCESSOR_OPT",
    ) if k in os.environ}

    if args.verify:
        lock_path = root / "upstream/lock.json"
        if not lock_path.exists():
            die("upstream/lock.json missing")
        verify_snapshot(root, json.loads(lock_path.read_text()))
        return

    sync(args, cfg)


if __name__ == "__main__":
    main()
