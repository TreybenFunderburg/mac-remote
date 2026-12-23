# CWB Remote Host (Mac)

The Mac side of CWB Remote. It speaks the same protocol v2 as the Windows
host (`host-win/`), so the phone app pairs, pins and proves Face ID the same
way, and shows the Mac in the Pit Wall next to the PC.

- Pinned TLS 1.3 with a self-signed P-256 certificate, then the pairing-key
  challenge (`mrw2` HMAC). The pairing link is `mrw2://host:7788?k=…&pin=…&os=mac`.
- Screen: ScreenCaptureKit + H.264 (`core/`), only while a phone watches it.
  The frame rate drops to `idleFps` after `idleAfterSeconds` without input.
- Input: mouse, keys and text (`core/InputInjector.swift`). Bit 16 (the
  Windows key on a PC) is Command here.
- Control channels (up to two, no video): the status snapshot, Claude
  sessions (answers through tmux), quick actions, clipboard, apps and
  terminals.
- Actions: `mac.lock`, `mac.displaySleep`, `mac.restart` (high risk: needs the
  Face ID proof), `term.open`, `claude.*`, `text.send`, `clip.pull`,
  `clip.push`, `app.open`, `audit.tail`. Every request is written to
  `~/Library/Logs/CWBRemoteHost/audit.jsonl` (typed text only as a length).

## Files on the Mac

| What | Where |
| --- | --- |
| App | `~/Applications/CWB Remote Host.app` |
| LaunchAgent (starts at login, restarts if it stops) | `~/Library/LaunchAgents/com.cwb.remote.machost.plist` |
| Pairing key, TLS identity, settings (`config.json`) | `~/Library/Application Support/CWBRemoteHost/` (0700) |
| Logs | `~/Library/Logs/CWBRemoteHost/` |

`config.json` is written with defaults on first start: port, frame-rate
limits, the folders a new terminal or Claude session may open in (each must
be inside your home folder; symlinks are resolved and checked), the apps
`app.open` may start, and the Claude config folders to list sessions from.

## Build and install

```sh
cd host-mac
swift test                       # unit and loopback tests
bash scripts/build-app.sh        # dist/CWB Remote Host.app (unsigned)
bash scripts/sign-and-install.sh # run in a logged-in Terminal window
```

Signing needs the login keychain, so `sign-and-install.sh` must run in a
Terminal window on the Mac, not over plain ssh. From ssh, while someone is
logged in at the Mac:

```sh
osascript -e 'tell application "Terminal" to do script "bash ~/path/to/host-mac/scripts/sign-and-install.sh; exit"'
```

It signs with the Apple Development identity (a stable signature keeps the
Screen Recording and Accessibility grants across updates), installs the app
and the LaunchAgent, and writes RESULT lines to
`~/Library/Logs/CWBRemoteHost/install.log`. `scripts/uninstall.sh` removes
both (add `--forget` to also delete the pairing).

## Permissions (one time, by a person at the Mac)

System Settings > Privacy & Security:

1. **Screen Recording**: turn on **CWB Remote Host**. Without it the phone
   gets status, sessions and actions, but no picture.
2. **Accessibility**: turn on **CWB Remote Host**. Without it taps and keys
   do nothing.

The menu bar icon (a phone with waves) has shortcuts to both panes.

## Pairing

```sh
"~/Applications/CWB Remote Host.app/Contents/MacOS/cwb-mac-host" --write-pairing-qr ~/Desktop/CWB-Remote-Mac-pairing.png
```

or the menu bar item **Put a pairing QR on the Desktop**. Scan it in the app
(Wall > Machines > Pair a machine, or the connect screen). The host deletes
the QR file from the Desktop after the first successful pairing. The file
holds the key: never commit or share it. `--reset-pairing` makes a new key
and certificate; every phone must then pair again.

`--self-test` prints whether the permissions are granted and the pairing
loads, without printing the key.
