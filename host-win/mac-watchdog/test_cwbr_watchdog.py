#!/usr/bin/env python3
"""Tests for cwbr_watchdog: fake clock, fake ping, fake APNs (a fake curl
transport), fake UDP. No network, no launchd.

Run: python3 -I -m unittest test_cwbr_watchdog   (from this folder)
 or: python3 -I host-win/mac-watchdog/test_cwbr_watchdog.py
"""

import base64
import hashlib
import hmac
import json
import os
import shutil
import subprocess
import sys
import tempfile
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import cwbr_watchdog as wd  # noqa: E402

# A throwaway key made for these tests only (never a real one).
TEST_D = 0x1F3A5C7E9B2D4F6081A3C5E7092B4D6F8193A5C7E9F1B3D5F7092B4D6F81A3C5


def der_len(n):
    if n < 0x80:
        return bytes([n])
    b = n.to_bytes((n.bit_length() + 7) // 8, "big")
    return bytes([0x80 | len(b)]) + b


def der(tag, value):
    return bytes([tag]) + der_len(len(value)) + value


def p8_for(d):
    """PKCS#8 PEM like Apple's .p8: version, ecPublicKey/prime256v1, ECPrivateKey with the public key."""
    x, y = wd.public_key(d)
    ecpk = der(0x30, der(0x02, b"\x01") + der(0x04, d.to_bytes(32, "big"))
               + der(0xA1, der(0x03, b"\x00\x04" + x.to_bytes(32, "big") + y.to_bytes(32, "big"))))
    algo = der(0x30, der(0x06, wd.EC_OID) + der(0x06, wd.P256_OID))
    body = der(0x30, der(0x02, b"\x00") + algo + der(0x04, ecpk))
    b64 = base64.b64encode(body).decode()
    lines = [b64[i:i + 64] for i in range(0, len(b64), 64)]
    return "-----BEGIN PRIVATE KEY-----\n" + "\n".join(lines) + "\n-----END PRIVATE KEY-----\n"


class Clock:
    def __init__(self, t=1_766_500_000.0):
        self.t = t

    def __call__(self):
        return self.t


class FakeApnsEndpoint:
    """Stands in for curl: records every request, answers with queued statuses."""

    def __init__(self):
        self.requests = []
        self.answers = {}   # token -> (status, body)

    def __call__(self, url, headers, body):
        self.requests.append({"url": url, "headers": dict(headers), "body": json.loads(body)})
        token = url.rsplit("/", 1)[-1]
        return self.answers.get(token, (200, ""))


def sync_for(devices=None, settings=None, apns=True):
    s = {"v": 1, "teamId": "TEAMID0001",
         "devices": devices if devices is not None else [{"token": "aa" * 32, "env": "production", "topic": "com.example.remote"}],
         "pc": {"tailscaleIp": "100.64.0.2", "hostPort": 7788, "wolMac": "aa:bb:cc:dd:ee:ff", "broadcast": "192.0.2.255"},
         "wakeKey": "11" * 32, "settings": settings or dict(wd.DEFAULT_SETTINGS)}
    if apns:
        s["apns"] = {"keyId": "KEYID00001", "p8": p8_for(TEST_D)}
    return s


class Rig:
    def __init__(self, sync=None, tmp=None):
        self.clock = Clock()
        self.ping_ok = True
        self.tcp_ok = True
        self.endpoint = FakeApnsEndpoint()
        self.packets = []
        self.sync = sync or sync_for()
        self.logs = []
        self.dog = wd.Watchdog(sync=lambda: self.sync, clock=self.clock, ping=lambda ip: self.ping_ok,
                               tcp=lambda ip, port: self.tcp_ok,
                               apns=wd.Apns(transport=self.endpoint, clock=self.clock, log=self.logs.append),
                               udp=lambda pkt, targets: (self.packets.append((pkt, list(targets))), len(targets))[1],
                               state_path=os.path.join(tmp, "state.json") if tmp else None, log=self.logs.append)

    def minutes(self, n):
        out = []
        for _ in range(n):
            out.append(self.dog.tick())
            self.clock.t += 60
        return out

    def kinds(self):
        return [r["body"]["cwbr"]["kind"] for r in self.endpoint.requests]


class SigningTests(unittest.TestCase):
    def test_p8_roundtrip_and_own_verify(self):
        d = wd.load_p8(p8_for(TEST_D))
        self.assertEqual(d, TEST_D)
        sig = wd.sign(d, b"hello")
        self.assertEqual(len(sig), 64)
        self.assertTrue(wd.verify(wd.public_key(d), b"hello", sig))
        self.assertFalse(wd.verify(wd.public_key(d), b"hellO", sig))
        self.assertEqual(sig, wd.sign(d, b"hello"), "RFC 6979: same key and message, same signature")

    def test_rfc6979_vector(self):
        # RFC 6979 A.2.5, P-256 with SHA-256, message "sample".
        d = 0xC9AFA9D845BA75166B5C215767B1D6934E50C3DB36E89B127B8A622B120F6721
        sig = wd.sign(d, b"sample")
        self.assertEqual(sig[:32].hex().upper(), "EFD48B2AACB6A8FD1140DD9CD45E81D69D2C877B56AAF991C34D0EA84EAF3716")
        self.assertEqual(sig[32:].hex().upper(), "F7CB1C942D657C41D436C7A1B6E29F65F3E900DBB9AFF4064DC4AB2F843ACDA8")

    def test_rejects_non_p8(self):
        with self.assertRaises(ValueError):
            wd.load_p8("-----BEGIN EC PRIVATE KEY-----\nAAAA\n-----END EC PRIVATE KEY-----")
        with self.assertRaises(ValueError):
            wd.load_p8("nothing")

    def test_independent_verify(self):
        """ES256 checked by someone else's code: the cryptography package, or openssl."""
        jwt = wd.make_jwt(TEST_D, "KEYID00001", "TEAMID0001", 1_766_500_000)
        h, c, s = jwt.split(".")
        pad = lambda x: x + "=" * (-len(x) % 4)  # noqa: E731
        self.assertEqual(json.loads(base64.urlsafe_b64decode(pad(h))), {"alg": "ES256", "kid": "KEYID00001"})
        self.assertEqual(json.loads(base64.urlsafe_b64decode(pad(c))), {"iss": "TEAMID0001", "iat": 1_766_500_000})
        raw = base64.urlsafe_b64decode(pad(s))
        msg = (h + "." + c).encode()
        r, ss = int.from_bytes(raw[:32], "big"), int.from_bytes(raw[32:], "big")
        try:
            from cryptography.hazmat.primitives import hashes, serialization
            from cryptography.hazmat.primitives.asymmetric import ec
            from cryptography.hazmat.primitives.asymmetric.utils import encode_dss_signature
        except ImportError:
            ec = None
        if ec is not None:
            key = serialization.load_pem_private_key(p8_for(TEST_D).encode(), None)
            key.public_key().verify(encode_dss_signature(r, ss), msg, ec.ECDSA(hashes.SHA256()))
            # And a key made by the library parses with our reader.
            other = ec.generate_private_key(ec.SECP256R1())
            pem = other.private_bytes(serialization.Encoding.PEM, serialization.PrivateFormat.PKCS8,
                                      serialization.NoEncryption()).decode()
            d2 = wd.load_p8(pem)
            sig2 = wd.sign(d2, b"x")
            other.public_key().verify(encode_dss_signature(int.from_bytes(sig2[:32], "big"), int.from_bytes(sig2[32:], "big")),
                                      b"x", ec.ECDSA(hashes.SHA256()))
            return
        openssl = shutil.which("openssl")
        if not openssl:
            self.skipTest("neither cryptography nor openssl available")
        tmp = tempfile.mkdtemp()
        try:
            def dint(v):
                b = v.to_bytes(33, "big").lstrip(b"\x00")
                if b[0] & 0x80:
                    b = b"\x00" + b
                return der(0x02, b)
            with open(os.path.join(tmp, "k.pem"), "w") as f:
                f.write(p8_for(TEST_D))
            with open(os.path.join(tmp, "m"), "wb") as f:
                f.write(msg)
            with open(os.path.join(tmp, "s.der"), "wb") as f:
                f.write(der(0x30, dint(r) + dint(ss)))
            subprocess.run([openssl, "pkey", "-in", "k.pem", "-pubout", "-out", "p.pem"], cwd=tmp, check=True,
                           capture_output=True)
            out = subprocess.run([openssl, "dgst", "-sha256", "-verify", "p.pem", "-signature", "s.der", "m"],
                                 cwd=tmp, capture_output=True, text=True)
            self.assertIn("Verified OK", out.stdout)
            # A key openssl makes (named curve, as in Apple's .p8) parses with our reader.
            subprocess.run([openssl, "genpkey", "-algorithm", "EC", "-pkeyopt", "ec_paramgen_curve:P-256",
                            "-pkeyopt", "ec_param_enc:named_curve", "-out", "g.pem"],
                           cwd=tmp, check=True, capture_output=True)
            with open(os.path.join(tmp, "g.pem")) as f:
                text = f.read()
            if "BEGIN PRIVATE KEY" in text:
                wd.load_p8(text)
        finally:
            shutil.rmtree(tmp, ignore_errors=True)


class ApnsTests(unittest.TestCase):
    def test_headers_payload_and_jwt_reuse(self):
        rig = Rig()
        apns = rig.dog.apns
        dev = {"token": "ab" * 32, "env": "sandbox", "topic": "com.example.remote"}
        key = {"keyId": "KEYID00001", "p8": p8_for(TEST_D)}
        self.assertEqual(apns.send(key, "TEAMID0001", dev, {"aps": {}}, collapse="pc"), "ok")
        r = rig.endpoint.requests[0]
        self.assertTrue(r["url"].startswith("https://api.sandbox.push.apple.com/3/device/"))
        h = r["headers"]
        self.assertEqual((h["apns-topic"], h["apns-push-type"], h["apns-priority"], h["apns-collapse-id"]),
                         ("com.example.remote", "alert", "10", "pc"))
        self.assertTrue(h["authorization"].startswith("bearer "))
        jwt1 = h["authorization"]
        rig.clock.t += 49 * 60
        apns.send(key, "TEAMID0001", dict(dev, env="production"), {"aps": {}})
        self.assertTrue(rig.endpoint.requests[1]["url"].startswith("https://api.push.apple.com/3/device/"))
        self.assertEqual(rig.endpoint.requests[1]["headers"]["authorization"], jwt1, "reused under 50 min")
        rig.clock.t += 2 * 60
        apns.send(key, "TEAMID0001", dev, {"aps": {}})
        self.assertNotEqual(rig.endpoint.requests[2]["headers"]["authorization"], jwt1, "fresh after 50 min")

    def test_gone_and_errors(self):
        rig = Rig()
        apns = rig.dog.apns
        key = {"keyId": "KEYID00001", "p8": p8_for(TEST_D)}
        dev = {"token": "cd" * 32, "env": "production", "topic": "t"}
        rig.endpoint.answers[dev["token"]] = (410, '{"reason":"Unregistered"}')
        self.assertEqual(apns.send(key, "T", dev, {}), "gone")
        rig.endpoint.answers[dev["token"]] = (400, '{"reason":"BadDeviceToken"}')
        self.assertEqual(apns.send(key, "T", dev, {}), "gone")
        rig.endpoint.answers[dev["token"]] = (500, "")
        self.assertEqual(apns.send(key, "T", dev, {}), "error")
        rig.endpoint.answers[dev["token"]] = (403, '{"reason":"ExpiredProviderToken"}')
        self.assertEqual(apns.send(key, "T", dev, {}), "error")
        self.assertIsNone(apns._jwt, "an expired token is made again next time")
        self.assertFalse(any("cd" * 32 in m for m in rig.logs), "tokens never logged")


class StateMachineTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.mkdtemp()

    def tearDown(self):
        shutil.rmtree(self.tmp, ignore_errors=True)

    def test_offline_after_three_minutes_then_wol_every_minute_then_back(self):
        rig = Rig(tmp=self.tmp)
        self.assertEqual(rig.minutes(2), ["up", "up"])
        rig.ping_ok = rig.tcp_ok = False
        self.assertEqual(rig.minutes(2), ["down", "down"])
        self.assertEqual(rig.kinds(), [], "no push before 3 down minutes")
        self.assertEqual(rig.packets, [])
        rig.minutes(1)
        self.assertEqual(rig.kinds(), ["pcOffline"])
        body = rig.endpoint.requests[0]["body"]
        self.assertEqual(body["aps"]["category"], "cwbr.info")
        self.assertEqual(body["aps"]["interruption-level"], "time-sensitive")
        self.assertEqual(rig.endpoint.requests[0]["headers"]["apns-collapse-id"], "pc")
        self.assertEqual(len(rig.packets), 1)
        rig.minutes(3)
        self.assertEqual(len(rig.packets), 4, "Wake-on-LAN every down minute after offline")
        self.assertEqual(rig.kinds(), ["pcOffline"], "offline pushed once")
        pkt, targets = rig.packets[-1]
        self.assertEqual(targets, ["192.0.2.255", "255.255.255.255"])
        rig.ping_ok = rig.tcp_ok = True
        rig.minutes(1)
        self.assertEqual(rig.kinds(), ["pcOffline", "pcBack"])
        st = wd.load_json(os.path.join(self.tmp, "state.json"))
        self.assertEqual(st["pc"], "up")
        self.assertIsNotNone(st["lastWakeAt"])
        self.assertFalse(any("100.64" in m or "192.0.2" in m for m in rig.logs), "no addresses in the log")

    def test_host_down_after_five_minutes(self):
        rig = Rig()
        rig.tcp_ok = False
        self.assertEqual(rig.minutes(4), ["hostDown"] * 4)
        self.assertEqual(rig.kinds(), [])
        rig.minutes(1)
        self.assertEqual(rig.kinds(), ["hostDown"])
        rig.minutes(3)
        self.assertEqual(rig.kinds(), ["hostDown"], "once")
        self.assertEqual(rig.packets, [], "no Wake-on-LAN while the PC answers ping")
        rig.tcp_ok = True
        rig.minutes(1)
        self.assertEqual(rig.kinds(), ["hostDown", "pcBack"])

    def test_tcp_alone_is_up(self):
        rig = Rig()
        rig.ping_ok = False
        self.assertEqual(rig.minutes(1), ["up"])

    def test_no_sync_is_unknown_and_quiet(self):
        rig = Rig()
        rig.sync = {}
        self.assertEqual(rig.minutes(5), ["unknown"] * 5)
        self.assertEqual(rig.kinds(), [])

    def test_quiet_hours_passive(self):
        settings = {"quietHours": {"on": True, "start": "00:00", "end": "23:59"}, "urgentInQuiet": False,
                    "kinds": {}, "tz": "UTC"}
        rig = Rig(sync=sync_for(settings=settings))
        rig.clock.t = 1_766_500_000  # 14:13 UTC
        rig.ping_ok = rig.tcp_ok = False
        rig.minutes(3)
        aps = rig.endpoint.requests[0]["body"]["aps"]
        self.assertEqual(aps["interruption-level"], "passive")
        self.assertNotIn("sound", aps)
        # urgentInQuiet lets the urgent offline alert through.
        settings["urgentInQuiet"] = True
        rig2 = Rig(sync=sync_for(settings=settings))
        rig2.ping_ok = rig2.tcp_ok = False
        rig2.minutes(3)
        self.assertEqual(rig2.endpoint.requests[0]["body"]["aps"]["interruption-level"], "time-sensitive")

    def test_quiet_window_wraps_midnight(self):
        s = {"quietHours": {"on": True, "start": "22:00", "end": "07:00"}, "tz": "UTC"}
        day = 1_766_448_000  # 2025-12-23 00:00 UTC
        self.assertTrue(wd.in_quiet(s, day + 23 * 3600))
        self.assertTrue(wd.in_quiet(s, day + 3 * 3600))
        self.assertFalse(wd.in_quiet(s, day + 12 * 3600))
        self.assertFalse(wd.in_quiet(dict(s, quietHours={"on": False, "start": "22:00", "end": "07:00"}), day + 23 * 3600))

    def test_kind_off(self):
        rig = Rig(sync=sync_for(settings={"kinds": {"pc": False}}))
        rig.ping_ok = rig.tcp_ok = False
        rig.minutes(4)
        self.assertEqual(rig.kinds(), [])
        self.assertEqual(len(rig.packets), 2, "waking still happens")

    def test_410_drops_token_and_skips_it_later(self):
        devs = [{"token": "aa" * 32, "env": "production", "topic": "t"}, {"token": "bb" * 32, "env": "production", "topic": "t"}]
        rig = Rig(sync=sync_for(devices=devs), tmp=self.tmp)
        rig.endpoint.answers["aa" * 32] = (410, '{"reason":"Unregistered"}')
        rig.ping_ok = rig.tcp_ok = False
        rig.minutes(3)
        self.assertEqual(len(rig.endpoint.requests), 2)
        rig.ping_ok = rig.tcp_ok = True
        rig.minutes(1)
        self.assertEqual([r["url"][-4:] for r in rig.endpoint.requests[2:]], ["bbbb"], "dropped token skipped")
        st = wd.load_json(os.path.join(self.tmp, "state.json"))
        self.assertNotIn("aa" * 32, json.dumps(st), "state keeps a hash, not the token")

    def test_no_key_no_push(self):
        rig = Rig(sync=sync_for(apns=False))
        rig.ping_ok = rig.tcp_ok = False
        rig.minutes(3)
        self.assertEqual(rig.kinds(), [])
        self.assertTrue(any("no APNs key" in m for m in rig.logs))


class WakeEndpointTests(unittest.TestCase):
    def setUp(self):
        self.rig = Rig()
        self.rig.dog.tick()
        self.auth = wd.Auth(wd.wake_key_fn(self.rig.dog), clock=self.rig.clock)
        self.key = bytes.fromhex("11" * 32)

    def req(self, op, ts=None, nonce=None, key=None):
        ts = int(self.rig.clock()) if ts is None else ts
        nonce = nonce or os.urandom(16).hex()
        mac = hmac.new(key or self.key, b"cwb-wake-v1\x00" + op.encode() + b"\x00" + str(ts).encode() + b"\x00" + nonce.encode(),
                       hashlib.sha256).hexdigest()
        return json.dumps({"op": op, "ts": ts, "nonce": nonce, "mac": mac}).encode()

    def test_status_and_wake(self):
        code, obj = wd.handle_request(self.rig.dog, self.auth, "/v1/status", self.req("status"))
        self.assertEqual(code, 200)
        self.assertEqual(obj["pc"], "up")
        self.assertEqual(set(obj), {"pc", "since", "lastUp", "lastWakeAt", "checkedAt"})
        code, obj = wd.handle_request(self.rig.dog, self.auth, "/v1/wake", self.req("wake"))
        self.assertEqual((code, obj["sent"]), (200, True))
        self.assertEqual(len(self.rig.packets), 1)
        pkt = self.rig.packets[0][0]
        self.assertEqual(pkt, b"\xff" * 6 + bytes.fromhex("aabbccddeeff") * 16)
        self.assertEqual(len(pkt), 102)

    def test_shared_wake_vector(self):
        """Same vector as the client (AwayTests.swift) and the host (AwayTests.cs)."""
        key = bytes.fromhex("cdfedaa65aed62075e114564600d4f0ad5b200dbb62eab1aaa6970d6f4408099")
        auth = wd.Auth(lambda: key, clock=lambda: 1766500000)
        req = {"op": "wake", "ts": 1766500000, "nonce": "00112233445566778899aabbccddeeff",
               "mac": "fceeccfc74d81610f717548dc609674e519d56a33f3da7afa55933830cfd52c6"}
        self.assertIsNone(auth.check(req, "wake"))

    def test_bad_auth(self):
        code, obj = wd.handle_request(self.rig.dog, self.auth, "/v1/wake", self.req("wake", key=b"\x22" * 32))
        self.assertEqual((code, obj), (401, {"error": "bad auth"}))
        self.assertEqual(self.rig.packets, [])
        # op must match the path (a status MAC can't wake)
        code, _ = wd.handle_request(self.rig.dog, self.auth, "/v1/wake", self.req("status"))
        self.assertEqual(code, 400)

    def test_replay_and_stale(self):
        body = self.req("status", nonce="0123456789abcdef0123456789abcdef")
        self.assertEqual(wd.handle_request(self.rig.dog, self.auth, "/v1/status", body)[0], 200)
        self.assertEqual(wd.handle_request(self.rig.dog, self.auth, "/v1/status", body)[0], 401, "replay refused")
        stale = self.req("status", ts=int(self.rig.clock()) - 121)
        self.assertEqual(wd.handle_request(self.rig.dog, self.auth, "/v1/status", stale)[0], 401)
        future = self.req("status", ts=int(self.rig.clock()) + 121)
        self.assertEqual(wd.handle_request(self.rig.dog, self.auth, "/v1/status", future)[0], 401)
        ok = self.req("status", ts=int(self.rig.clock()) - 100)
        self.assertEqual(wd.handle_request(self.rig.dog, self.auth, "/v1/status", ok)[0], 200)

    def test_malformed(self):
        h = lambda path, body: wd.handle_request(self.rig.dog, self.auth, path, body)[0]  # noqa: E731
        self.assertEqual(h("/v1/other", b"{}"), 404)
        self.assertEqual(h("/v1/status", b"not json"), 400)
        self.assertEqual(h("/v1/status", b"x" * 2000), 413)
        self.assertEqual(h("/v1/status", json.dumps({"op": "status", "ts": "1", "nonce": "z", "mac": "0"}).encode()), 400)
        self.rig.sync = {}
        self.rig.dog.sync = {}
        self.assertEqual(h("/v1/status", self.req("status")), 503, "no wake key yet")

    def test_live_http_server(self):
        try:
            srv = wd.serve_http(self.rig.dog, self.auth, "127.0.0.1", 0)
        except OSError:
            self.skipTest("no loopback socket")
        try:
            import urllib.request
            import urllib.error
            port = srv.server_address[1]
            r = urllib.request.urlopen(urllib.request.Request("http://127.0.0.1:%d/v1/status" % port, data=self.req("status"),
                                                              headers={"Content-Type": "application/json"}), timeout=5)
            self.assertEqual(json.loads(r.read())["pc"], "up")
            with self.assertRaises(urllib.error.HTTPError) as cm:
                urllib.request.urlopen(urllib.request.Request("http://127.0.0.1:%d/v1/wake" % port, data=b'{"op":"wake"}'), timeout=5)
            self.assertEqual(cm.exception.code, 400)
        finally:
            srv.shutdown()
            srv.server_close()


class HelpersTests(unittest.TestCase):
    def test_tailscale_ip(self):
        text = "lo0: flags\n\tinet 127.0.0.1 netmask 0xff000000\nen0:\n\tinet 192.0.2.7 netmask 0xffffff00\n" \
               "utun4:\n\tinet 100.200.1.2 --> 100.200.1.2\nutun5:\n\tinet 100.101.102.103 --> 100.101.102.103\n"
        self.assertEqual(wd.tailscale_ip(text), "100.101.102.103", "100.64.0.0/10 only")
        self.assertIsNone(wd.tailscale_ip("inet 10.0.0.1"))

    def test_magic_packet_rejects_bad_mac(self):
        with self.assertRaises(ValueError):
            wd.magic_packet("aa:bb")
        self.assertEqual(wd.magic_packet("AA-BB-CC-DD-EE-FF")[6:12], bytes.fromhex("aabbccddeeff"))

    def test_log_rolls(self):
        tmp = tempfile.mkdtemp()
        try:
            log = wd.Log(os.path.join(tmp, "watchdog.log"), max_bytes=100)
            for i in range(20):
                log("line %d" % i)
            self.assertTrue(os.path.exists(os.path.join(tmp, "watchdog.1.log")))
            self.assertLess(os.path.getsize(os.path.join(tmp, "watchdog.log")), 200)
        finally:
            shutil.rmtree(tmp, ignore_errors=True)


if __name__ == "__main__":
    unittest.main(verbosity=2)
