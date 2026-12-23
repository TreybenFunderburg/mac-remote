"""The local accounts config (untracked) and the helper's own state file.

Config: `~/.config/cwb-remote/accounts.json` (or --config). It holds labels,
config dirs, Codex homes and ccpool ids. Labels may be the account email (local file, shown only on paired devices). It must never hold a token
or a password. See ../accounts.example.json.

State: `<stateDir>/state.json` holds the active account per tool, when each
account was last used, and which alerts were already sent.
"""

from __future__ import annotations

import copy
import os
import re
import stat

from . import util

PROVIDERS = ("claude", "codex")
AUTO_MODES = ("ask", "auto", "off")
ID_RE = re.compile(r"^[a-z0-9][a-z0-9_-]{0,39}$")
DEFAULT_CONFIG_PATH = "~/.config/cwb-remote/accounts.json"

DEFAULTS = {
    "claude": {
        "accounts": [],
        "autoSwitch": "ask",
        "threshold": 100,
        "preArm": 95,
        "blockingWindows": ["5h", "week"],
        "exclude": [],
        "remoteControl": True,
        "sharedFrom": None,
        "settingsTemplate": None,
        # Auto-switch preference, best first (account ids). Accounts not
        # listed follow in config order. Set by dragging rows on the phone.
        "order": [],
        # The picker skips an account with less than this much room left
        # (percent). It picks the one whose week resets soonest.
        "roomFloor": 10,
        # An account id that always wins while it has room (null = none).
        "pin": None,
    },
    "codex": {
        "accounts": [],
        "sharedHome": "~/.codex",
        "autoSwitch": "ask",
        "threshold": 100,
        "preArm": 95,
        "exclude": [],
        "order": [],
        "roomFloor": 10,
        "pin": None,
    },
    "switch": {
        # How long a busy session gets to finish its turn before the switch
        # moves on to the rest. It keeps being retried after that, and moves
        # the moment it is idle, for up to busyRetryMinutes in all.
        "idleWaitMinutes": 10,
        "busyRetryMinutes": 120,
        # Before a switch: prove the target's login works ("message": one
        # tiny prompt on the cheapest model; "status": only `claude auth
        # status`). A check younger than prearmFreshMinutes is reused.
        "prearmProbe": "message",
        "prearmFreshMinutes": 30,
        "prearmTimeoutSeconds": 90,
        # Remote Control must show up in the restarted session's record
        # within this many seconds; else /remote-control is typed into it
        # once it is idle (keeper and tmux sessions only).
        "remoteControlSeconds": 45,
        # How long "Switch back" stays offered after a switch.
        "undoMinutes": 120,
        "spacingSeconds": 6,
        "exitWaitSeconds": 15,
        "verifySeconds": 30,
        "cooldownMinutes": 5,
        "limitSignalMinutes": 15,
    },
    "launcher": {
        "mode": "auto",
        "wtWindow": "cwb",
        "distro": "Ubuntu",
        "wrap": [],
        "path": None,
        # Restart a moved session in its own tab: through the tab keeper it
        # runs under, or by adopting the tab's terminal (the shell below it
        # is paused while the session runs, and resumes when it exits).
        "sameTab": True,
    },
    "bins": {
        "claude": "claude",
        "ccpool": "ccpool",
        "codex": "codex",
        "tmux": "tmux",
        "wt": "wt.exe",
    },
    "poolProfilesDir": "~/.config/claude-pool/profiles",
    "poolIdentity": "~/.config/claude-pool/identity.json",
    "codexProcessNames": ["codex"],
    "excludeSessions": [],
    # PATH for the helper and every CLI it runs. `wsl.exe -e` starts the
    # helper with a bare PATH that has no ~/.local/bin or nvm; init-config
    # records the PATH of the shell it ran in.
    "path": None,
    "pollSeconds": 60,
    "authCheckSeconds": 600,
    # Usage read on the PC (a tiny probe per signed-in Claude account) when the
    # tracker is older than this; 0 turns it off. Each probe is ~700 tokens.
    "pcUsageMinutes": 20,
    "stateDir": "~/.local/state/cwb-remote",
}



class ConfigError(Exception):
    pass


def _merge(base: dict, over: dict) -> dict:
    out = copy.deepcopy(base)
    for k, v in (over or {}).items():
        if isinstance(v, dict) and isinstance(out.get(k), dict):
            out[k] = _merge(out[k], v)
        else:
            out[k] = copy.deepcopy(v)
    return out


class Account:
    """One Claude or Codex account as configured. No email, no token."""

    def __init__(self, provider: str, index: int, raw: dict):
        self.provider = provider
        self.raw = raw
        self.id = raw["id"]
        self.label = raw.get("label") or f"{'Claude' if provider == 'claude' else 'Codex'} {index + 1}"
        # Claude
        self.config_dir = util.expand(raw.get("configDir")) if provider == "claude" else None
        self.pool_id = raw.get("poolId") if provider == "claude" else None
        # Codex
        self.home = util.expand(raw.get("home")) if provider == "codex" else None

    @property
    def native(self) -> bool:
        """A Claude account with its own config dir (full login, Remote Control)."""
        return bool(self.config_dir)

    @property
    def is_default_dir(self) -> bool:
        default = os.path.expanduser("~/.claude")
        return bool(self.config_dir) and os.path.realpath(self.config_dir) == os.path.realpath(default)

    def env(self) -> dict:
        """Environment changes that select this account (None = unset)."""
        if self.provider == "claude":
            if self.native:
                return {"CLAUDE_CONFIG_DIR": None if self.is_default_dir else self.config_dir}
            return {}
        return {"CODEX_HOME": self.home}


class Config:
    def __init__(self, data: dict, path: str | None = None):
        self.path = path
        self.data = _merge(DEFAULTS, data)
        self.validate()
        self.accounts: dict[str, list[Account]] = {
            p: [Account(p, i, a) for i, a in enumerate(self.data[p]["accounts"])] for p in PROVIDERS
        }

    # ---- access ----
    def section(self, provider: str) -> dict:
        return self.data[provider]

    def account(self, provider: str, account_id: str) -> Account | None:
        for a in self.accounts[provider]:
            if a.id == account_id:
                return a
        return None

    def bin(self, name: str) -> str:
        return self.data["bins"][name]

    @property
    def state_dir(self) -> str:
        return util.expand(self.data["stateDir"])

    @property
    def switch(self) -> dict:
        return self.data["switch"]

    @property
    def launcher(self) -> dict:
        return self.data["launcher"]

    def claude_roots(self) -> list[tuple[str, Account]]:
        """(config root, account) for every root whose sessions we can map."""
        out = []
        for a in self.accounts["claude"]:
            if a.native:
                out.append((a.config_dir, a))
            if a.pool_id:
                out.append((os.path.join(util.expand(self.data["poolProfilesDir"]), a.pool_id), a))
        return out

    # ---- validation ----
    def validate(self) -> None:
        d = self.data
        for p in PROVIDERS:
            sec = d[p]
            if sec.get("autoSwitch") not in AUTO_MODES:
                raise ConfigError(f"{p}.autoSwitch must be one of {', '.join(AUTO_MODES)}")
            for key, lo, hi in (("threshold", 50, 100), ("preArm", 50, 100)):
                v = sec.get(key)
                if not isinstance(v, (int, float)) or not lo <= v <= hi:
                    raise ConfigError(f"{p}.{key} must be a number from {lo} to {hi}")
            if sec["preArm"] > sec["threshold"]:
                raise ConfigError(f"{p}.preArm must not be above {p}.threshold")
            rf = sec.get("roomFloor", 10)
            if not isinstance(rf, (int, float)) or isinstance(rf, bool) or not 0 <= rf <= 50:
                raise ConfigError(f"{p}.roomFloor must be a number from 0 to 50")
            pin = sec.get("pin")
            if pin is not None and not (isinstance(pin, str) and ID_RE.match(pin)):
                raise ConfigError(f"{p}.pin must be an account id or null")
            order = sec.get("order") or []
            if not isinstance(order, list) or not all(isinstance(x, str) and ID_RE.match(x) for x in order):
                raise ConfigError(f"{p}.order must be a list of account ids")
            seen = set()
            for a in sec.get("accounts", []):
                if not isinstance(a, dict) or not isinstance(a.get("id"), str) or not ID_RE.match(a["id"]):
                    raise ConfigError(f"{p}: every account needs an id like 'claude-3' (lowercase, digits, - or _)")
                if a["id"] in seen:
                    raise ConfigError(f"{p}: account id {a['id']} is listed twice")
                seen.add(a["id"])
                label = a.get("label")
                if label is not None and (not isinstance(label, str) or not 0 < len(label) <= 64):
                    raise ConfigError(f"{p}.{a['id']}: label must be 1-64 characters")
                for bad in ("email", "token", "password", "accessToken", "refreshToken", "apiKey"):
                    if bad in a:
                        raise ConfigError(f"{p}.{a['id']}: '{bad}' does not belong in this file")
                if p == "claude" and not (a.get("configDir") or a.get("poolId")):
                    raise ConfigError(f"claude.{a['id']}: needs configDir, poolId or both")
                if p == "codex" and not a.get("home"):
                    raise ConfigError(f"codex.{a['id']}: needs home")
        if d["launcher"]["mode"] not in ("auto", "tmux", "wt", "exec"):
            raise ConfigError("launcher.mode must be auto, tmux, wt or exec")
        iw = d["switch"].get("idleWaitMinutes")
        if not isinstance(iw, (int, float)) or isinstance(iw, bool) or not 0 < iw <= 120:
            raise ConfigError("switch.idleWaitMinutes must be a number from 0 to 120")
        if d["switch"].get("prearmProbe") not in ("message", "status", "off"):
            raise ConfigError("switch.prearmProbe must be message, status or off")

    # ---- writing (labels and auto-switch settings only) ----
    def save(self) -> None:
        if not self.path:
            raise ConfigError("no config path to save to")
        raw = util.read_json(self.path, {}) or {}
        for p in PROVIDERS:
            raw.setdefault(p, {})
            for key in ("autoSwitch", "threshold", "preArm", "order", "roomFloor", "pin"):
                raw[p][key] = self.data[p].get(key)
            raw[p]["accounts"] = self.data[p]["accounts"]
        raw.setdefault("switch", {})
        raw["switch"]["idleWaitMinutes"] = self.data["switch"]["idleWaitMinutes"]
        util.atomic_write_json(self.path, raw)

    def ordered(self, provider: str) -> list[Account]:
        """Accounts in the person's preference order (config order for the rest)."""
        order = [x for x in (self.data[provider].get("order") or [])]
        rank = {a: i for i, a in enumerate(order)}
        accts = self.accounts[provider]
        return sorted(accts, key=lambda a: (rank.get(a.id, len(order)), accts.index(a)))


def load(path: str | None = None) -> Config:
    path = util.expand(path or os.environ.get("CWB_ACCOUNTS_CONFIG") or DEFAULT_CONFIG_PATH)
    if not os.path.exists(path):
        raise ConfigError(f"no accounts config at {path} (copy accounts.example.json there)")
    st = os.stat(path)
    if st.st_uid != os.getuid():
        raise ConfigError(f"{path} is not owned by this user")
    if st.st_mode & (stat.S_IWGRP | stat.S_IWOTH):
        raise ConfigError(f"{path} can be changed by other users; run chmod 600 on it")
    data = util.read_json(path)
    if not isinstance(data, dict):
        raise ConfigError(f"{path} is not a JSON object")
    return Config(data, path)


class State:
    """state.json under the state dir. Callers hold `lock` for read-modify-write."""

    def __init__(self, cfg: Config):
        self.cfg = cfg
        self.path = os.path.join(cfg.state_dir, "state.json")
        self.lock_path = os.path.join(cfg.state_dir, "state.lock")

    def read(self) -> dict:
        s = util.read_json(self.path, {}) or {}
        for p in PROVIDERS:
            s.setdefault(p, {})
            s[p].setdefault("lastUsed", {})
            ids = [a.id for a in self.cfg.accounts[p]]
            if s[p].get("active") not in ids:
                s[p]["active"] = ids[0] if ids else None
        s.setdefault("alerts", {})
        s.setdefault("codexAccountIds", {})
        return s

    def update(self, fn) -> dict:
        with util.FileLock(self.lock_path):
            s = self.read()
            fn(s)
            util.atomic_write_json(self.path, s)
            return s
