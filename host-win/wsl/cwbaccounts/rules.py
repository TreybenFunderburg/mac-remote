"""Which accounts are usable, which is best, and when the active one is maxed.

Plan section 4.2:
- Eligible: signed in (or a ready pool token), no blocking window at or over
  the threshold, nobody else using it, not excluded, at least 10 points of
  headroom.
- Best: the MOST room (100 minus the fuller of the 5-hour and weekly
  windows). Accounts within 5 points of the top count as equal; among those
  the person's drag order wins, then the soonest weekly reset (that room
  expires first), then the most recently used (warm caches).
- Has room: eligible (the phone's "has room" badge).
- Login warning: a native login that ends within 10 days.
"""

from __future__ import annotations

from dataclasses import dataclass, field

from . import util

MIN_HEADROOM = 10
NEAR_TOP = 5
LOGIN_WARN_DAYS = 10


@dataclass
class AccountView:
    id: str
    label: str
    provider: str
    kind: str                       # native | pool | codex
    signed_in: bool | None = None
    status: str = "unknown"         # ok | reauth | stale | pending | unknown
    plan: str | None = None
    windows: list = field(default_factory=list)
    checked_at: float | None = None
    others_using: int = 0
    setup_token_ready: bool = False
    excluded: bool = False
    sessions: int = 0
    limit_signal_at: float | None = None
    login_expires_at: float | None = None
    remote_control: bool = False
    wrong_account: bool = False     # the dir is signed in to another account than its usage row
    rank: int = 0                   # place in the person's auto-switch order (0 = first)
    usage_from: str | None = None   # pc | tracker | mixed (Claude); where the numbers came from
    # computed
    blocking_pct: float | None = None
    headroom: float | None = None
    maxed: bool = False
    eligible: bool = False
    reason: str | None = None
    chip: str = "free"
    resets_week: float | None = None
    back_at: float | None = None

    def public(self, active: str | None, best: str | None) -> dict:
        return {
            "id": self.id, "label": self.label, "kind": self.kind,
            "signedIn": self.signed_in, "status": self.status, "plan": self.plan,
            "windows": [{"key": w.get("key"), "label": w.get("label") or w.get("key"),
                         "pct": round(float(w.get("pct") or 0), 1), "resetsAt": w.get("resetsAt"),
                         **({"from": w["from"], "at": util.iso(w.get("at"))} if w.get("from") else {})}
                        for w in self.windows],
            "usageFrom": self.usage_from,
            "checkedAt": util.iso(self.checked_at),
            "sessions": self.sessions,
            "headroom": None if self.headroom is None else round(self.headroom, 1),
            "maxed": self.maxed, "eligible": self.eligible, "reason": self.reason,
            "chip": "active" if self.id == active else self.chip,
            "active": self.id == active, "best": self.id == best,
            "backAt": util.iso(self.back_at),
            "loginExpiresAt": util.iso(self.login_expires_at),
            "loginWarn": login_warn(self.login_expires_at),
            "remoteControl": self.remote_control,
            "hasRoom": self.eligible,
            "rank": self.rank,
        }


def login_warn(expires: float | None, now: float | None = None) -> bool:
    """True when a login ends within LOGIN_WARN_DAYS (or has ended)."""
    if expires is None:
        return False
    return expires - (now if now is not None else util.now()) <= LOGIN_WARN_DAYS * 86400


def evaluate(v: AccountView, blocking: list[str], threshold: float, limit_window_s: float) -> AccountView:
    blocking_windows = [w for w in v.windows if w.get("key") in blocking]
    pcts = [float(w.get("pct") or 0) for w in blocking_windows]
    v.blocking_pct = max(pcts) if pcts else None
    v.headroom = None if v.blocking_pct is None else 100.0 - v.blocking_pct
    for w in v.windows:
        if w.get("key") == "week":
            v.resets_week = util.parse_iso(w.get("resetsAt"))
    recent_signal = v.limit_signal_at is not None and util.now() - v.limit_signal_at < limit_window_s
    over = [w for w in blocking_windows if float(w.get("pct") or 0) >= threshold]
    v.maxed = bool(over) or recent_signal
    if over:
        resets = [util.parse_iso(w.get("resetsAt")) for w in over]
        resets = [r for r in resets if r]
        v.back_at = max(resets) if resets else None

    if v.excluded:
        v.reason, v.chip = "excluded in config", "excluded"
    elif v.wrong_account:
        v.reason, v.chip = "signed in to a different account than its usage row; sign in again", "needsSignIn"
    elif v.kind == "native" and v.signed_in is False:
        v.reason, v.chip = "needs sign-in", "needsSignIn"
    elif v.kind == "codex" and v.signed_in is False:
        v.reason, v.chip = "needs sign-in", "needsSignIn"
    elif v.kind == "pool" and v.status != "ok" and not (v.status == "stale" and v.setup_token_ready):
        v.reason, v.chip = ("needs sign-in" if v.status == "reauth" else f"usage {v.status}"), \
            ("needsSignIn" if v.status == "reauth" else "stale")
    elif v.status == "reauth":
        v.reason, v.chip = "needs sign-in on the dashboard", "needsSignIn"
    elif v.maxed:
        v.reason, v.chip = "maxed", "maxed"
    elif v.others_using:
        v.reason, v.chip = "in use by someone else", "inUse"
    elif v.headroom is not None and v.headroom < MIN_HEADROOM:
        v.reason, v.chip = f"under {MIN_HEADROOM}% left", "low"
    else:
        v.chip = "stale" if v.status == "stale" else "free"
    v.eligible = v.reason is None
    return v


def pick_best(views: list[AccountView], last_used: dict, exclude_id: str | None = None,
              skip: set | None = None) -> AccountView | None:
    """The eligible account with the most room (see the module notes).
    `skip`: ids that failed their pre-arm check a moment ago."""
    cands = [v for v in views if v.eligible and v.id != exclude_id and v.id not in (skip or ())]
    if not cands:
        return None
    known = [v for v in cands if v.headroom is not None]
    if not known:
        # No usage data at all: the person's order, then the most recently used.
        return min(cands, key=lambda v: (v.rank, -last_used.get(v.id, 0)))
    top = max(v.headroom for v in known)
    near = [v for v in known if v.headroom >= top - NEAR_TOP]
    far_future = float("inf")
    near.sort(key=lambda v: (v.rank, v.resets_week if v.resets_week else far_future,
                             -last_used.get(v.id, 0), -v.headroom))
    return near[0]


def next_back(views: list[AccountView]) -> dict | None:
    maxed = [v for v in views if v.maxed and v.back_at]
    if not maxed:
        return None
    v = min(maxed, key=lambda x: x.back_at)
    return {"account": v.id, "label": v.label, "at": util.iso(v.back_at)}
