#!/usr/bin/env python3
"""Write a minimal persistent override config from baseline vs menuconfig .config."""

from __future__ import annotations

import argparse
import re
import sys
from pathlib import Path

LINE_RE = re.compile(r"^(CONFIG_[A-Za-z0-9_]+)=(.*)$")
UNSET_RE = re.compile(r"^# (CONFIG_[A-Za-z0-9_]+) is not set$")


def parse(path: Path) -> dict[str, str]:
    entries: dict[str, str] = {}
    for raw in path.read_text(encoding="utf-8", errors="replace").splitlines():
        m = LINE_RE.match(raw)
        if m:
            entries[m.group(1)] = raw
            continue
        m = UNSET_RE.match(raw)
        if m:
            entries[m.group(1)] = raw
    return entries


def main() -> None:
    ap = argparse.ArgumentParser()
    ap.add_argument("--baseline", required=True, type=Path)
    ap.add_argument("--config", required=True, type=Path)
    ap.add_argument("--output", required=True, type=Path)
    args = ap.parse_args()
    if not args.baseline.is_file() or not args.config.is_file():
        print("[kernel-ci] ERROR: baseline or config missing", file=sys.stderr)
        sys.exit(1)
    baseline = parse(args.baseline)
    current = parse(args.config)
    changed = [current[k] for k in sorted(current) if baseline.get(k) != current[k]]
    header = (
        "# Persistent interactive kernel configuration overrides.\n"
        "#\n"
        "# Generated/updated by ./scripts/configure.sh from the difference between the\n"
        "# baseline (official CachyOS config + config/custom.config) and the saved\n"
        "# menuconfig/nconfig result. Applied after config/custom.config and verified\n"
        "# against the final .config. Required BORE/ThinLTO settings in custom.config\n"
        "# cannot be disabled.\n"
    )
    tmp = args.output.with_name(args.output.name + ".tmp")
    tmp.write_text(header + "".join(line + "\n" for line in changed), encoding="utf-8")
    tmp.replace(args.output)
    print(f"[kernel-ci] saved {len(changed)} interactive config override(s) to {args.output}")


if __name__ == "__main__":
    main()
