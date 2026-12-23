"""Sign in to one account from the phone.

The CLI's own sign-in runs under a pty in WSL. The helper picks the sign-in
link (and for Codex the device code) out of its output and sends them to the
phone; a code the person pastes on the phone goes only to the CLI's input.
Links, codes and the CLI's output are never logged or written to disk.

- Claude: `claude auth login` with that account's CLAUDE_CONFIG_DIR. The dir
  is made first (mode 0700) with `remoteControlAtStartup: true` in its
  settings, and the shared CLAUDE.md, skills, commands and agents linked in.
- Codex: `codex login --device-auth` with that account's CODEX_HOME. The home
  is made first with `sessions/` linked to the shared home, so a thread can be
  resumed from any account.

Done when the CLI exits 0 and the status check says signed in, or as soon
as the status check (run every few seconds while the link is shown) says
the account is newly signed in: the sign-in may finish without the code
coming back here (approved on the PC's own browser, or by `/login` in a
session of that account). The row then flips to Signed in by itself.
"""

from __future__ import annotations

import os
import pty
import re
import secrets
import select
import signal
import threading
import time

from . import claudecfg, usage, util
from .config import Account, Config

URL_RE = re.compile(r"https://[^\s\"'<>\x1b]+")
DEVICE_CODE_RE = re.compile(r"\b[A-Z0-9]{4}-[A-Z0-9]{4,5}\b")
TIMEOUT_S = 15 * 60
POLL_S = 5.0
SHARED_CLAUDE_ITEMS = ("CLAUDE.md", "skills", "commands", "agents", "output-styles")
NEVER_SHARE = (".credentials.json", ".claude.json", "sessions", "projects", "settings.json", "settings.local.json")


# Programs a CLI might use to open a browser. Under WSL they reach Windows
# (a browser window, or an error box on the PC's screen). The sign-in link
# belongs on the phone, so the CLI gets do-nothing stand-ins for all of them.
OPENERS = ("xdg-open", "wslview", "sensible-browser", "www-browser", "x-www-browser", "open", "gio",
           "cmd.exe", "powershell.exe", "pwsh.exe", "rundll32.exe", "explorer.exe", "wsl-open")


def no_open_env(cfg: Config, env: dict) -> dict:
    """`env` for a CLI that must never open anything on the PC: BROWSER is a
    no-op, the openers above are no-op stand-ins first on PATH, Windows
    folders are off PATH, and the WSL interop hints are removed."""
    d = os.path.join(cfg.state_dir, "no-open")
    os.makedirs(d, mode=0o700, exist_ok=True)
    for name in OPENERS:
        p = os.path.join(d, name)
        if not os.path.exists(p):
            util.atomic_write(p, "#!/bin/sh\n# cwb-accounts: the link is shown on the phone instead.\nexit 0\n", 0o700)
    path = [x for x in env.get("PATH", "/usr/bin:/bin").split(":") if x and not x.startswith("/mnt/")]
    env["PATH"] = ":".join([d] + path)
    env["BROWSER"] = os.path.join(d, "xdg-open")
    for k in ("WSL_INTEROP", "WSLENV", "DISPLAY", "WAYLAND_DISPLAY"):
        env.pop(k, None)
    return env


def prepare_claude_dir(cfg: Config, acct: Account) -> list[str]:
    """Make the config dir if needed. Returns what was done (for the log)."""
    done: list[str] = []
    if not acct.native or acct.is_default_dir:
        return done
    d = acct.config_dir
    if not os.path.isdir(d):
        os.makedirs(d, mode=0o700)
        done.append("made the config folder")
    os.chmod(d, 0o700)
    sec = cfg.section("claude")
    settings_path = os.path.join(d, "settings.json")
    settings = util.read_json(settings_path)
    if not isinstance(settings, dict):
        tmpl = util.expand(sec.get("settingsTemplate"))
        settings = util.read_json(tmpl, {}) if tmpl else {}
        if not isinstance(settings, dict):
            settings = {}
        done.append("wrote settings.json")
    if settings.get("remoteControlAtStartup") is not True:
        settings["remoteControlAtStartup"] = True
        util.atomic_write_json(settings_path, settings)
        if "wrote settings.json" not in done:
            done.append("turned on Remote Control at startup")
    if claudecfg.mark_onboarded(acct):
        done.append("marked first-run setup done")
    shared = util.expand(sec.get("sharedFrom"))
    if shared and os.path.isdir(shared) and os.path.realpath(shared) != os.path.realpath(d):
        for name in SHARED_CLAUDE_ITEMS:
            src, dst = os.path.join(shared, name), os.path.join(d, name)
            if name in NEVER_SHARE or not os.path.exists(src) or os.path.lexists(dst):
                continue
            os.symlink(src, dst)
            done.append(f"linked {name}")
    return done


def prepare_codex_home(cfg: Config, acct: Account) -> list[str]:
    done: list[str] = []
    home = acct.home
    shared = util.expand(cfg.section("codex").get("sharedHome"))
    if not home:
        return done
    if not os.path.isdir(home):
        os.makedirs(home, mode=0o700)
        done.append("made the Codex home")
    os.chmod(home, 0o700)
    if shared and os.path.realpath(shared) != os.path.realpath(home):
        for name in cfg.section("codex").get("shareNames") or ["sessions"]:
            if name in ("auth.json", "auth.json.lock", "auth.lock"):
                continue
            src, dst = os.path.join(shared, name), os.path.join(home, name)
            if name == "sessions":
                os.makedirs(src, mode=0o700, exist_ok=True)
            if os.path.exists(src) and not os.path.lexists(dst):
                os.symlink(src, dst)
                done.append(f"linked {name}")
        cfg_src, cfg_dst = os.path.join(shared, "config.toml"), os.path.join(home, "config.toml")
        if os.path.isfile(cfg_src) and not os.path.lexists(cfg_dst):
            with open(cfg_src, "rb") as f:
                data = f.read()
            util.atomic_write(cfg_dst, data.decode(errors="replace"), 0o600)
            done.append("copied config.toml")
    return done


class SignInFlow(threading.Thread):
    def __init__(self, svc, acct: Account, email: str | None = None):
        super().__init__(daemon=True, name=f"signin-{acct.id}")
        # Prefills the sign-in page with the account its usage row belongs
        # to. Only in the child's argv; never logged or sent to the phone.
        self._email = email
        self.svc = svc
        self.cfg: Config = svc.cfg
        self.acct = acct
        self.id = secrets.token_hex(6)
        self.state = "starting"
        self.url: str | None = None
        self.code: str | None = None
        self.error: str | None = None
        self.expires = util.now() + TIMEOUT_S
        self.child: int | None = None
        self.fd: int | None = None
        self.cancel_event = threading.Event()
        self._sent_code = False

    def public(self) -> dict:
        return {"signInId": self.id, "provider": self.acct.provider, "account": self.acct.id,
                "label": self.acct.label, "state": self.state, "url": self.url, "code": self.code,
                "needsInput": self.acct.provider == "claude" and self.state == "code",
                "expiresAt": util.iso(self.expires), "error": self.error}

    def _emit(self):
        self.svc.emit_signin(self)

    def send_input(self, text: str) -> bool:
        if self.fd is None or self.state not in ("code",):
            return False
        text = text.strip()
        if not text or len(text) > 2048 or any(ord(c) < 32 for c in text):
            return False
        os.write(self.fd, text.encode() + b"\r")
        return True

    def cancel(self):
        self.cancel_event.set()

    def _argv_env(self) -> tuple[list[str], dict]:
        env = no_open_env(self.cfg, os.environ.copy())
        for k in ("CLAUDE_CODE_OAUTH_TOKEN", "ANTHROPIC_API_KEY", "ANTHROPIC_AUTH_TOKEN", "OPENAI_API_KEY"):
            env.pop(k, None)
        for k, v in self.acct.env().items():
            if v is None:
                env.pop(k, None)
            else:
                env[k] = v
        env["TERM"] = env.get("TERM") or "xterm-256color"
        if self.acct.provider == "claude":
            argv = [self.cfg.bin("claude"), "auth", "login"]
            if self._email:
                argv += ["--email", self._email]
            return argv, env
        return [self.cfg.bin("codex"), "login", "--device-auth"], env

    def run(self):
        try:
            self._run()
        except Exception as e:
            self.state, self.error = "failed", f"{type(e).__name__}"
        finally:
            self._kill()
            if self.fd is not None:
                try:
                    os.close(self.fd)
                except OSError:
                    pass
                self.fd = None
            self._emit()
            self.svc.signin_finished(self)

    def _status(self) -> dict:
        return (usage.claude_auth_status(self.cfg, self.acct) if self.acct.provider == "claude"
                else usage.codex_login_status(self.cfg, self.acct))

    def _newly_signed_in(self, before: dict) -> bool:
        """Signed in now, and it is a new sign-in: it was signed out, or
        (Claude) the login's end date moved."""
        now = self._status()
        if not now.get("signedIn"):
            return False
        if not before.get("signedIn"):
            return True
        return self.acct.provider == "claude" and now.get("loginExpiresAt") not in (None, before.get("loginExpiresAt"))

    def _kill(self):
        if self.child:
            try:
                os.killpg(self.child, signal.SIGTERM)
            except (ProcessLookupError, PermissionError):
                pass
            try:
                os.waitpid(self.child, os.WNOHANG)
            except ChildProcessError:
                pass

    def _run(self):
        if self.acct.provider == "claude":
            if not self.acct.native:
                self.state, self.error = "failed", "pool-only account: sign in on the dashboard host"
                return
            steps = prepare_claude_dir(self.cfg, self.acct)
        else:
            steps = prepare_codex_home(self.cfg, self.acct)
        if steps:
            self.svc.log(f"sign-in {self.acct.label}: " + ", ".join(steps))
        self._emit()
        before = self._status()
        argv, env = self._argv_env()
        pid, fd = pty.fork()
        if pid == 0:  # child
            try:
                os.setsid()
            except OSError:
                pass
            try:
                os.execvpe(argv[0], argv, env)
            finally:
                os._exit(127)
        self.child, self.fd = pid, fd
        buf = ""
        found_url_at = None
        status = None
        next_poll = time.monotonic() + POLL_S
        while True:
            if self.cancel_event.is_set():
                self.state = "cancelled"
                return
            if util.now() > self.expires:
                self.state, self.error = "failed", "timed out after 15 minutes"
                return
            r, _, _ = select.select([fd], [], [], 0.25)
            if r:
                try:
                    chunk = os.read(fd, 4096)
                except OSError:
                    chunk = b""
                if chunk:
                    buf = (buf + util.strip_ansi(chunk.decode(errors="replace")))[-65536:]
                    if not self.url:
                        m = URL_RE.search(buf)
                        if m:
                            self.url = m.group(0).rstrip(".,)")
                            found_url_at = time.monotonic()
                    if self.acct.provider == "codex" and not self.code:
                        m = DEVICE_CODE_RE.search(buf)
                        if m:
                            self.code = m.group(0)
            done_pid, st = os.waitpid(pid, os.WNOHANG)
            if done_pid == pid:
                status = os.waitstatus_to_exitcode(st)
                self.child = None
                break
            if self._sent_code and time.monotonic() >= next_poll:
                next_poll = time.monotonic() + POLL_S
                if self._newly_signed_in(before):
                    self.state = "done"
                    self.url = self.code = None
                    return
            ready = self.url and (self.acct.provider == "claude" or self.code or
                                  (found_url_at and time.monotonic() - found_url_at > 3))
            if ready and not self._sent_code:
                self._sent_code = True
                self.state = "code"
                self._emit()
        if status != 0:
            self.state, self.error = "failed", f"sign-in did not finish (exit {status})"
            return
        check = (usage.claude_auth_status(self.cfg, self.acct) if self.acct.provider == "claude"
                 else usage.codex_login_status(self.cfg, self.acct))
        if check.get("signedIn"):
            self.state = "done"
            self.url = self.code = None
        else:
            self.state, self.error = "failed", "the CLI finished but the account is still not signed in"
