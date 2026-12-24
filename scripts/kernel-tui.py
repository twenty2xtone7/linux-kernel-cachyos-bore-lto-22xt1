#!/usr/bin/env python3
"""Single-file TUI for the CachyOS BORE+LTO kernel repository.

Wraps the existing scripts in this repo (sync/configure/build/validate/install/
rollback/progress) so the whole workflow is available from one terminal UI.
Uses only the Python standard library (curses); no extra TUI dependency.

Usage:
  ./scripts/kernel-tui.py            # interactive TUI
  ./scripts/kernel-tui.py --status   # one-shot status summary
  ./scripts/kernel-tui.py --help
"""

from __future__ import annotations

import curses
import json
import os
import re
import shutil
import signal
import subprocess
import sys
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
SCRIPTS = ROOT / "scripts"
BUILD_LOG = Path("/tmp/kernel-tui-build.log")
BUILD_PID = Path("/tmp/kernel-tui-build.pid")
VARS = (
    "PKG_NAME", "KERNEL_SUFFIX", "MAKE_JOBS", "MAKE_LOAD", "LTO_LINK_JOBS",
    "USE_CCACHE", "CCACHE_DIR", "LOCALMODCFG", "WORK_ROOT", "DIST_ROOT",
    "LTO_MODE", "PROCESSOR_OPT", "CUSTOM_KCFLAGS",
)


def load_config() -> dict[str, str]:
    """Read config/build.conf through shell/lib.sh so env overrides match scripts."""
    script = (
        'set -e; root="$1"; shift; source "$root/scripts/lib.sh"; load_config ""; '
        'for v in "$@"; do printf "%s=%s\\n" "$v" "${!v-}"; done'
    )
    try:
        out = subprocess.run(
            ["bash", "--noprofile", "--norc", "-c", script, "_", str(ROOT), *VARS],
            text=True, capture_output=True, timeout=15, check=True,
        ).stdout
    except Exception:
        out = ""
    cfg = {v: "" for v in VARS}
    for line in out.splitlines():
        if "=" in line:
            k, v = line.split("=", 1)
            cfg[k] = v
    # Fallbacks if lib.sh failed
    cfg.setdefault("PKG_NAME", "linux-cachyos-bolt-22xt1")
    cfg["PKG_NAME"] = cfg.get("PKG_NAME") or "linux-cachyos-bolt-22xt1"
    cfg["KERNEL_SUFFIX"] = cfg.get("KERNEL_SUFFIX") or "cachyos-bolt-22xt1"
    cfg["WORK_ROOT"] = cfg.get("WORK_ROOT") or str(Path.home() / ".cache/cachyos-kernel-ci")
    cfg["DIST_ROOT"] = cfg.get("DIST_ROOT") or str(ROOT / "dist")
    cfg["MAKE_JOBS"] = cfg.get("MAKE_JOBS") or "7"
    cfg["MAKE_LOAD"] = cfg.get("MAKE_LOAD") or "7"
    cfg["LTO_LINK_JOBS"] = cfg.get("LTO_LINK_JOBS") or "1"
    cfg["USE_CCACHE"] = cfg.get("USE_CCACHE") or "yes"
    cfg["LOCALMODCFG"] = cfg.get("LOCALMODCFG") or "yes"
    return cfg


def read_json(path: Path) -> dict:
    try:
        return json.loads(path.read_text())
    except Exception:
        return {}


def latest_dir(cfg: dict[str, str]) -> Path | None:
    latest = Path(cfg["DIST_ROOT"]) / "latest"
    try:
        if latest.exists():
            return latest.resolve()
    except OSError:
        pass
    return None


def build_running() -> tuple[bool, int | None]:
    try:
        text = BUILD_PID.read_text().strip()
        pid = int(text)
        os.kill(pid, 0)
        # Verify it is still our build script, not a recycled pid.
        cmdline = Path(f"/proc/{pid}/cmdline").read_bytes().replace(b"\0", b" ").decode(errors="replace")
        if "build.sh" not in cmdline and "update-local.sh" not in cmdline:
            return False, None
        return True, pid
    except Exception:
        return False, None


def capture(cmd: list[str], env: dict[str, str] | None = None, timeout: int = 120) -> tuple[int, str]:
    try:
        p = subprocess.run(cmd, cwd=ROOT, env=env, text=True, capture_output=True, timeout=timeout)
        out = (p.stdout or "") + (p.stderr or "")
        return p.returncode, out
    except subprocess.TimeoutExpired as exc:
        return 124, f"timeout after {timeout}s: {exc}"
    except Exception as exc:
        return 1, str(exc)


def progress_output(cfg: dict[str, str]) -> str:
    rc, out = capture([str(SCRIPTS / "build-progress.sh"), "--work-root", cfg["WORK_ROOT"]], timeout=15)
    return out.strip() if rc == 0 else out.strip() or "no build log yet"


def status_lines(cfg: dict[str, str], settings: dict[str, str]) -> list[str]:
    lock = read_json(ROOT / "upstream/lock.json")
    latest = latest_dir(cfg)
    validation = read_json(latest / "validation.json") if latest else {}
    running, pid = build_running()
    lines = [
        f"package: {cfg['PKG_NAME']}  release: {lock.get('pkgver', '?')}-{lock.get('pkgrel', '?')}-{cfg['KERNEL_SUFFIX']}",
        f"upstream: {lock.get('upstream_pkgbase', '?')} @ {str(lock.get('upstream_commit', '?'))[:10]}  lto={cfg.get('LTO_MODE', '?')}  kcf={cfg.get('CUSTOM_KCFLAGS', '')}",
        f"build settings: jobs={settings['MAKE_JOBS']} load={settings['MAKE_LOAD']} lto_jobs={settings['LTO_LINK_JOBS']} "
        f"ccache={settings['USE_CCACHE']} localmodcfg={settings['LOCALMODCFG']}",
        f"build process: {'RUNNING pid=' + str(pid) if running else 'idle'}  log={BUILD_LOG}",
        f"latest build: {latest.name if latest else 'none'}  status={validation.get('status', 'n/a')}  "
        f"release={validation.get('kernel_release', 'n/a')}",
    ]
    prog = progress_output(cfg).splitlines()
    for line in prog[:4]:
        if line.strip():
            lines.append(line.strip())
    return lines


class TUI:
    def __init__(self, stdscr, cfg: dict[str, str]):
        self.stdscr = stdscr
        self.cfg = cfg
        self.settings = {
            "MAKE_JOBS": cfg.get("MAKE_JOBS", "7"),
            "MAKE_LOAD": cfg.get("MAKE_LOAD", "7"),
            "LTO_LINK_JOBS": cfg.get("LTO_LINK_JOBS", "1"),
            "USE_CCACHE": cfg.get("USE_CCACHE", "yes"),
            "LOCALMODCFG": cfg.get("LOCALMODCFG", "yes"),
        }
        self.menu = [
            "Build: incremental (background)",
            "Build: sync upstream + incremental (background)",
            "Build: dry-run plan",
            "Build progress / live log",
            "Configure: menuconfig",
            "Configure: nconfig",
            "Configure: xconfig",
            "Check build dependencies",
            "Sync upstream snapshot only",
            "Validate latest packages",
            "Install latest build",
            "Install latest build (dry-run)",
            "Rollback: list backups",
            "Rollback: latest backup",
            "Edit config/custom.config",
            "Edit config/build.conf",
            "Edit config/overrides.config",
            "Build settings (session)",
            "Run self-test",
            "Prune old build trees",
            "Show latest package files",
            "Quit",
        ]
        self.sel = 0
        self.last_refresh = 0.0
        self.status_cache = status_lines(cfg, self.settings)
        curses.curs_set(0)
        self.stdscr.keypad(True)
        try:
            curses.start_color()
            curses.use_default_colors()
            curses.init_pair(1, curses.COLOR_CYAN, -1)
            curses.init_pair(2, curses.COLOR_BLACK, curses.COLOR_CYAN)
            curses.init_pair(3, curses.COLOR_YELLOW, -1)
        except Exception:
            pass

    # ---------- basic drawing ----------
    def addstr(self, y: int, x: int, text: str, attr: int = 0) -> None:
        h, w = self.stdscr.getmaxyx()
        if y < 0 or y >= h or x < 0 or x >= w:
            return
        s = str(text).replace("\t", " ").replace("\r", "").replace("\n", " ")
        try:
            self.stdscr.addnstr(y, x, s, max(0, w - x - 1), attr)
        except curses.error:
            pass

    def box(self, y: int, x: int, h: int, w: int, title: str = "") -> None:
        if h < 2 or w < 2:
            return
        try:
            self.stdscr.attron(curses.color_pair(1))
            self.stdscr.hline(y, x + 1, curses.ACS_HLINE, max(0, w - 2))
            self.stdscr.hline(y + h - 1, x + 1, curses.ACS_HLINE, max(0, w - 2))
            self.stdscr.vline(y + 1, x, curses.ACS_VLINE, max(0, h - 2))
            self.stdscr.vline(y + 1, x + w - 1, curses.ACS_VLINE, max(0, h - 2))
            self.stdscr.addch(y, x, curses.ACS_ULCORNER)
            self.stdscr.addch(y, x + w - 1, curses.ACS_URCORNER)
            self.stdscr.addch(y + h - 1, x, curses.ACS_LLCORNER)
            self.stdscr.addch(y + h - 1, x + w - 1, curses.ACS_LRCORNER)
            self.stdscr.attroff(curses.color_pair(1))
            if title:
                self.addstr(y, x + 2, f" {title} ", curses.color_pair(1) | curses.A_BOLD)
        except curses.error:
            pass

    def refresh_status(self) -> None:
        self.status_cache = status_lines(self.cfg, self.settings)

    def draw_main(self) -> None:
        self.stdscr.erase()
        h, w = self.stdscr.getmaxyx()
        title = f" {self.cfg['PKG_NAME']} kernel TUI "
        self.addstr(0, max(0, (w - len(title)) // 2), title, curses.A_BOLD | curses.color_pair(1))
        status_h = min(10, max(6, h // 3))
        self.box(1, 0, status_h, w, "STATUS")
        y = 2
        for line in self.status_cache[: status_h - 2]:
            self.addstr(y, 2, line[: w - 4])
            y += 1
        menu_top = 1 + status_h
        menu_h = max(3, h - menu_top - 2)
        self.box(menu_top, 0, menu_h, w, "ACTIONS")
        inner = menu_h - 2
        start = 0
        if self.sel >= inner:
            start = self.sel - inner + 1
        for i in range(inner):
            idx = start + i
            if idx >= len(self.menu):
                break
            attr = curses.A_REVERSE | curses.color_pair(2) if idx == self.sel else 0
            prefix = "> " if idx == self.sel else "  "
            self.addstr(menu_top + 1 + i, 2, f"{prefix}{self.menu[idx]}"[: w - 4], attr)
        foot = " Up/Down: select  Enter: run  r: refresh  q: quit "
        self.addstr(h - 1, 1, foot[: w - 2], curses.color_pair(3))
        self.stdscr.refresh()

    # ---------- terminal suspension for interactive commands ----------
    def suspend(self) -> None:
        curses.endwin()

    def resume(self) -> None:
        curses.def_prog_mode()
        curses.resetty()
        self.stdscr.keypad(True)
        curses.noecho()
        curses.cbreak()
        curses.curs_set(0)
        self.stdscr.refresh()

    def run_attached(self, cmd: list[str], env: dict[str, str] | None = None, wait_prompt: bool = True) -> int:
        self.suspend()
        rc = 1
        try:
            rc = subprocess.call(cmd, cwd=ROOT, env=env)
        except Exception as exc:
            print(errno_text(exc))
        finally:
            if wait_prompt:
                try:
                    input("\nPress ENTER to return to TUI...")
                except EOFError:
                    pass
            self.resume()
        return rc

    # ---------- modal pager ----------
    def modal(self, title: str, text: str) -> None:
        lines = str(text).replace("\r", "").splitlines() or ["(no output)"]
        top = 0
        while True:
            self.stdscr.erase()
            h, w = self.stdscr.getmaxyx()
            self.box(0, 0, h, w, title)
            view_h = h - 4
            view_w = max(10, w - 4)
            for row in range(view_h):
                if top + row >= len(lines):
                    break
                raw = lines[top + row]
                # simple wrap at view_w
                chunk = raw[:view_w]
                self.addstr(2 + row, 2, chunk)
            more = ""
            if top + view_h < len(lines):
                more = f" [{top + 1}-{min(len(lines), top + view_h)}/{len(lines)}]"
            self.addstr(h - 1, 1, f" Up/Down/PgUp/PgDn: scroll  q/Enter: close{more}"[: w - 2], curses.color_pair(3))
            self.stdscr.refresh()
            ch = self.stdscr.getch()
            if ch in (ord("q"), ord("Q"), 27, 10, 13):
                break
            if ch in (curses.KEY_DOWN, ord("j")):
                top = min(max(0, len(lines) - 1), top + 1)
            elif ch in (curses.KEY_UP, ord("k")):
                top = max(0, top - 1)
            elif ch == curses.KEY_NPAGE or ch == ord(" "):
                top = min(max(0, len(lines) - 1), top + view_h)
            elif ch == curses.KEY_PPAGE:
                top = max(0, top - view_h)

    def prompt(self, title: str, value: str) -> str | None:
        curses.curs_set(1)
        buf = list(value)
        try:
            while True:
                self.stdscr.erase()
                h, w = self.stdscr.getmaxyx()
                self.box(0, 0, min(h, 7), w, title)
                self.addstr(2, 2, "".join(buf)[: w - 4], curses.A_BOLD)
                self.addstr(min(h - 2, 4), 2, "Enter: accept  Esc: cancel")
                self.stdscr.refresh()
                ch = self.stdscr.getch()
                if ch in (27,):
                    return None
                if ch in (10, 13):
                    return "".join(buf).strip()
                if ch in (curses.KEY_BACKSPACE, 127, 8):
                    if buf:
                        buf.pop()
                elif 32 <= ch < 127:
                    buf.append(chr(ch))
        finally:
            curses.curs_set(0)

    def confirm(self, question: str) -> bool:
        self.stdscr.erase()
        h, w = self.stdscr.getmaxyx()
        self.box(0, 0, min(h, 7), w, "Confirm")
        self.addstr(2, 2, question[: w - 4], curses.A_BOLD)
        self.addstr(4, 2, "Press y to confirm, any other key to cancel")
        self.stdscr.refresh()
        ch = self.stdscr.getch()
        return ch in (ord("y"), ord("Y"))

    # ---------- build helpers ----------
    def env_for_build(self) -> dict[str, str]:
        env = os.environ.copy()
        env.update({
            "MAKE_JOBS": self.settings["MAKE_JOBS"],
            "MAKE_LOAD": self.settings["MAKE_LOAD"],
            "LTO_LINK_JOBS": self.settings["LTO_LINK_JOBS"],
            "USE_CCACHE": self.settings["USE_CCACHE"],
            "LOCALMODCFG": self.settings["LOCALMODCFG"],
        })
        if self.cfg.get("CCACHE_DIR"):
            env["CCACHE_DIR"] = self.cfg["CCACHE_DIR"]
        return env

    def start_build(self, sync: bool = False) -> None:
        running, pid = build_running()
        if running:
            self.modal("Build already running", f"Build is already running with pid {pid}.\nUse Build progress / live log to watch it.")
            return
        cmd = [
            str(SCRIPTS / "build.sh"),
            "--jobs", self.settings["MAKE_JOBS"],
            "--lto-jobs", self.settings["LTO_LINK_JOBS"],
            "--load", self.settings["MAKE_LOAD"],
        ]
        if sync:
            cmd.append("--sync")
        env = self.env_for_build()
        try:
            logf = open(BUILD_LOG, "w")
            proc = subprocess.Popen(
                cmd, cwd=ROOT, env=env, stdin=subprocess.DEVNULL,
                stdout=logf, stderr=subprocess.STDOUT, start_new_session=True,
            )
            logf.close()
            BUILD_PID.write_text(str(proc.pid) + "\n")
        except Exception as exc:
            self.modal("Build start failed", str(exc))
            return
        self.refresh_status()
        self.modal(
            "Build started",
            f"Background build started (pid {proc.pid}).\n"
            f"Command: {' '.join(cmd)}\n"
            f"Log: {BUILD_LOG}\n\n"
            "Use 'Build progress / live log' to watch. Build keeps running if TUI exits.",
        )

    def progress_screen(self) -> None:
        self.stdscr.timeout(200)
        try:
            while True:
                self.stdscr.erase()
                h, w = self.stdscr.getmaxyx()
                running, pid = build_running()
                title = f"BUILD PROGRESS — {'RUNNING pid=' + str(pid) if running else 'not running (last log)'}"
                self.box(0, 0, h, w, title)
                y = 1
                for line in progress_output(self.cfg).splitlines()[:5]:
                    self.addstr(y, 2, line[: w - 4])
                    y += 1
                y = max(y + 1, 8)
                self.addstr(y - 1, 2, "--- live log tail ---", curses.color_pair(3))
                tail: list[str] = []
                if BUILD_LOG.exists():
                    try:
                        tail = BUILD_LOG.read_text(errors="replace").splitlines()[-max(1, h - y - 2):]
                    except OSError:
                        pass
                for line in tail:
                    if y >= h - 1:
                        break
                    self.addstr(y, 2, line[: w - 4])
                    y += 1
                self.addstr(h - 1, 1, " q/Esc: back   (build continues in background)"[: w - 2], curses.color_pair(3))
                self.stdscr.refresh()
                try:
                    ch = self.stdscr.getch()
                except KeyboardInterrupt:
                    break
                if ch in (ord("q"), ord("Q"), 27):
                    break
                if ch == ord("r"):
                    break
                time.sleep(0.05)
        finally:
            self.stdscr.timeout(-1)

    def edit_settings(self) -> None:
        while True:
            self.stdscr.erase()
            h, w = self.stdscr.getmaxyx()
            keys = list(self.settings)
            rows = [
                f"MAKE_JOBS: {self.settings['MAKE_JOBS']}  (compile jobs, default 7)",
                f"MAKE_LOAD: {self.settings['MAKE_LOAD']}  (make load limit, default 7)",
                f"LTO_LINK_JOBS: {self.settings['LTO_LINK_JOBS']}  (ThinLTO link jobs, keep 1)",
                f"USE_CCACHE: {self.settings['USE_CCACHE']}  (yes/no)",
                f"LOCALMODCFG: {self.settings['LOCALMODCFG']}  (yes/no; uses modprobed-db or lsmod)",
            ]
            self.box(0, 0, min(h, 10), w, "BUILD SETTINGS (session only)")
            for i, row in enumerate(rows):
                self.addstr(2 + i, 2, row[: w - 4])
            self.addstr(min(h - 3, 8), 2, "1-5: edit value   Enter/q/Esc: back")
            self.stdscr.refresh()
            ch = self.stdscr.getch()
            if ch in (27, 10, 13, ord("q")):
                return
            if ch in map(ord, "12345"):
                key = keys[int(chr(ch)) - 1]
                val = self.prompt(f"{key}", self.settings[key])
                if val is not None:
                    if key in ("USE_CCACHE", "LOCALMODCFG"):
                        if val in ("yes", "no"):
                            self.settings[key] = val
                    else:
                        if re.fullmatch(r"[1-9][0-9]*", val):
                            self.settings[key] = val

    # ---------- menu dispatch ----------
    def menu_action(self, idx: int) -> None:
        label = self.menu[idx]
        if label.startswith("Build: incremental"):
            self.start_build(False)
        elif label.startswith("Build: sync"):
            self.start_build(True)
        elif label.startswith("Build: dry-run"):
            env = self.env_for_build()
            rc, out = capture([str(SCRIPTS / "build.sh"), "--dry-run", "--skip-deps"], env=env)
            self.modal("Build dry-run", out)
        elif label.startswith("Build progress"):
            self.progress_screen()
        elif label.startswith("Configure: menuconfig"):
            self.run_attached([str(SCRIPTS / "configure.sh"), "--menuconfig"], env=self.env_for_build())
        elif label.startswith("Configure: nconfig"):
            self.run_attached([str(SCRIPTS / "configure.sh"), "--nconfig"], env=self.env_for_build())
        elif label.startswith("Configure: xconfig"):
            self.run_attached([str(SCRIPTS / "configure.sh"), "--xconfig"], env=self.env_for_build())
        elif label.startswith("Check build deps"):
            rc, out = capture([str(SCRIPTS / "check-deps.sh")], env=self.env_for_build())
            self.modal("Check build dependencies", out or f"exit {rc}")
        elif label.startswith("Sync upstream"):
            self.run_attached([str(SCRIPTS / "sync-upstream.sh")], env=self.env_for_build())
            self.refresh_status()
        elif label.startswith("Validate latest"):
            latest = latest_dir(self.cfg)
            if not latest:
                self.modal("Validate", "no dist/latest build found")
                return
            meta = read_json(latest / "validation.json")
            rc, out = capture([
                str(SCRIPTS / "validate-packages.sh"), "--pkg-dir", str(latest),
                "--pkgver", str(meta.get("pkgver", "")), "--pkgrel", str(meta.get("pkgrel", "")),
            ])
            self.modal("Validate latest packages", out or f"exit {rc}")
        elif label.startswith("Install latest build (dry-run)"):
            self.run_attached([str(SCRIPTS / "install-local.sh"), "--dry-run"], env=self.env_for_build())
        elif label.startswith("Install latest build"):
            if not self.confirm("Install the latest validated kernel package set? (sudo required)"):
                return
            self.run_attached(["sudo", str(SCRIPTS / "install-local.sh")], env=self.env_for_build())
        elif label.startswith("Rollback: list"):
            rc, out = capture([str(SCRIPTS / "rollback-local.sh"), "--list"])
            self.modal("Rollback backups", out)
        elif label.startswith("Rollback: latest"):
            if not self.confirm("Rollback to the latest custom kernel backup? (sudo required)"):
                return
            self.run_attached(["sudo", str(SCRIPTS / "rollback-local.sh")], env=self.env_for_build())
        elif label.startswith("Edit config/custom.config"):
            self.edit_file(ROOT / "config/custom.config")
        elif label.startswith("Edit config/build.conf"):
            self.edit_file(ROOT / "config/build.conf")
        elif label.startswith("Edit config/overrides.config"):
            self.edit_file(ROOT / "config/overrides.config")
        elif label.startswith("Build settings"):
            self.edit_settings()
        elif label.startswith("Run self-test"):
            self.run_attached([str(SCRIPTS / "self-test.sh")], env=self.env_for_build())
        elif label.startswith("Prune old"):
            if self.confirm("Prune old temporary/legacy build trees? (keeps dist + current incremental tree)"):
                self.run_attached([str(SCRIPTS / "prune-cache.sh"), "--work-root", self.cfg["WORK_ROOT"], "--keep", "2"])
        elif label.startswith("Show latest package"):
            latest = latest_dir(self.cfg)
            if not latest:
                self.modal("Latest packages", "no dist/latest build found")
                return
            files = sorted(latest.glob("*"))
            lines = [f"dir: {latest}"] + [f"{p.name}  {p.stat().st_size} bytes" for p in files]
            self.modal("Latest package files", "\n".join(lines))
        elif label.startswith("Quit"):
            raise SystemExit(0)

    def edit_file(self, path: Path) -> None:
        if not path.exists():
            path.write_text("")
        editor = os.environ.get("EDITOR") or os.environ.get("VISUAL") or shutil.which("nano") or shutil.which("vim") or shutil.which("vi")
        if not editor:
            self.modal("Editor missing", "Set $EDITOR or install nano/vim")
            return
        rc = self.run_attached([editor, str(path)])
        if rc != 0:
            self.modal("Editor", f"{editor} exited with code {rc}")
        self.cfg = load_config()

    def run(self) -> None:
        self.stdscr.timeout(500)
        try:
            while True:
                now = time.time()
                if now - self.last_refresh > 1.0:
                    self.refresh_status()
                    self.last_refresh = now
                self.draw_main()
                ch = self.stdscr.getch()
                if ch == -1:
                    continue
                if ch in (ord("q"), ord("Q")):
                    running, _ = build_running()
                    if running and not self.confirm("A build is running. Quit TUI anyway? (build keeps running)"):
                        continue
                    break
                if ch == ord("r"):
                    self.refresh_status()
                elif ch in (curses.KEY_UP, ord("k")):
                    self.sel = (self.sel - 1) % len(self.menu)
                elif ch in (curses.KEY_DOWN, ord("j")):
                    self.sel = (self.sel + 1) % len(self.menu)
                elif ch == curses.KEY_PPAGE:
                    self.sel = max(0, self.sel - 8)
                elif ch == curses.KEY_NPAGE:
                    self.sel = min(len(self.menu) - 1, self.sel + 8)
                elif ch in (10, 13, curses.KEY_ENTER, ord(" ")):
                    try:
                        self.menu_action(self.sel)
                    except SystemExit:
                        raise
                    except Exception as exc:
                        self.modal("Action failed", str(exc))
                self.last_refresh = 0.0
        finally:
            self.stdscr.timeout(-1)


def errno_text(exc: BaseException) -> str:
    if isinstance(exc, OSError) and exc.errno:
        return f"{exc.strerror} ({exc.errno})"
    return str(exc)


def print_status() -> int:
    cfg = load_config()
    settings = {
        "MAKE_JOBS": cfg.get("MAKE_JOBS", "7"),
        "MAKE_LOAD": cfg.get("MAKE_LOAD", "7"),
        "LTO_LINK_JOBS": cfg.get("LTO_LINK_JOBS", "1"),
        "USE_CCACHE": cfg.get("USE_CCACHE", "yes"),
        "LOCALMODCFG": cfg.get("LOCALMODCFG", "yes"),
    }
    for line in status_lines(cfg, settings):
        print(line)
    return 0


def main() -> int:
    if "-h" in sys.argv or "--help" in sys.argv:
        print(__doc__)
        return 0
    if "--status" in sys.argv:
        return print_status()
    cfg = load_config()
    try:
        curses.wrapper(lambda stdscr: TUI(stdscr, cfg).run())
    except KeyboardInterrupt:
        pass
    return 0


if __name__ == "__main__":
    sys.exit(main())
