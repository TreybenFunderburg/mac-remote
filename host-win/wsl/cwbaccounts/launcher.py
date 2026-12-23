"""Start a moved session again in a terminal.

Every relaunch is a small shell script in `<stateDir>/launch/` (mode 0700):
it sets PATH, selects the account (CLAUDE_CONFIG_DIR or CODEX_HOME), removes
any token variables it might have inherited, changes to the session's folder
and runs the CLI. The script holds no secret.

Where it runs:
- tmux: when the old session ran in tmux (its registry record or TMUX in its
  environment says so), the same pane: typed into the shell that is left
  after the old CLI exits, or respawned if the pane is dead, or a new window
  in that tmux server if the pane is gone.
- wt: a new Windows Terminal tab in the configured window, with the same
  title and folder. The old tab keeps its shell prompt.
- exec: detached, without a terminal (tests and headless tools only).

`plan_for` picks how, in this order (launcher.mode "auto"):
1. handoff: the session runs under a tab keeper or a phone-opened tab
   (cwb-remote launch): the next session starts in the same tab when this
   one exits (keeper.py);
2. tmux: the same pane;
3. adopt: the session runs under a shell in a Windows Terminal tab: the
   shell is paused and a keeper runs the next session in that same tab;
4. wt: a new tab in the same window (the old tab keeps its shell).
"""

from __future__ import annotations

import glob
import os
import shlex
import shutil
import subprocess
import time

from . import util
from .config import Config

TOKEN_VARS = ("CLAUDE_CODE_OAUTH_TOKEN", "ANTHROPIC_API_KEY", "ANTHROPIC_AUTH_TOKEN", "OPENAI_API_KEY",
              "CODEX_API_KEY")


SHELLS = ("sh", "bash", "zsh", "dash", "fish", "ksh")


def wt_arg(s: str) -> str:
    """wt.exe splits its whole command line on ';' (a new subcommand), even
    inside the command it runs. `\\;` is a literal semicolon."""
    return s.replace(";", "\\;")


class LaunchError(Exception):
    pass


TERM_VARS = ("TERM", "COLORTERM", "WT_SESSION", "WT_PROFILE_ID", "LANG", "LC_ALL", "TERM_PROGRAM")


class Plan:
    """How one session starts again (see the module notes)."""

    def __init__(self, mode: str, keeper_pid: int | None = None, tty: str | None = None,
                 stop_pid: int | None = None, stop_start: str | None = None, term_env: dict | None = None,
                 tmux_socket: str | None = None, tmux_pane: str | None = None):
        self.mode = mode
        self.keeper_pid = keeper_pid
        self.tty = tty
        self.stop_pid = stop_pid
        self.stop_start = stop_start
        self.term_env = term_env or {}
        self.tmux_socket = tmux_socket
        self.tmux_pane = tmux_pane

    @property
    def same_tab(self) -> bool:
        return self.mode in ("handoff", "adopt", "tmux")


def _is_shell(pid: int) -> bool:
    argv = util.proc_cmdline(pid)
    if not argv:
        return False
    return os.path.basename(argv[0]).lstrip("-") in SHELLS


def _is_tmux(pid: int | None) -> bool:
    argv = util.proc_cmdline(pid) if pid else []
    return bool(argv) and os.path.basename(argv[0]).startswith("tmux")


def plan_for(cfg: Config, pid: int, tmux_socket: str | None = None, tmux_pane: str | None = None) -> Plan:
    from . import keeper
    mode = cfg.launcher.get("mode", "auto")
    if mode != "auto":
        return Plan(mode, tmux_socket=tmux_socket, tmux_pane=tmux_pane)
    same = cfg.launcher.get("sameTab", True)
    ppid = util.proc_ppid(pid)
    if same and ppid and ppid > 1 and keeper.is_keeper(util.proc_cmdline(ppid)):
        return Plan("handoff", keeper_pid=ppid)
    if tmux_pane and shutil.which(cfg.bin("tmux")):
        return Plan("tmux", tmux_socket=tmux_socket, tmux_pane=tmux_pane)
    t = keeper.tty_of(pid)
    if same and t and ppid and ppid > 1 and keeper.tty_of(ppid) == t and _is_shell(ppid):
        if _is_tmux(util.proc_ppid(ppid)):
            # A tmux pane whose session hid TMUX from its environment: tmux
            # resumes a paused pane process at once, so no adopting there.
            # The pane's shell still knows its pane.
            env = util.proc_env_keys(ppid, ("TMUX", "TMUX_PANE"))
            if env.get("TMUX_PANE") and shutil.which(cfg.bin("tmux")):
                return Plan("tmux", tmux_socket=env.get("TMUX", "").split(",")[0] or None, tmux_pane=env["TMUX_PANE"])
        else:
            return Plan("adopt", tty=t, stop_pid=ppid, stop_start=util.proc_start(ppid),
                        term_env=util.proc_env_keys(pid, TERM_VARS))
    if shutil.which(cfg.bin("wt")):
        return Plan("wt")
    raise LaunchError("no terminal to start the session in (no keeper, tmux pane, tab shell or wt.exe)")


class LaunchSpec:
    def __init__(self, argv: list[str], env: dict, cwd: str, title: str,
                 tmux_socket: str | None = None, tmux_pane: str | None = None):
        self.argv = argv
        self.env = env
        self.cwd = cwd
        self.title = title
        self.tmux_socket = tmux_socket
        self.tmux_pane = tmux_pane


def write_script(cfg: Config, spec: LaunchSpec, keep_shell: bool) -> str:
    d = os.path.join(cfg.state_dir, "launch")
    os.makedirs(d, mode=0o700, exist_ok=True)
    # Old scripts: kept a day for debugging, then removed.
    for old in glob.glob(os.path.join(d, "*.sh")):
        try:
            if time.time() - os.stat(old).st_mtime > 86400:
                os.unlink(old)
        except OSError:
            pass
    path_value = cfg.launcher.get("path") or os.environ.get("PATH", "/usr/bin:/bin")
    lines = ["#!/bin/sh", "# Written by cwb-accounts for one relaunch. Holds no secret; safe to delete.",
             f"export PATH={shlex.quote(path_value)}",
             "unset " + " ".join(TOKEN_VARS)]
    for k, v in spec.env.items():
        lines.append(f"unset {k}" if v is None else f"export {k}={shlex.quote(v)}")
    lines.append(f"cd {shlex.quote(spec.cwd)} 2>/dev/null || cd \"$HOME\"")
    wrap = list(cfg.launcher.get("wrap") or [])
    cmd = " ".join(shlex.quote(a) for a in wrap + spec.argv)
    if keep_shell:
        lines.append(cmd)
        lines.append('exec "${SHELL:-/bin/bash}" -l')
    else:
        lines.append("exec " + cmd)
    safe = "".join(c if c.isalnum() or c in "-_" else "-" for c in spec.title)[:40] or "session"
    path = os.path.join(d, f"{time.strftime('%Y%m%d-%H%M%S')}-{safe}-{os.getpid()}.sh")
    util.atomic_write(path, "\n".join(lines) + "\n", 0o700)
    return path


def _tmux(cfg: Config, socket: str | None, *args: str) -> subprocess.CompletedProcess:
    argv = [cfg.bin("tmux")] + (["-S", socket] if socket else []) + list(args)
    return subprocess.run(argv, capture_output=True, text=True, timeout=10, stdin=subprocess.DEVNULL)


def launch(cfg: Config, spec: LaunchSpec) -> dict:
    mode = cfg.launcher.get("mode", "auto")
    if mode == "auto":
        if spec.tmux_pane and shutil.which(cfg.bin("tmux")):
            mode = "tmux"
        elif shutil.which(cfg.bin("wt")):
            mode = "wt"
        else:
            raise LaunchError("no terminal to start the session in (no tmux pane and no wt.exe)")

    if mode == "tmux":
        if not spec.tmux_pane:
            raise LaunchError("the session was not in tmux")
        r = _tmux(cfg, spec.tmux_socket, "display-message", "-p", "-t", spec.tmux_pane,
                  "#{pane_dead} #{pane_current_command}")
        if r.returncode != 0:
            script = write_script(cfg, spec, keep_shell=True)
            r2 = _tmux(cfg, spec.tmux_socket, "new-window", "-c", spec.cwd, "-n", spec.title,
                       f"sh {shlex.quote(script)}")
            if r2.returncode != 0:
                raise LaunchError("tmux new-window failed")
            return {"mode": "tmux", "where": "new window (old pane gone)"}
        dead = r.stdout.split()[:1] == ["1"]
        if dead:
            script = write_script(cfg, spec, keep_shell=True)
            r2 = _tmux(cfg, spec.tmux_socket, "respawn-pane", "-t", spec.tmux_pane, f"sh {shlex.quote(script)}")
            if r2.returncode != 0:
                raise LaunchError("tmux respawn-pane failed")
            return {"mode": "tmux", "where": "same pane (respawned)"}
        cur = (r.stdout.split()[1:2] or [""])[0]
        if os.path.basename(cur).lstrip("-") not in SHELLS:
            # Something other than a shell holds the pane now (a wrapper that
            # restarted the CLI, an editor): typing there would land in it.
            script = write_script(cfg, spec, keep_shell=True)
            r2 = _tmux(cfg, spec.tmux_socket, "new-window", "-c", spec.cwd, "-n", spec.title,
                       f"sh {shlex.quote(script)}")
            if r2.returncode != 0:
                raise LaunchError("tmux new-window failed")
            return {"mode": "tmux", "where": "new window (pane busy)"}
        script = write_script(cfg, spec, keep_shell=False)
        r2 = _tmux(cfg, spec.tmux_socket, "send-keys", "-t", spec.tmux_pane, "-l", f"sh {shlex.quote(script)}")
        r3 = _tmux(cfg, spec.tmux_socket, "send-keys", "-t", spec.tmux_pane, "Enter")
        if r2.returncode != 0 or r3.returncode != 0:
            raise LaunchError("tmux send-keys failed")
        return {"mode": "tmux", "where": "same pane"}

    if mode == "wt":
        script = write_script(cfg, spec, keep_shell=True)
        lc = cfg.launcher
        argv = [cfg.bin("wt"), "-w", wt_arg(lc.get("wtWindow") or "cwb"), "new-tab", "--title", wt_arg(spec.title),
                "--suppressApplicationTitle", "wsl.exe", "-d", wt_arg(lc.get("distro") or "Ubuntu"),
                "--cd", wt_arg(spec.cwd), "-e", "sh", wt_arg(script)]
        r = subprocess.run(argv, capture_output=True, text=True, timeout=20, stdin=subprocess.DEVNULL)
        if r.returncode != 0:
            raise LaunchError(f"wt.exe new-tab failed (exit {r.returncode})")
        return {"mode": "wt", "where": "new tab"}

    if mode == "exec":
        script = write_script(cfg, spec, keep_shell=False)
        logdir = os.path.join(cfg.state_dir, "launch")
        out = open(os.path.join(logdir, "exec.log"), "ab")
        try:
            subprocess.Popen(["sh", script], stdin=subprocess.DEVNULL, stdout=out, stderr=out,
                             start_new_session=True, cwd=spec.cwd if os.path.isdir(spec.cwd) else None)
        finally:
            out.close()
        return {"mode": "exec", "where": "detached"}

    raise LaunchError(f"unknown launcher mode {mode}")
