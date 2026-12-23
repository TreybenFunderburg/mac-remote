#!/usr/bin/env python3
"""cwbr_watchdog: the Mac's watch on the PC (CWB Remote, away-ready).

Python 3.9+, standard library only, plus the system `curl` (HTTP/2, for APNs)
and `ping`. Contract: host-win/README-away.md, "Wake and recover".

Every minute it pings the PC's Tailscale address (ICMP) and connects to the
host's port:
  up        the host accepts a connection
  hostDown  the PC answers ping, the host does not
  down      nothing answers
After 3 down minutes it pushes "PC offline" and from then on sends a
Wake-on-LAN magic packet every minute. When the PC answers again it pushes
"PC back". After 5 hostDown minutes it pushes "the remote host is not
answering".

It also serves POST /v1/status and POST /v1/wake on its Tailscale address,
port 7789, authenticated with HMAC-SHA256(wakeKey, ...) (see Auth).

Input: ~/.cwb-remote/sync.json (mode 600, written by the PC's WSL helper):
device tokens, the APNs key, the PC's addresses, wakeKey, alert settings.
State: ~/.cwb-remote/watchdog-state.json. Log: ~/.cwb-remote/watchdog.log
(rolled at 2 MB). The log never holds tokens, keys or addresses.

Usage:
  cwbr_watchdog.py run             the launchd agent: loop forever
  cwbr_watchdog.py --once          one check; prints the state as JSON
  cwbr_watchdog.py --selftest-sign sign and verify with a throwaway key
"""

import base64
import datetime
import hashlib
import hmac
import json
import os
import re
import secrets
import socket
import subprocess
import sys
import tempfile
import threading
import time

VERSION = 1
HOME = os.path.expanduser("~")
BASE = os.path.join(HOME, ".cwb-remote")
SYNC_PATH = os.path.join(BASE, "sync.json")
STATE_PATH = os.path.join(BASE, "watchdog-state.json")
LOG_PATH = os.path.join(BASE, "watchdog.log")
LOG_MAX = 2 * 1024 * 1024
HTTP_PORT = 7789
INTERVAL = 60
OFFLINE_AFTER = 3      # consecutive down checks before "PC offline"
HOSTDOWN_AFTER = 5     # consecutive hostDown checks before the host push
TS_WINDOW = 120        # seconds a wake/status request's ts may be off
MAX_BODY = 1024
JWT_REUSE = 50 * 60


# ------------------------------------------------------------------ log

class Log:
    """Plain lines with a timestamp. Callers never pass tokens, keys or addresses."""

    def __init__(self, path=LOG_PATH, max_bytes=LOG_MAX, echo=False):
        self.path, self.max_bytes, self.echo = path, max_bytes, echo
        self.lock = threading.Lock()

    def __call__(self, msg):
        line = time.strftime("%Y-%m-%d %H:%M:%S ") + msg
        with self.lock:
            if self.echo:
                print(line, file=sys.stderr)
            if not self.path:
                return
            try:
                os.makedirs(os.path.dirname(self.path), exist_ok=True)
                if os.path.exists(self.path) and os.path.getsize(self.path) > self.max_bytes:
                    os.replace(self.path, self.path[:-4] + ".1.log")
                with open(self.path, "a") as f:
                    f.write(line + "\n")
            except OSError:
                pass


# ------------------------------------------------------------------ P-256 ECDSA (ES256)

P = 0xFFFFFFFF00000001000000000000000000000000FFFFFFFFFFFFFFFFFFFFFFFF
A = P - 3
B = 0x5AC635D8AA3A93E7B3EBBD55769886BC651D06B0CC53B0F63BCE3C3E27D2604B
N = 0xFFFFFFFF00000000FFFFFFFFFFFFFFFFBCE6FAADA7179E84F3B9CAC2FC632551
G = (0x6B17D1F2E12C4247F8BCE6E563A440F277037D812DEB33A0F4A13945D898C296,
     0x4FE342E2FE1A7F9B8EE7EB4A7C0F9E162BCE33576B315ECECBB6406837BF51F5)


def _inv(x, m):
    return pow(x, m - 2, m)


def _add(p1, p2):
    """Affine points; None is infinity."""
    if p1 is None:
        return p2
    if p2 is None:
        return p1
    (x1, y1), (x2, y2) = p1, p2
    if x1 == x2:
        if (y1 + y2) % P == 0:
            return None
        lam = (3 * x1 * x1 + A) * _inv(2 * y1, P) % P
    else:
        lam = (y2 - y1) * _inv((x2 - x1) % P, P) % P
    x3 = (lam * lam - x1 - x2) % P
    return (x3, (lam * (x1 - x3) - y1) % P)


def _mul(k, point):
    # Jacobian coordinates would be faster; one JWT per 50 minutes needs none of that.
    result, addend = None, point
    while k:
        if k & 1:
            result = _add(result, addend)
        addend = _add(addend, addend)
        k >>= 1
    return result


def public_key(d):
    return _mul(d, G)


def _bits2int(b):
    return int.from_bytes(b, "big")  # SHA-256 and P-256 are both 256 bits


def _rfc6979_k(d, h1):
    """Deterministic nonce (RFC 6979 3.2) with HMAC-SHA256."""
    x = d.to_bytes(32, "big")
    h = (_bits2int(h1) % N).to_bytes(32, "big")
    v, k = b"\x01" * 32, b"\x00" * 32
    k = hmac.new(k, v + b"\x00" + x + h, hashlib.sha256).digest()
    v = hmac.new(k, v, hashlib.sha256).digest()
    k = hmac.new(k, v + b"\x01" + x + h, hashlib.sha256).digest()
    v = hmac.new(k, v, hashlib.sha256).digest()
    while True:
        v = hmac.new(k, v, hashlib.sha256).digest()
        cand = _bits2int(v)
        if 1 <= cand < N:
            return cand
        k = hmac.new(k, v + b"\x00", hashlib.sha256).digest()
        v = hmac.new(k, v, hashlib.sha256).digest()


def sign(d, message):
    """ES256 signature of message: r || s, 64 bytes (JWS form)."""
    h1 = hashlib.sha256(message).digest()
    e = _bits2int(h1) % N
    k = _rfc6979_k(d, h1)
    while True:
        r = _mul(k, G)[0] % N
        s = _inv(k, N) * (e + r * d) % N
        if r and s:
            return r.to_bytes(32, "big") + s.to_bytes(32, "big")
        k = (k + 1) % N or 1


def verify(pub, message, sig):
    if len(sig) != 64:
        return False
    r, s = int.from_bytes(sig[:32], "big"), int.from_bytes(sig[32:], "big")
    if not (1 <= r < N and 1 <= s < N):
        return False
    e = _bits2int(hashlib.sha256(message).digest()) % N
    w = _inv(s, N)
    pt = _add(_mul(e * w % N, G), _mul(r * w % N, pub))
    return pt is not None and pt[0] % N == r


# ------------------------------------------------------------------ PKCS#8 (.p8)

def _der(buf, i):
    """(tag, value bytes, next index) of the DER element at i."""
    tag = buf[i]
    ln = buf[i + 1]
    i += 2
    if ln & 0x80:
        n = ln & 0x7F
        if n == 0 or n > 3:
            raise ValueError("bad DER length")
        ln = int.from_bytes(buf[i:i + n], "big")
        i += n
    if i + ln > len(buf):
        raise ValueError("truncated DER")
    return tag, buf[i:i + ln], i + ln


def _der_children(value):
    out, i = [], 0
    while i < len(value):
        tag, v, i = _der(value, i)
        out.append((tag, v))
    return out


EC_OID = bytes.fromhex("2a8648ce3d0201")        # 1.2.840.10045.2.1 ecPublicKey
P256_OID = bytes.fromhex("2a8648ce3d030107")    # 1.2.840.10045.3.1.7 prime256v1


def load_p8(pem):
    """The private scalar d of an Apple .p8 (PKCS#8 PEM, EC P-256)."""
    text = pem.decode() if isinstance(pem, bytes) else pem
    m = re.search(r"-----BEGIN PRIVATE KEY-----(.*?)-----END PRIVATE KEY-----", text, re.S)
    if not m:
        raise ValueError("not a PKCS#8 PEM private key")
    der = base64.b64decode("".join(m.group(1).split()))
    tag, outer, _ = _der(der, 0)
    if tag != 0x30:
        raise ValueError("bad PKCS#8")
    parts = _der_children(outer)
    if len(parts) < 3 or parts[1][0] != 0x30 or parts[2][0] != 0x04:
        raise ValueError("bad PKCS#8 layout")
    algo = _der_children(parts[1][1])
    if len(algo) < 2 or algo[0][1] != EC_OID or algo[1][1] != P256_OID:
        raise ValueError("not an EC P-256 key")
    tag, ecpk, _ = _der(parts[2][1], 0)
    if tag != 0x30:
        raise ValueError("bad ECPrivateKey")
    inner = _der_children(ecpk)
    if len(inner) < 2 or inner[1][0] != 0x04:
        raise ValueError("bad ECPrivateKey")
    d = int.from_bytes(inner[1][1], "big")
    if not 1 <= d < N:
        raise ValueError("bad private scalar")
    return d


def b64url(b):
    return base64.urlsafe_b64encode(b).rstrip(b"=").decode()


def make_jwt(d, key_id, team_id, iat):
    header = b64url(json.dumps({"alg": "ES256", "kid": key_id}, separators=(",", ":")).encode())
    claims = b64url(json.dumps({"iss": team_id, "iat": int(iat)}, separators=(",", ":")).encode())
    signing_input = (header + "." + claims).encode()
    return header + "." + claims + "." + b64url(sign(d, signing_input))


# ------------------------------------------------------------------ APNs

def curl_transport(url, headers, body, timeout=20):
    """POST over HTTP/2 with the system curl. Headers go through a 0600 file,
    never the command line (other users can read argv). (status, text)."""
    fd, hpath = tempfile.mkstemp(prefix="cwbr-h-")
    try:
        with os.fdopen(fd, "w") as f:
            for k, v in headers.items():
                f.write(f"{k}: {v}\n")
        cmd = ["curl", "--http2", "-s", "-S", "--max-time", str(timeout), "-X", "POST",
               "-H", "@" + hpath, "--data-binary", "@-", "-o", "-", "-w", "\n%{http_code}", url]
        r = subprocess.run(cmd, input=body, capture_output=True, timeout=timeout + 10)
        out = r.stdout.decode("utf-8", "replace")
        text, _, code = out.rpartition("\n")
        try:
            return int(code), text
        except ValueError:
            return 0, "curl failed (exit %d)" % r.returncode
    except (OSError, subprocess.SubprocessError) as e:
        return 0, type(e).__name__
    finally:
        try:
            os.unlink(hpath)
        except OSError:
            pass


class Apns:
    HOSTS = {"production": "https://api.push.apple.com", "sandbox": "https://api.sandbox.push.apple.com"}

    def __init__(self, transport=curl_transport, clock=time.time, log=lambda m: None):
        self.transport, self.clock, self.log = transport, clock, log
        self._jwt = None   # (key fingerprint, iat, token)

    def token(self, p8, key_id, team_id):
        fp = hashlib.sha256((p8 + key_id + team_id).encode()).hexdigest()
        now = self.clock()
        if self._jwt and self._jwt[0] == fp and now - self._jwt[1] < JWT_REUSE:
            return self._jwt[2]
        tok = make_jwt(load_p8(p8), key_id, team_id, now)
        self._jwt = (fp, now, tok)
        return tok

    def send(self, apns, team_id, device, payload, collapse=None, push_type="alert", priority=10):
        """'ok', 'gone' (drop this token), or 'error'."""
        env = device.get("env") if device.get("env") in self.HOSTS else "production"
        url = "%s/3/device/%s" % (self.HOSTS[env], device["token"])
        headers = {
            "authorization": "bearer " + self.token(apns["p8"], apns["keyId"], team_id),
            "apns-topic": device["topic"],
            "apns-push-type": push_type,
            "apns-priority": str(priority),
            "content-type": "application/json",
        }
        if collapse:
            headers["apns-collapse-id"] = collapse[:64]
        body = json.dumps(payload, separators=(",", ":")).encode()
        status, text = self.transport(url, headers, body)
        if status == 200:
            return "ok"
        reason = ""
        try:
            reason = json.loads(text).get("reason", "")
        except (ValueError, AttributeError):
            pass
        if status == 403 and reason in ("ExpiredProviderToken", "InvalidProviderToken"):
            self._jwt = None
        self.log("apns: %s %s" % (status, reason or "no reason"))
        if status == 410 or reason in ("BadDeviceToken", "Unregistered", "DeviceTokenNotForTopic"):
            return "gone"
        return "error"


# ------------------------------------------------------------------ settings

DEFAULT_SETTINGS = {"quietHours": {"on": False, "start": "22:00", "end": "07:00"},
                    "urgentInQuiet": True, "kinds": {}, "tz": None}


def _minutes(hhmm):
    m = re.match(r"^(\d{1,2}):(\d{2})$", str(hhmm or ""))
    if not m or int(m.group(1)) > 23 or int(m.group(2)) > 59:
        return None
    return int(m.group(1)) * 60 + int(m.group(2))


def local_minutes(now, tz):
    try:
        from zoneinfo import ZoneInfo
        dt = datetime.datetime.fromtimestamp(now, ZoneInfo(tz)) if tz else datetime.datetime.fromtimestamp(now)
    except Exception:
        dt = datetime.datetime.fromtimestamp(now)
    return dt.hour * 60 + dt.minute


def in_quiet(settings, now):
    q = (settings or {}).get("quietHours") or {}
    if not q.get("on"):
        return False
    s, e = _minutes(q.get("start")), _minutes(q.get("end"))
    if s is None or e is None or s == e:
        return False
    t = local_minutes(now, (settings or {}).get("tz"))
    return s <= t < e if s < e else (t >= s or t < e)


def kind_on(settings, kind):
    return ((settings or {}).get("kinds") or {}).get(kind, True) is not False


def build_payload(kind, title, body, settings, now, urgent):
    """APNs payload per the contract (category cwbr.info, cwbr.kind)."""
    level = "time-sensitive" if urgent else "active"
    sound = True
    if in_quiet(settings, now) and not (urgent and (settings or {}).get("urgentInQuiet", True)):
        level, sound = "passive", False
    aps = {"alert": {"title": title, "body": body}, "category": "cwbr.info",
           "thread-id": "cwbr.pc", "interruption-level": level}
    if sound:
        aps["sound"] = "default"
    return {"aps": aps, "cwbr": {"kind": kind}}


# ------------------------------------------------------------------ probes

def icmp_ping(ip, timeout=2):
    if sys.platform == "darwin":
        cmd = ["/sbin/ping", "-c", "1", "-t", str(timeout), ip]
    else:
        cmd = ["ping", "-c", "1", "-W", str(timeout), ip]
    try:
        return subprocess.run(cmd, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                              timeout=timeout + 3).returncode == 0
    except (OSError, subprocess.SubprocessError):
        return False


def tcp_probe(ip, port, timeout=3):
    try:
        with socket.create_connection((ip, port), timeout=timeout):
            return True
    except OSError:
        return False


def magic_packet(mac):
    hexs = re.sub(r"[^0-9A-Fa-f]", "", mac or "")
    if len(hexs) != 12:
        raise ValueError("bad MAC address")
    return b"\xff" * 6 + bytes.fromhex(hexs) * 16


def udp_broadcast(packet, targets):
    sent = 0
    s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    try:
        s.setsockopt(socket.SOL_SOCKET, socket.SO_BROADCAST, 1)
        for t in targets:
            try:
                s.sendto(packet, (t, 9))
                sent += 1
            except OSError:
                pass
    finally:
        s.close()
    return sent


def tailscale_ip(ifconfig_text=None):
    """The first 100.64.0.0/10 address in `ifconfig` output."""
    if ifconfig_text is None:
        try:
            ifconfig_text = subprocess.run(["/sbin/ifconfig"], capture_output=True, text=True, timeout=10).stdout
        except (OSError, subprocess.SubprocessError):
            return None
    for m in re.finditer(r"inet (100\.(\d+)\.\d+\.\d+)", ifconfig_text):
        if 64 <= int(m.group(2)) <= 127:
            return m.group(1)
    return None


# ------------------------------------------------------------------ sync and state

def load_json(path):
    try:
        with open(path) as f:
            v = json.load(f)
        return v if isinstance(v, dict) else None
    except (OSError, ValueError):
        return None


def save_json(path, obj, mode=0o600):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    tmp = path + ".tmp"
    fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, mode)
    with os.fdopen(fd, "w") as f:
        json.dump(obj, f, separators=(",", ":"))
    os.replace(tmp, path)


def token_tag(token):
    return hashlib.sha256(token.encode()).hexdigest()[:16]


class Watchdog:
    def __init__(self, sync=lambda: load_json(SYNC_PATH), clock=time.time, ping=icmp_ping,
                 tcp=tcp_probe, apns=None, udp=udp_broadcast, state_path=STATE_PATH, log=None):
        self.sync_fn, self.clock, self.ping, self.tcp, self.udp = sync, clock, ping, tcp, udp
        self.log = log or (lambda m: None)
        self.apns = apns or Apns(clock=clock, log=self.log)
        self.state_path = state_path
        self.lock = threading.Lock()
        st = (load_json(state_path) if state_path else None) or {}
        self.state = {
            "pc": "unknown", "since": None, "lastUp": st.get("lastUp"), "lastWakeAt": st.get("lastWakeAt"),
            "checkedAt": None, "downCount": 0, "hostDownCount": 0,
            "offlineNotified": bool(st.get("offlineNotified")), "hostDownNotified": bool(st.get("hostDownNotified")),
            "dropped": list(st.get("dropped") or [])[-200:],
        }
        if st.get("pc") in ("up", "hostDown", "down"):
            self.state["pc"], self.state["since"] = st["pc"], st.get("since")
        self.sync = None

    # -- pushes

    def push(self, kind, title, body, urgent, collapse="pc"):
        sync = self.sync or {}
        apns, team = sync.get("apns"), sync.get("teamId")
        settings = sync.get("settings") or DEFAULT_SETTINGS
        if not kind_on(settings, "pc"):
            self.log("push %s skipped: kind pc is off" % kind)
            return 0
        if not (isinstance(apns, dict) and apns.get("p8") and apns.get("keyId") and team):
            self.log("push %s skipped: no APNs key in sync.json" % kind)
            return 0
        payload = build_payload(kind, title, body, settings, self.clock(), urgent)
        sent = 0
        for i, dev in enumerate(sync.get("devices") or []):
            if not (isinstance(dev, dict) and isinstance(dev.get("token"), str) and dev.get("topic")):
                continue
            tag = token_tag(dev["token"])
            if tag in self.state["dropped"]:
                continue
            try:
                r = self.apns.send(apns, team, dev, payload, collapse=collapse)
            except (ValueError, KeyError) as e:
                self.log("push %s failed: %s" % (kind, type(e).__name__))
                return sent
            if r == "ok":
                sent += 1
            elif r == "gone":
                self.state["dropped"].append(tag)
                self.log("push %s: device %d is gone; dropped" % (kind, i + 1))
        self.log("push %s: sent to %d device(s)" % (kind, sent))
        return sent

    # -- checks

    def wake(self, why="watchdog"):
        pc = (self.sync or {}).get("pc") or {}
        try:
            pkt = magic_packet(pc.get("wolMac"))
        except ValueError:
            self.log("wake (%s) skipped: no wake address in sync.json" % why)
            return False
        targets = [t for t in (pc.get("broadcast"), "255.255.255.255") if isinstance(t, str) and t]
        n = self.udp(pkt, targets)
        self.state["lastWakeAt"] = int(self.clock())
        self.log("wake (%s): magic packet sent to %d broadcast address(es)" % (why, n))
        return n > 0

    def tick(self):
        with self.lock:
            self.sync = self.sync_fn() or {}
            pc = self.sync.get("pc") or {}
            ip, port = pc.get("tailscaleIp"), pc.get("hostPort") or 7788
            now = int(self.clock())
            st = self.state
            st["checkedAt"] = now
            if not ip:
                self._set("unknown", now)
                self._save()
                return st["pc"]
            pinged = self.ping(ip)
            # Windows may drop ICMP while the host still answers: TCP alone means up.
            hosted = self.tcp(ip, port)
            if hosted:
                new = "up"
            elif pinged:
                new = "hostDown"
            else:
                new = "down"
            self._set(new, now)
            if new == "up":
                st["lastUp"] = now
                st["downCount"] = st["hostDownCount"] = 0
                if st["offlineNotified"]:
                    self.push("pcBack", "PC back", "Your PC is back online.", False)
                elif st["hostDownNotified"]:
                    self.push("pcBack", "PC back", "The remote host is answering again.", False)
                st["offlineNotified"] = st["hostDownNotified"] = False
            elif new == "hostDown":
                st["downCount"] = 0
                st["hostDownCount"] += 1
                if st["offlineNotified"]:
                    self.push("pcBack", "PC back", "Your PC answers again; the remote host is still starting.", False)
                    st["offlineNotified"] = False
                if st["hostDownCount"] >= HOSTDOWN_AFTER and not st["hostDownNotified"]:
                    self.push("hostDown", "PC is on, host not answering",
                              "The PC answers, but the remote host has not for 5 minutes. Restart it from the Power page.", True)
                    st["hostDownNotified"] = True
            else:
                st["hostDownCount"] = 0
                st["downCount"] += 1
                if st["downCount"] >= OFFLINE_AFTER:
                    if not st["offlineNotified"]:
                        self.push("pcOffline", "PC offline",
                                  "Your PC has not answered for 3 minutes. Sending Wake-on-LAN every minute.", True)
                        st["offlineNotified"] = True
                    self.wake("down")
            self._save()
            return new

    def _set(self, new, now):
        if self.state["pc"] != new:
            self.log("pc: %s -> %s" % (self.state["pc"], new))
            self.state["pc"], self.state["since"] = new, now

    def _save(self):
        if self.state_path:
            try:
                save_json(self.state_path, self.state, 0o644)
            except OSError:
                pass

    def public_state(self):
        st = self.state
        return {"pc": st["pc"], "since": st["since"], "lastUp": st["lastUp"],
                "lastWakeAt": st["lastWakeAt"], "checkedAt": st["checkedAt"]}


# ------------------------------------------------------------------ wake endpoint

NONCE_RE = re.compile(r"^[0-9a-fA-F]{32}$")


class Auth:
    """HMAC-SHA256(wakeKey, "cwb-wake-v1" 0x00 op 0x00 ts 0x00 nonce), ts within
    120 s, each nonce once."""

    def __init__(self, key_fn, clock=time.time):
        self.key_fn, self.clock = key_fn, clock
        self.seen = {}
        self.lock = threading.Lock()

    @staticmethod
    def message(op, ts, nonce):
        return b"cwb-wake-v1\x00" + op.encode() + b"\x00" + str(ts).encode() + b"\x00" + nonce.encode()

    def check(self, req, op):
        """None if good, else a short reason (never echoing the request)."""
        key = self.key_fn()
        if not key:
            return "no wake key yet"
        if not isinstance(req, dict) or req.get("op") != op:
            return "bad request"
        ts, nonce, mac = req.get("ts"), req.get("nonce"), req.get("mac")
        if not isinstance(ts, int) or isinstance(ts, bool) or not isinstance(nonce, str) or not NONCE_RE.match(nonce) \
                or not isinstance(mac, str) or len(mac) != 64:
            return "bad request"
        now = self.clock()
        if abs(now - ts) > TS_WINDOW:
            return "stale"
        want = hmac.new(key, self.message(op, ts, nonce), hashlib.sha256).hexdigest()
        if not hmac.compare_digest(want, mac.lower()):
            return "bad auth"
        with self.lock:
            for n, t in list(self.seen.items()):
                if now - t > 2 * TS_WINDOW:
                    del self.seen[n]
            if len(self.seen) > 10000:
                return "busy"
            n = nonce.lower()
            if n in self.seen:
                return "replay"
            self.seen[n] = now
        return None


def handle_request(dog, auth, path, body):
    """(http status, response object) for one POST."""
    ops = {"/v1/status": "status", "/v1/wake": "wake"}
    op = ops.get(path)
    if op is None:
        return 404, {"error": "not found"}
    if len(body) > MAX_BODY:
        return 413, {"error": "too large"}
    try:
        req = json.loads(body.decode("utf-8"))
    except (ValueError, UnicodeDecodeError):
        return 400, {"error": "bad json"}
    why = auth.check(req, op)
    if why == "no wake key yet":
        return 503, {"error": why}
    if why:
        return (400 if why == "bad request" else 401), {"error": "bad auth" if why != "bad request" else why}
    if op == "wake":
        with dog.lock:
            if dog.sync is None:
                dog.sync = dog.sync_fn() or {}
            sent = dog.wake("phone")
            dog._save()
            return 200, {"sent": sent, "pc": dog.state["pc"]}
    with dog.lock:
        return 200, dog.public_state()


def wake_key_fn(dog):
    def key():
        sync = dog.sync if dog.sync is not None else (dog.sync_fn() or {})
        k = (sync or {}).get("wakeKey")
        try:
            return bytes.fromhex(k) if isinstance(k, str) and len(k) >= 32 else None
        except ValueError:
            return None
    return key


def serve_http(dog, auth, ip, port=HTTP_PORT, log=lambda m: None):
    from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

    class Handler(BaseHTTPRequestHandler):
        server_version = "cwbr-watchdog"
        sys_version = ""

        def do_POST(self):
            try:
                n = int(self.headers.get("Content-Length") or 0)
            except ValueError:
                n = -1
            if n < 0 or n > MAX_BODY:
                return self._send(413, {"error": "too large"})
            status, obj = handle_request(dog, auth, self.path, self.rfile.read(n))
            if status != 200:
                log("http %s %s" % (self.path[:20], status))
            self._send(status, obj)

        def do_GET(self):
            self._send(405, {"error": "POST only"})

        def _send(self, status, obj):
            data = json.dumps(obj, separators=(",", ":")).encode()
            self.send_response(status)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(data)))
            self.end_headers()
            self.wfile.write(data)

        def log_message(self, *a):
            pass  # no addresses in the log

    srv = ThreadingHTTPServer((ip, port), Handler)
    srv.timeout = 5
    t = threading.Thread(target=srv.serve_forever, daemon=True)
    t.start()
    return srv


# ------------------------------------------------------------------ main

def run(log):
    dog = Watchdog(log=log)
    auth = Auth(wake_key_fn(dog))
    srv, bound = None, None
    log("watchdog %d started" % VERSION)
    while True:
        ip = tailscale_ip()
        if ip != bound:
            if srv:
                srv.shutdown()
                srv.server_close()
                srv = None
            bound = None
            if ip:
                try:
                    srv = serve_http(dog, auth, ip, HTTP_PORT, log)
                    bound = ip
                    log("wake endpoint listening on the Tailscale address, port %d" % HTTP_PORT)
                except OSError as e:
                    log("wake endpoint: %s" % type(e).__name__)
            else:
                log("no Tailscale address yet; wake endpoint waits")
        try:
            dog.tick()
        except Exception as e:  # keep watching whatever happens
            log("check failed: %s" % type(e).__name__)
        time.sleep(INTERVAL)


def selftest_sign():
    d = secrets.randbelow(N - 1) + 1
    msg = b"cwbr selftest"
    sig = sign(d, msg)
    ok = verify(public_key(d), msg, sig) and not verify(public_key(d), msg + b"x", sig)
    print("RESULT selftest-sign %s" % ("ok" if ok else "FAILED"))
    return 0 if ok else 1


def main(argv):
    if len(argv) >= 2 and argv[1] == "run":
        run(Log())
        return 0
    if len(argv) >= 2 and argv[1] == "--once":
        dog = Watchdog(log=Log(echo=True))
        dog.tick()
        print(json.dumps(dog.public_state()))
        return 0
    if len(argv) >= 2 and argv[1] == "--selftest-sign":
        return selftest_sign()
    print("usage: cwbr_watchdog.py run | --once | --selftest-sign", file=sys.stderr)
    return 64


if __name__ == "__main__":
    sys.exit(main(sys.argv))
