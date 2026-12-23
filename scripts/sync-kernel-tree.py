#!/usr/bin/env python3
"""Synchronize a prepared kernel source tree into the persistent build tree.

Incremental kernel updates preserve existing object files and source mtimes for
files whose content did not change. Changed files get a fresh mtime so make
rebuilds only them. Build artifacts in the destination tree are never deleted;
only source files that disappeared from the new official source/patch set are
removed.
"""

from __future__ import annotations

import argparse
import fnmatch
import hashlib
import json
import os
import re
import shutil
import sys
import tarfile
import time
from pathlib import Path


def log(msg: str) -> None:
    print(f"[kernel-ci] {msg}")


def die(msg: str) -> None:
    print(f"[kernel-ci] ERROR: {msg}", file=sys.stderr)
    sys.exit(1)


def strip_dot_slash(name: str) -> str:
    while name.startswith("./"):
        name = name[2:]
    return name


def safe_rel(name: str) -> str | None:
    name = strip_dot_slash(name)
    if not name or name.startswith("/") or name == ".." or name.startswith("../"):
        return None
    parts = Path(name).parts
    if any(p == ".." for p in parts):
        return None
    return str(Path(*parts))


def sha256(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def tar_source_paths(tarball: Path) -> set[str]:
    paths: set[str] = set()
    with tarfile.open(tarball, "r:gz") as tf:
        members = tf.getmembers()
    if not members:
        die(f"empty source archive: {tarball}")
    names = [strip_dot_slash(m.name) for m in members if strip_dot_slash(m.name) not in ("", ".", "/")]
    top = names[0].split("/", 1)[0]
    prefix = top + "/"
    for m in members:
        name = strip_dot_slash(m.name)
        if not name.startswith(prefix):
            continue
        rel = safe_rel(name[len(prefix):])
        if rel is None:
            continue
        if m.isreg() or m.issym() or m.islnk():
            paths.add(rel)
    if not paths:
        die(f"could not enumerate source files in {tarball}")
    return paths


def patch_paths(patch_dir: Path) -> set[str]:
    paths: set[str] = set()
    for patch in sorted(patch_dir.glob("*.patch")):
        text = patch.read_text(encoding="utf-8", errors="replace")
        for line in text.splitlines():
            if line.startswith("+++ b/"):
                rel = safe_rel(line[6:].split("\t")[0].strip())
                if rel:
                    paths.add(rel)
            elif line.startswith("--- a/"):
                rel = safe_rel(line[6:].split("\t")[0].strip())
                if rel:
                    paths.add(rel)
    return paths


def same_file(a: Path, b: Path) -> bool:
    try:
        sa, sb = a.stat(), b.stat()
    except OSError:
        return False
    if not (a.is_file() and b.is_file()) or a.is_symlink() or b.is_symlink():
        return False
    if sa.st_size != sb.st_size:
        return False
    return sha256(a) == sha256(b)


def copy_changed(src: Path, dst: Path, *, touch: bool = True) -> None:
    dst.parent.mkdir(parents=True, exist_ok=True)
    if dst.is_symlink() or dst.is_dir():
        if dst.is_dir():
            shutil.rmtree(dst)
        else:
            dst.unlink()
    shutil.copy2(src, dst)
    if touch:
        now = time.time()
        os.utime(dst, (now, now))


def remove_path(p: Path) -> None:
    if p.is_symlink() or p.is_file():
        p.unlink(missing_ok=True)
    elif p.is_dir():
        shutil.rmtree(p)


def main() -> None:
    ap = argparse.ArgumentParser()
    ap.add_argument("--tarball", required=True, type=Path)
    ap.add_argument("--patch-dir", required=True, type=Path)
    ap.add_argument("--from-tree", required=True, type=Path)
    ap.add_argument("--to-tree", required=True, type=Path)
    ap.add_argument("--state", required=True, type=Path)
    ap.add_argument("--init-state", action="store_true",
                    help="only record the source-path manifest (fresh build)")
    args = ap.parse_args()

    if not args.from_tree.is_dir() or not args.to_tree.is_dir():
        die("source/target tree missing")
    new_paths = tar_source_paths(args.tarball) | patch_paths(args.patch_dir)
    args.state.parent.mkdir(parents=True, exist_ok=True)
    old_state = {}
    if args.state.is_file():
        try:
            old_state = json.loads(args.state.read_text())
        except Exception:
            old_state = {}
    old_paths = set(old_state.get("paths", []))

    if args.init_state:
        state = {
            "schema": 1,
            "srcname": args.from_tree.name,
            "paths": sorted(new_paths),
            "initialized_at": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
        }
        tmp = args.state.with_name(args.state.name + ".tmp")
        tmp.write_text(json.dumps(state, indent=2, sort_keys=True) + "\n")
        os.replace(tmp, args.state)
        log(f"initialized source manifest: {len(new_paths)} files")
        return

    copied = unchanged = removed = 0
    missing_from_new = 0
    for rel in sorted(new_paths):
        src = args.from_tree / rel
        dst = args.to_tree / rel
        if src.is_symlink():
            target = os.readlink(src)
            if dst.is_symlink() and os.readlink(dst) == target:
                unchanged += 1
                continue
            dst.parent.mkdir(parents=True, exist_ok=True)
            if dst.exists() or dst.is_symlink():
                remove_path(dst)
            os.symlink(target, dst)
            copytime = time.time()
            os.utime(dst, (copytime, copytime), follow_symlinks=False)
            copied += 1
            continue
        if not src.exists():
            # Deleted by a patch/source update; remove stale source copy.
            if dst.exists() or dst.is_symlink():
                remove_path(dst)
                removed += 1
            missing_from_new += 1
            continue
        if not src.is_file():
            continue
        if same_file(src, dst):
            unchanged += 1
            continue
        copy_changed(src, dst)
        copied += 1

    # Remove source files from the previous revision that no longer exist.
    for rel in sorted(old_paths - new_paths):
        dst = args.to_tree / rel
        if dst.exists() or dst.is_symlink():
            remove_path(dst)
            removed += 1

    # Config/version markers sit beside source files and must track the new
    # prepared tree too.
    special_patterns = (".config", "version", "localversion.*")
    old_special = old_state.get("special", [])
    new_special = []
    for name in sorted(os.listdir(args.from_tree)):
        if any(fnmatch.fnmatch(name, pat) for pat in special_patterns):
            src = args.from_tree / name
            if not src.is_file():
                continue
            new_special.append(name)
            dst = args.to_tree / name
            if same_file(src, dst):
                continue
            copy_changed(src, dst)
    for name in old_special:
        if name not in new_special:
            remove_path(args.to_tree / name)

    state = {
        "schema": 1,
        "srcname": args.from_tree.name,
        "paths": sorted(new_paths),
        "special": new_special,
        "updated_at": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
    }
    tmp = args.state.with_name(args.state.name + ".tmp")
    tmp.write_text(json.dumps(state, indent=2, sort_keys=True) + "\n")
    os.replace(tmp, args.state)
    log(f"source sync complete: copied={copied} unchanged={unchanged} "
        f"removed={removed} missing={missing_from_new}")


if __name__ == "__main__":
    main()
