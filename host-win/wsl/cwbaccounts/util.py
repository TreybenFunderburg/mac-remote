"""Small helpers: time, files, locks and /proc reads."""

from __future__ import annotations

import datetime as _dt
import errno
import fcntl
import json
import os
import re
import tempfile
import time

ANSI = re.compile(r"\x1b\[[0-?]*[ -/]*[@-~]|\x1b\][^\x07\x1b]*(?:\x07|\x1b\\)|\x1b[@-Z\\-_]")


def now() -> float:
    return time.time()


def iso(ts: float | None) -> str | None:
    if ts is None:
        return None
    return _dt.datetime.fromtimestamp(ts, _dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def parse_iso(value) -> float | None:
    """ISO-8601 string, epoch seconds or epoch milliseconds -> epoch seconds."""
    if value is None or value == "":
        return None
    if isinstance(value, (int, float)):
        v = float(value)
        return v / 1000.0 if v > 1e11 else v
    if isinstance(value, str):
        s = value.strip()
        if re.fullmatch(r"\d+(\.\d+)?", s):
            return parse_iso(float(s))
        if s.endswith("Z"):
            s = s[:-1] + "+00:00"
        try:
            d = _dt.datetime.fromisoformat(s)
        except ValueError:
            return None
        if d.tzinfo is None:
            d = d.replace(tzinfo=_dt.timezone.utc)
        return d.timestamp()
    return None


def expand(path: str | None) -> str | None:
    if not path:
        return None
    return os.path.abspath(os.path.expanduser(path))


def read_json(path: str, default=None):
    try:
        with open(path, "r", encoding="utf-8") as f:
            return json.load(f)
    except (OSError, ValueError):
        return default


def atomic_write(path: str, data: str, mode: int = 0o600) -> None:
    d = os.path.dirname(path) or "."
    os.makedirs(d, mode=0o700, exist_ok=True)
    fd, tmp = tempfile.mkstemp(prefix=".tmp-", dir=d)
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as f:
            f.write(data)
            f.flush()
            os.fsync(f.fileno())
        os.chmod(tmp, mode)
        os.replace(tmp, path)
    except BaseException:
        try:
            os.unlink(tmp)
        except OSError:
            pass
        raise


def merge_update_json(path: str, fn, retries: int = 8, mode: int = 0o600) -> bool:
    """Change a JSON file that another program also writes (Claude's
    `.claude.json`), without losing its writes: read, apply `fn`, write a
    temp file, and right before the rename check that the file is still
    byte for byte what was read. If it changed, start over from the new
    contents. Our own writers also take a lock next to it. True if `fn`
    changed something and it was written."""
    lock = FileLock(path + ".cwb-lock")
    with lock:
        for _ in range(retries):
            try:
                with open(path, "rb") as f:
                    before = f.read()
                keep_mode = os.stat(path).st_mode & 0o777
            except FileNotFoundError:
                before, keep_mode = None, mode
            try:
                data = json.loads(before) if before else {}
            except ValueError:
                return False
            if not isinstance(data, dict) or not fn(data):
                return False
            d = os.path.dirname(path) or "."
            os.makedirs(d, mode=0o700, exist_ok=True)
            fd, tmp = tempfile.mkstemp(prefix=".tmp-", dir=d)
            try:
                with os.fdopen(fd, "w", encoding="utf-8") as f:
                    f.write(json.dumps(data, indent=2) + "\n")
                    f.flush()
                    os.fsync(f.fileno())
                os.chmod(tmp, keep_mode)
                try:
                    with open(path, "rb") as f:
                        now_bytes = f.read()
                except FileNotFoundError:
                    now_bytes = None
                if now_bytes != before:
                    os.unlink(tmp)
                    time.sleep(0.05)
                    continue   # someone wrote it meanwhile: re-read and apply again
                os.replace(tmp, path)
                return True
            except BaseException:
                try:
                    os.unlink(tmp)
                except OSError:
                    pass
                raise
    return False


def atomic_write_json(path: str, obj, mode: int = 0o600) -> None:
    atomic_write(path, json.dumps(obj, indent=2, sort_keys=True) + "\n", mode)


def append_line(path: str, obj) -> None:
    os.makedirs(os.path.dirname(path), mode=0o700, exist_ok=True)
    fd = os.open(path, os.O_WRONLY | os.O_APPEND | os.O_CREAT, 0o600)
    try:
        os.write(fd, (json.dumps(obj, sort_keys=True) + "\n").encode())
    finally:
        os.close(fd)


class LockBusy(Exception):
    def __init__(self, holder: str | None):
        super().__init__(f"lock held by {holder or 'another process'}")
        self.holder = holder


class FileLock:
    """Exclusive flock on a file; the holder's pid is written into it.

    The kernel drops the lock when the process dies, so a crash never leaves a
    stale lock behind.
    """

    def __init__(self, path: str):
        self.path = path
        self.fd: int | None = None

    def acquire(self, blocking: bool = False) -> "FileLock":
        os.makedirs(os.path.dirname(self.path), mode=0o700, exist_ok=True)
        fd = os.open(self.path, os.O_RDWR | os.O_CREAT, 0o600)
        try:
            fcntl.flock(fd, fcntl.LOCK_EX | (0 if blocking else fcntl.LOCK_NB))
        except OSError as e:
            holder = None
            try:
                holder = os.pread(fd, 64, 0).decode(errors="replace").strip() or None
            except OSError:
                pass
            os.close(fd)
            if e.errno in (errno.EAGAIN, errno.EACCES, errno.EWOULDBLOCK):
                raise LockBusy(holder) from None
            raise
        os.ftruncate(fd, 0)
        os.pwrite(fd, f"pid {os.getpid()}".encode(), 0)
        self.fd = fd
        return self

    def release(self) -> None:
        if self.fd is not None:
            try:
                os.ftruncate(self.fd, 0)
                fcntl.flock(self.fd, fcntl.LOCK_UN)
            finally:
                os.close(self.fd)
                self.fd = None

    def __enter__(self):
        return self.acquire(blocking=True)

    def __exit__(self, *exc):
        self.release()


# ---- /proc -------------------------------------------------------------

def proc_start(pid: int) -> str | None:
    """Field 22 of /proc/<pid>/stat (start time in clock ticks), as a string."""
    try:
        with open(f"/proc/{pid}/stat", "r") as f:
            s = f.read()
    except OSError:
        return None
    try:
        return s[s.rindex(")") + 2:].split()[19]
    except (ValueError, IndexError):
        return None


def proc_start_epoch(pid: int) -> float | None:
    """When the process started, in epoch seconds."""
    st = proc_start(pid)
    if st is None:
        return None
    try:
        with open("/proc/stat") as f:
            btime = next(int(l.split()[1]) for l in f if l.startswith("btime "))
        return btime + int(st) / os.sysconf("SC_CLK_TCK")
    except (OSError, StopIteration, ValueError):
        return None


def proc_ppid(pid: int) -> int | None:
    """Field 4 of /proc/<pid>/stat: the parent pid."""
    try:
        with open(f"/proc/{pid}/stat", "r") as f:
            s = f.read()
        return int(s[s.rindex(")") + 2:].split()[1])
    except (OSError, ValueError, IndexError):
        return None


def proc_state(pid: int) -> str | None:
    """Field 3 of /proc/<pid>/stat: R, S, D, Z (zombie), X (dead) ..."""
    try:
        with open(f"/proc/{pid}/stat", "r") as f:
            s = f.read()
        return s[s.rindex(")") + 2:].split()[0]
    except (OSError, ValueError, IndexError):
        return None


def proc_alive(pid: int, start: str | None) -> bool:
    """True while the process runs. A zombie (exited, not yet reaped by its
    parent) counts as gone: it no longer reads or writes anything."""
    if not pid or pid <= 1:
        return False
    st = proc_start(pid)
    if st is None or proc_state(pid) in ("Z", "X"):
        return False
    if start is None:
        return True
    return str(st) == str(start)


def proc_cmdline(pid: int) -> list[str]:
    try:
        with open(f"/proc/{pid}/cmdline", "rb") as f:
            raw = f.read()
    except OSError:
        return []
    return [p.decode(errors="replace") for p in raw.split(b"\0") if p]


def proc_env_keys(pid: int, keys: tuple[str, ...]) -> dict[str, str]:
    """Only the named variables from /proc/<pid>/environ. Everything else
    (which can hold tokens) is discarded without being kept or logged."""
    out: dict[str, str] = {}
    try:
        with open(f"/proc/{pid}/environ", "rb") as f:
            raw = f.read()
    except OSError:
        return out
    want = {k.encode() + b"=": k for k in keys}
    for item in raw.split(b"\0"):
        for prefix, k in want.items():
            if item.startswith(prefix):
                out[k] = item[len(prefix):].decode(errors="replace")
    return out


def proc_cwd(pid: int) -> str | None:
    try:
        return os.readlink(f"/proc/{pid}/cwd")
    except OSError:
        return None


def proc_uid(pid: int) -> int | None:
    try:
        return os.stat(f"/proc/{pid}").st_uid
    except OSError:
        return None


def own_pids() -> list[int]:
    uid = os.getuid()
    out = []
    for name in os.listdir("/proc"):
        if name.isdigit():
            pid = int(name)
            if proc_uid(pid) == uid:
                out.append(pid)
    return out


def proc_open_files(pid: int) -> list[str]:
    try:
        fds = os.listdir(f"/proc/{pid}/fd")
    except OSError:
        return []
    out = []
    for fd in fds:
        try:
            out.append(os.readlink(f"/proc/{pid}/fd/{fd}"))
        except OSError:
            pass
    return out


def pids_with_file_open(path: str) -> list[int]:
    target = os.path.realpath(path)
    me = os.getpid()
    hits = []
    for pid in own_pids():
        if pid == me:
            continue
        if target in proc_open_files(pid):
            hits.append(pid)
    return hits


def wait_until(pred, timeout: float, step: float = 0.2, stop=None) -> bool:
    end = time.monotonic() + timeout
    while True:
        if pred():
            return True
        if time.monotonic() >= end:
            return False
        if stop is not None and stop.is_set():
            return False
        time.sleep(step)


def strip_ansi(s: str) -> str:
    return ANSI.sub("", s)
