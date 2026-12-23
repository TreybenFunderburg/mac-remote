"""Tab keeper: restart a moved session in the SAME terminal tab.

A Claude session in a Windows Terminal tab usually runs under a shell (zsh,
or a reopen script) on that tab's terminal. When the session stops, the
shell takes the terminal back. The keeper lets a new session run there
instead, so the person finds the conversation where they left it:

Adopt (the first move of a session):
  1. the mover pauses the shell under the session (SIGSTOP), so it does not
     take the terminal back;
  2. the old session stops (SIGTERM) and exits;
  3. the keeper starts, detached, opens the tab's terminal (without making
     it its controlling terminal), and runs the new session in a private
     terminal of its own that it copies to and from the tab: keys, output
     and window size;
  4. when the session ends for good, the keeper puts the tab back as it
     was and resumes the shell (SIGCONT).

Hand-off (every later move): the session now runs under the keeper. The
mover writes `<stateDir>/keepers/<keeper pid>.json` naming the next launch
script, then stops the session; the keeper sees the file when the session
exits and starts the next one in the same tab right away. `cwb-remote
launch` (new tabs from the phone) reads the same file, so sessions started
from the phone move in place too, without any keeper.

Typing: the mover may ask for one line to be typed into the session
(`<pid>.inject`, used to turn Remote Control back on when a resumed
session could not reconnect it). The keeper types only printable text.

If the tab closes, the keeper hangs up the session (as closing a tab does)
and exits. If anything fails, the shell is resumed, never left paused.
"""

from __future__ import annotations

import errno
import fcntl
import json
import os
import pty
import select
import signal
import struct
import sys
import termios
import time
import tty

from . import util

HANDOFF_FRESH_S = 300
INJECT_MAX = 200


def keepers_dir(state_dir: str) -> str:
    return os.path.join(state_dir, "keepers")


def launch_dir(state_dir: str) -> str:
    return os.path.join(state_dir, "launch")


def valid_script(state_dir: str, path: str) -> bool:
    """A launch script this helper wrote: a regular file (no symlink) in
    <stateDir>/launch, owned by us, not writable by others."""
    if not isinstance(path, str) or not path.endswith(".sh"):
        return False
    d = os.path.realpath(launch_dir(state_dir))
    if os.path.dirname(os.path.abspath(path)) != d:
        return False
    try:
        st = os.lstat(path)
    except OSError:
        return False
    import stat as _st
    return _st.S_ISREG(st.st_mode) and st.st_uid == os.getuid() and not st.st_mode & 0o022


def write_handoff(state_dir: str, keeper_pid: int, script: str, session_id: str) -> str:
    path = os.path.join(keepers_dir(state_dir), f"{keeper_pid}.json")
    util.atomic_write_json(path, {"v": 1, "script": script, "at": util.now(), "sessionId": session_id})
    return path


def take_handoff(state_dir: str, keeper_pid: int) -> str | None:
    """The next script for this keeper, if one was left (and is fresh and
    valid). The file is removed either way."""
    path = os.path.join(keepers_dir(state_dir), f"{keeper_pid}.json")
    d = util.read_json(path)
    try:
        os.unlink(path)
    except OSError:
        pass
    if not isinstance(d, dict) or not isinstance(d.get("at"), (int, float)):
        return None
    if util.now() - d["at"] > HANDOFF_FRESH_S:
        return None
    script = d.get("script")
    return script if valid_script(state_dir, script) else None


def write_inject(state_dir: str, keeper_pid: int, text: str) -> bool:
    if not text or len(text) > INJECT_MAX or any(ord(c) < 32 or ord(c) == 127 for c in text):
        return False
    util.atomic_write_json(os.path.join(keepers_dir(state_dir), f"{keeper_pid}.inject"),
                           {"text": text, "at": util.now()})
    return True


def is_keeper(argv: list[str]) -> bool:
    """A process that reads hand-off files: this keeper, or cwb-remote's
    launch (a tab the phone opened)."""
    if not argv:
        return False
    names = [os.path.basename(a) for a in argv[:3]]
    if "cwbaccounts.cli" in argv[:4] and "keep" in argv:
        return True
    if any(n in ("cwb-accounts",) for n in names) and "keep" in argv[:5]:
        return True
    for i, n in enumerate(names):
        if n == "cwb-remote" and i + 1 < len(argv) and argv[i + 1] == "launch":
            return True
    return False


def _winsize(fd: int) -> bytes | None:
    try:
        return fcntl.ioctl(fd, termios.TIOCGWINSZ, b"\0" * 8)
    except OSError:
        return None


class Keeper:
    def __init__(self, state_dir: str, tty_path: str, script: str, stop_pid: int | None = None,
                 stop_start: str | None = None, log=None):
        self.state_dir = state_dir
        self.tty_path = tty_path
        self.script = script
        self.stop_pid = stop_pid
        self.stop_start = stop_start
        self.log = log or (lambda s: None)
        self.outer: int | None = None
        self.saved = None
        self.child: int | None = None
        self.master: int | None = None
        self.hung_up = False
        self._stop = False

    # ---- lifecycle ----
    def run(self) -> int:
        signal.signal(signal.SIGHUP, signal.SIG_IGN)
        signal.signal(signal.SIGTERM, self._on_term)
        signal.signal(signal.SIGINT, signal.SIG_IGN)
        info = os.path.join(keepers_dir(self.state_dir), f"{os.getpid()}.info")
        try:
            self.outer = os.open(self.tty_path, os.O_RDWR | os.O_NOCTTY)
            if not os.isatty(self.outer):
                raise OSError(errno.ENOTTY, "not a terminal")
            try:
                self.saved = termios.tcgetattr(self.outer)
                tty.setraw(self.outer)
            except termios.error:
                self.saved = None
            util.atomic_write_json(info, {"pid": os.getpid(), "procStart": util.proc_start(os.getpid()),
                                          "tty": self.tty_path, "stopPid": self.stop_pid, "at": util.now()})
            script = self.script
            while script and not self._stop:
                rc = self._run_one(script)
                self.log(f"keeper: session exited ({rc})")
                if self.hung_up or self._stop:
                    break
                script = take_handoff(self.state_dir, os.getpid())
            return 0
        except OSError as e:
            self.log(f"keeper: {type(e).__name__}: {e}")
            return 1
        finally:
            self._finish()
            for p in (info, os.path.join(keepers_dir(self.state_dir), f"{os.getpid()}.inject")):
                try:
                    os.unlink(p)
                except OSError:
                    pass

    def _on_term(self, *_):
        self._stop = True
        if self.child:
            try:
                os.kill(self.child, signal.SIGTERM)
            except ProcessLookupError:
                pass

    def _finish(self):
        if self.outer is not None:
            if self.saved is not None and not self.hung_up:
                try:
                    termios.tcsetattr(self.outer, termios.TCSAFLUSH, self.saved)
                except termios.error:
                    pass
            try:
                os.close(self.outer)
            except OSError:
                pass
            self.outer = None
        resume_shell(self.stop_pid, self.stop_start)

    # ---- one session ----
    def _run_one(self, script: str) -> int | None:
        master, slave = pty.openpty()
        ws = _winsize(self.outer)
        if ws:
            fcntl.ioctl(slave, termios.TIOCSWINSZ, ws)
        pid = os.fork()
        if pid == 0:   # the session: its own session and controlling terminal
            try:
                os.setsid()
                fcntl.ioctl(slave, termios.TIOCSCTTY, 0)
                for fd in (0, 1, 2):
                    os.dup2(slave, fd)
                for fd in (slave, master, self.outer):
                    if fd > 2:
                        os.close(fd)
                signal.signal(signal.SIGHUP, signal.SIG_DFL)
                signal.signal(signal.SIGTERM, signal.SIG_DFL)
                signal.signal(signal.SIGINT, signal.SIG_DFL)
                os.execvp("sh", ["sh", script])
            finally:
                os._exit(127)
        os.close(slave)
        self.child, self.master = pid, master
        last_ws = ws
        inject_path = os.path.join(keepers_dir(self.state_dir), f"{os.getpid()}.inject")
        status = None
        try:
            while True:
                try:
                    r, _, _ = select.select([self.outer, master], [], [], 0.25)
                except InterruptedError:
                    r = []
                if self.outer in r:
                    try:
                        data = os.read(self.outer, 65536)
                    except OSError:
                        data = b""
                    if not data:
                        # The tab closed: hang up the session, as closing a tab does.
                        self.hung_up = True
                        _signal_group(pid, signal.SIGHUP)
                        status = _wait(pid, 5)
                        if status is None:
                            _signal_group(pid, signal.SIGKILL)
                            status = _wait(pid, 2)
                        return status
                    _write_all(master, data)
                if master in r:
                    try:
                        data = os.read(master, 65536)
                    except OSError:
                        data = b""
                    if data:
                        try:
                            _write_all(self.outer, data)
                        except OSError:
                            pass
                ws = _winsize(self.outer)
                if ws and ws != last_ws:
                    last_ws = ws
                    try:
                        fcntl.ioctl(master, termios.TIOCSWINSZ, ws)
                    except OSError:
                        pass
                if os.path.exists(inject_path):
                    d = util.read_json(inject_path)
                    try:
                        os.unlink(inject_path)
                    except OSError:
                        pass
                    text = d.get("text") if isinstance(d, dict) else None
                    if isinstance(text, str) and 0 < len(text) <= INJECT_MAX and \
                            not any(ord(c) < 32 or ord(c) == 127 for c in text):
                        _write_all(master, text.encode())
                        time.sleep(0.15)
                        _write_all(master, b"\r")
                done, st = os.waitpid(pid, os.WNOHANG)
                if done == pid:
                    status = os.waitstatus_to_exitcode(st)
                    # Last output (an exit message) before the next session.
                    while True:
                        try:
                            rr, _, _ = select.select([master], [], [], 0.05)
                            if not rr:
                                break
                            data = os.read(master, 65536)
                        except OSError:
                            break
                        if not data:
                            break
                        try:
                            _write_all(self.outer, data)
                        except OSError:
                            break
                    return status
        finally:
            try:
                os.close(master)
            except OSError:
                pass
            self.child = self.master = None


def resume_shell(pid: int | None, start: str | None) -> None:
    """SIGCONT the paused shell, if it is still the same process."""
    if pid and util.proc_alive(pid, start):
        try:
            os.kill(pid, signal.SIGCONT)
        except (ProcessLookupError, PermissionError):
            pass


def _signal_group(pid: int, sig: int) -> None:
    try:
        os.killpg(pid, sig)
    except (ProcessLookupError, PermissionError):
        try:
            os.kill(pid, sig)
        except (ProcessLookupError, PermissionError):
            pass


def _wait(pid: int, timeout: float):
    end = time.monotonic() + timeout
    while time.monotonic() < end:
        try:
            done, st = os.waitpid(pid, os.WNOHANG)
        except ChildProcessError:
            return None
        if done == pid:
            return os.waitstatus_to_exitcode(st)
        time.sleep(0.05)
    return None


def _write_all(fd: int, data: bytes) -> None:
    while data:
        try:
            n = os.write(fd, data)
        except InterruptedError:
            continue
        except BlockingIOError:
            time.sleep(0.01)
            continue
        data = data[n:]


def tty_of(pid: int) -> str | None:
    """The terminal on the process's stdin, if it is a /dev/pts device."""
    try:
        t = os.readlink(f"/proc/{pid}/fd/0")
    except OSError:
        return None
    return t if t.startswith("/dev/pts/") else None


def run_keeper(state_dir: str, tty_path: str, script: str, stop_pid: int | None, stop_start: str | None,
               log=None) -> int:
    if not tty_path.startswith("/dev/pts/") or not valid_script(state_dir, script):
        if log:
            log("keeper: refused (bad terminal or launch script)")
        resume_shell(stop_pid, stop_start)
        return 2
    return Keeper(state_dir, tty_path, script, stop_pid, stop_start, log).run()


def spawn_keeper(state_dir: str, tty_path: str, script: str, stop_pid: int | None, stop_start: str | None,
                 env: dict, config_path: str | None) -> int:
    """Start a detached keeper (its own session, no controlling terminal).
    Returns its pid."""
    import subprocess
    pkg_parent = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
    e = dict(env)
    e["PYTHONPATH"] = pkg_parent
    argv = [sys.executable, "-m", "cwbaccounts.cli"]
    if config_path:
        argv += ["--config", config_path]
    argv += ["keep", "--tty", tty_path, "--script", script]
    if stop_pid:
        argv += ["--stop-pid", str(stop_pid), "--stop-start", str(stop_start or "")]
    os.makedirs(keepers_dir(state_dir), mode=0o700, exist_ok=True)
    log = open(os.path.join(keepers_dir(state_dir), "keeper.log"), "ab")
    try:
        p = subprocess.Popen(argv, stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=log, env=e,
                             cwd="/", start_new_session=True)
    finally:
        log.close()
    return p.pid
