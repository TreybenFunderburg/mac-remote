# Mac watchdog (CWB Remote, away-ready)

A launchd agent on the always-on Mac that watches the PC. Contract and wire
formats: [../README-away.md](../README-away.md), "Wake and recover".

- Every minute: ICMP ping of the PC's Tailscale address and a TCP connect to
  the host port. `up`, `hostDown` (PC answers, host doesn't) or `down`.
- 3 down minutes: push "PC offline", then a Wake-on-LAN magic packet every
  minute (UDP 9, LAN broadcast and 255.255.255.255). Back: push "PC back".
- 5 hostDown minutes: push "PC is on, host not answering".
- `POST /v1/status` and `POST /v1/wake` on the Mac's Tailscale address, port
  7789, HMAC-authenticated with the wake key (the phone's Power page).

Python 3.9+ standard library only, plus the system `curl` (HTTP/2 to APNs;
headers go through a 0600 temp file, never argv) and `ping`. ES256 (P-256,
RFC 6979) is implemented in the script, so no packages are needed.

## Files on the Mac

| Path | What |
|---|---|
| `~/.cwb-remote/watchdog/cwbr_watchdog.py` | the agent |
| `~/Library/LaunchAgents/com.cwbremote.watchdog.plist` | launchd job (RunAtLoad, KeepAlive) |
| `~/.cwb-remote/sync.json` | from the PC (mode 600): device tokens, APNs key, PC addresses, wake key, alert settings |
| `~/.cwb-remote/watchdog-state.json` | last state (no tokens: dropped devices are kept as hashes) |
| `~/.cwb-remote/watchdog.log` | log, rolled at 2 MB; never tokens, keys or addresses |

## Install

Nobody needs to type this: the PC's WSL helper (`cwb-remote`, verb
`away.macsync` with `install: true`) copies this folder to the Mac and runs
`install-watchdog.sh` when the agent is missing or its script changed. The
helper looks for this folder next to its own real path: `<dir>/mac-watchdog/`
or `<dir>/../mac-watchdog/` (in the repo: `host-win/wsl/cwb-remote` and
`host-win/mac-watchdog/`). By hand on the Mac:

```bash
bash install-watchdog.sh        # idempotent; launchctl bootstrap gui/$UID
bash ~/.cwb-remote/watchdog/uninstall-watchdog.sh [--all]
/usr/bin/python3 ~/.cwb-remote/watchdog/cwbr_watchdog.py --once           # one check, prints the state
/usr/bin/python3 ~/.cwb-remote/watchdog/cwbr_watchdog.py --selftest-sign  # RESULT selftest-sign ok
```

## Tests

```bash
python3 -I host-win/mac-watchdog/test_cwbr_watchdog.py     # WSL or the Mac's /usr/bin/python3
```

Fake clock, ping, TCP probe, APNs endpoint (a fake curl transport) and UDP.
ES256 is checked against the RFC 6979 vector and independently with the
`cryptography` package or the `openssl` command.
