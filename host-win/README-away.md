# Away-ready: push alerts, wake and recover, health, self-update, before-trip

Goal: the PC's owner can be away for weeks, always get the PC back, and hear
when something needs them. Protocol IDs 0x70-0x77.

Pieces:

| Piece | Where | Runs as |
|---|---|---|
| Push sender (APNs), alert center, health monitor, Claude watcher, checklist | `WinRemoteHost/Away/` | the user's host |
| Self-update, Windows Update pause, power settings, RDP backup | `WinRemoteSvc/` (ops pipe) | WinRemoteSecure (LocalSystem) |
| Watchdog: pings the PC, Wake-on-LAN, "PC offline"/"PC back" pushes, wake endpoint | `mac-watchdog/` | launchd agent on the Mac |
| Mac sync, `alert` command for other tools | `wsl/cwb-remote` | WSL helper |
| Push registration, notification actions, Health card, Power and Before-trip pages | `client/` | the iOS app |

## Turning push on: one file

APNs needs an Apple **APNs auth key** (`AuthKey_<KEYID>.p8`, a token key from
developer.apple.com > Keys with "Apple Push Notifications service (APNs)"
ticked). An App Store Connect API key looks the same but does not work.

Drop the key file into

    %LOCALAPPDATA%\WinRemoteHost\apns\AuthKey_<KEYID>.p8

That is all. The key id comes from the file name, the team id and topic
(bundle id) come from the phone's registration. The host checks the folder
every minute; the folder must be writable only by this user, SYSTEM and
Administrators (like `power-tools.json`). The key is never logged. The key
stays on the PC unless `"syncApnsToMac": true` is set in the PC's
`%LOCALAPPDATA%\WinRemoteHost\away-settings.json` (off by default; the phone
can't change it). Only then does the host copy it to the Mac watchdog over ssh
(`~/.cwb-remote/sync.json`, mode 600), so "PC offline" can be pushed while
the PC is down. Without it the watchdog still wakes the PC but sends no
pushes; device tokens and the wake key always sync.

Without the key everything else works; the app's Before-trip page shows
"Push key missing".

## Messages (JSON, UTF-8)

| Id | Dir | Payload |
|---|---|---|
| 0x70 pushRegister | c→h | `{token, env, topic, teamId, device}`: `token` the APNs device token in hex (64-200 hex chars), `env` `production` (TestFlight/App Store) or `sandbox` (Xcode debug), `topic` the bundle id, `teamId` 10 letters/digits, `device` `iPhone` or `iPad` |
| 0x71 awaySubscribe | c→h | `{on}`: send 0x74 now and whenever it changes (checked every 2 s) |
| 0x72 awaySettings | c→h | `Settings` (below); the host saves it and answers with 0x74 |
| 0x74 awaySnapshot | h→c | `Snapshot` (below) |
| 0x75 awayAlert | h→c | `{kind, title, body, at}`: every alert also goes to connected phones (toast) |

`Settings`:

```json
{ "quietHours": { "on": true, "start": "22:00", "end": "07:00" },
  "urgentInQuiet": true,
  "kinds": { "claude": true, "pc": true, "disk": true, "account": true, "health": true, "work": true },
  "tz": "America/Chicago" }
```

`tz` is the phone's IANA time zone; quiet hours are evaluated in it. During
quiet hours an alert is still delivered, but silently
(`interruption-level: passive`, no sound), except urgent ones when
`urgentInQuiet` is true. A kind that is off is not pushed at all (it still
shows in the app). Kinds: `claude` (Claude needs you), `pc` (PC offline / back,
host restarted, update result), `disk`, `account` (account switched, maxed,
sign-in needed), `health` (WSL down, Tailscale down, RAM), `work` (blast,
release and other tools' alerts).

`Snapshot`:

```json
{ "at": 1766500000000,
  "health": { "checkedAt": 1766500000000, "worst": "ok|warn|bad|unknown",
              "items": [ { "id": "wsl", "label": "WSL", "state": "ok|warn|bad|unknown",
                           "value": "up", "detail": "optional" } ] },
  "checklist": [ { "id": "wu", "label": "Windows Update paused", "state": "ok|warn|bad|unknown|manual",
                   "value": "until Jan 27", "detail": "optional",
                   "fix": { "action": "wu.pause", "label": "Pause 5 weeks", "params": { "days": 35 }, "risk": "medium" },
                   "manual": "optional one-time step for a person" } ],
  "push": { "keyPresent": true, "keyId": "ABC123DEFG", "devices": 2, "lastSentAt": 0, "lastError": null },
  "settings": { "...": "as above" },
  "watchdog": { "host": "100.x.y.z or null", "port": 7789, "installed": true, "lastSyncAt": 0, "keyExpiry": "ISO or null" },
  "update": { "available": true, "installed": "version", "staged": "version or null",
              "last": { "at": 0, "result": "applied|rolledBack|failed|refused", "detail": "text" } } }
```

Health item ids: `host`, `wsl`, `tailscale`, `disk.M:` (one per configured
drive), `disk.linux`, `ram`, `sessions`, `watchdog`. Checklist ids: `wu`,
`tailscale.pc`, `tailscale.mac`, `rdp`, `power`, `wol`, `accounts`, `disk`,
`push`, `watchdog`, `update`, `bios`.

### Actions (0x40 actionRequest, catalog group `away` or `power`)

| Action | Risk | Params | What |
|---|---|---|---|
| `host.restart` | high | | the host exits; the tray starts it again |
| `pc.restart`, `wsl.restart` | high | | existing actions (Power page) |
| `wu.pause` | medium | `days` 1-35 | pause Windows Update (service) |
| `power.fix` | medium | | never sleep on AC, hibernate off, wake timers on, Wake-on-LAN on (the network drops for a few seconds) (service) |
| `rdp.fix` | high | | Remote Desktop on with Network Level Authentication, reachable from Tailscale only (service) |
| `update.apply` | high | | apply the staged host build now (service) |
| `push.test` | low | | a test push to every registered phone |
| `health.check` | low | | run the health checks now |
| `claude.answer` | low | new optional `via: "push"` | see below |

### Push payload (APNs)

```json
{ "aps": { "alert": { "title": "Claude needs you", "subtitle": "session name", "body": "Bash: npm test" },
           "sound": "default", "category": "cwbr.claude", "thread-id": "cwbr.claude",
           "interruption-level": "time-sensitive" },
  "cwbr": { "kind": "claude", "session": "<ref>", "statusAt": 1766500000000, "sessionName": "web" } }
```

Categories (registered by the app):

| Category | Actions | When |
|---|---|---|
| `cwbr.claude` | `cwbr.yes` Yes, `cwbr.no` No, `cwbr.open` Open | a plain yes/no permission prompt for a low-risk tool |
| `cwbr.claudeRisky` | `cwbr.no` No, `cwbr.open` Open | any other permission prompt (saying No is always safe) |
| `cwbr.claudeOpen` | `cwbr.open` Open | questions and "input needed" |
| `cwbr.info` | none (a tap opens the app) | every other alert |

Yes and No need the device unlocked (`authenticationRequired`) but no Face ID
prompt; Open brings the app forward. The app answers with
`claude.answer {session, statusAt, choice, via:"push"}` on its own short
control connection. The host re-reads the session first: the prompt must be
the same one (`statusAt`), and with `via:"push"` a `yes` is refused unless the
prompt is still classified low-risk, a `no` is refused unless it is a
permission prompt, and `option`/`text` are refused.

Low-risk = a permission prompt (not a question) whose tool is one of `Read`,
`Glob`, `Grep`, `LS`, `WebFetch`, `WebSearch`, `TodoWrite`, `Edit`,
`MultiEdit`, `Write`, `NotebookEdit`, or a `Bash` command that is one plain
read-only command (`ls`, `cat`, `head`, `tail`, `wc`, `pwd`, `grep`, `rg`,
`git status|diff|log|show|branch`, ...) with no `; | & > < $ \``. If the
screen shows choices, they must be only yes / always / no. Everything else
opens the app.

Other alerts use `cwbr.kind` = `pcOffline`, `pcBack`, `hostDown`, `disk`,
`account`, `health`, `work`, `update`, `test`, and `apns-collapse-id` =
`claude.<ref>` or the kind, so a newer alert replaces an older one.

### Alerts from other tools

- C#: `AlertCenter.Post(new Alert(kind, title, body, urgent, collapse))`.
- Anything else on the PC: drop a JSON file
  `{"kind":"work","title":"...","body":"...","urgent":false,"collapse":"blast"}`
  (title up to 80 characters, body up to 300) into
  `%LOCALAPPDATA%\WinRemoteHost\alerts\inbox\` (`*.json`). The host reads the
  folder every 5 s and deletes each file after sending. From WSL:
  `cwb-remote alert --kind work --title "Blast sent" --body "..."` (it finds
  the folder under `/mnt/c/Users/*/AppData/Local` without running any Windows
  command; `CWB_REMOTE_ALERT_DIR` overrides).
- Kinds a tool may post: `work`, `account`, `disk`, `health`, `pc`.

## Wake and recover

**Mac watchdog** (`mac-watchdog/`, launchd agent `com.cwbremote.watchdog`,
Python 3 standard library plus the system `curl`): every minute it pings the
PC's Tailscale address (ICMP) and connects to the host port. States: `up`,
`hostDown` (the PC answers, the host does not), `down`. After 3 down minutes
it pushes "PC offline" and from then on sends a Wake-on-LAN magic packet to
the PC's wired adapter every minute (LAN broadcast; the Mac and the PC share
one LAN). When the PC answers again it pushes "PC back". After 5 `hostDown`
minutes it pushes "PC is on but the remote host is not answering".

It listens on its Tailscale address, port 7789 (HTTP; Tailscale encrypts it):

- `POST /v1/status` and `POST /v1/wake` with
  `{"op":"status"|"wake","ts":<unix s>,"nonce":"<32 hex>","mac":"<hex>"}`,
  `mac = HMAC-SHA256(wakeKey, "cwb-wake-v1" 0x00 op 0x00 ts 0x00 nonce)`,
  `wakeKey = HKDF-SHA256(ikm = pairing key, salt = none, info = "cwb-wake", 32 bytes)`.
  `ts` within 120 s, each nonce once.
- status answers `{"pc":"up|hostDown|down|unknown","since":<unix>,"lastUp":<unix|null>,"lastWakeAt":<unix|null>,"checkedAt":<unix>}`;
  wake answers `{"sent":true,"pc":"..."}`.

The phone's Power page does Face ID, then calls `wake`. It learns the
watchdog's address from `awaySnapshot.watchdog` and remembers it for when
the PC is off.

`~/.cwb-remote/sync.json` (mode 600, written by the WSL helper over ssh
whenever it changes):

```json
{ "v": 1, "teamId": "...", "devices": [ { "token": "hex", "env": "production", "topic": "bundle id" } ],
  "apns": null,   // or { "keyId": "...", "p8": "..." } only with syncApnsToMac
  "pc": { "tailscaleIp": "100.x", "hostPort": 7788, "wolMac": "aa:bb:cc:dd:ee:ff", "broadcast": "192.0.2.255" },
  "wakeKey": "hex", "settings": { "...": "Settings" } }
```

**Power page** (app): Wake PC (watchdog), Restart PC, Restart WSL, Restart
host; each asks for Face ID.

**PC power settings** (`power.fix`, run by the service): standby and
hibernate timeouts on AC = never, hibernation off (also turns Fast Startup
off), wake timers on, the wired adapter's "Wake on Magic Packet" on and
allowed to wake the PC.

## Self-update without UAC

The final ship step builds the host and drops it into the staging folder
with a manifest:

    %ProgramData%\WinRemoteHost\update\staging\
        manifest.json      {"v":1,"version":"...","createdAt":"...","files":[{"path":"WinRemoteHost.exe","sha256":"hex","size":n}, ...]}
        manifest.sig       ECDSA P-256 / SHA-256 signature of manifest.json's bytes (IEEE P1363, base64)
        files\...          the build

`tools/stage-update.ps1 -Source <publish> -Version <v>` writes both: it runs
that build's `WinRemoteHost.exe --stage-update`, which signs with the update
key in `%LOCALAPPDATA%\WinRemoteHost\update-signing\` (made by install.ps1
through `--update-keygen`; this user and SYSTEM only), then waits for the
service's verdict. install.ps1's one elevated run gives the service the
public half (`%ProgramData%\WinRemoteHost\secure\update-pub.pem`) and its
settings (`secure\update.json`: app folder, port, task). The service
checks the staging folder every 30 s (and at once on `update.apply`):

1. copies it into its own SYSTEM-only work folder (never following links),
2. checks the signature against the public key it was given at install, and
   every file's size and SHA-256 against the manifest,
3. backs up the installed app folder and the secure folder,
4. stops the user's tray and host, copies the new files into the app folder
   (as the signed-in user, impersonated) and the secure folder (as SYSTEM),
   restarts the helper and runs the `WinRemoteHost` logon task,
5. waits up to 60 s for the host to accept a connection on 127.0.0.1:port;
   if it does not, it restores both backups and starts the old host again.

The result goes to `%ProgramData%\WinRemoteHost\update\status.json` (readable
by users) and to the phone (`update.last` in the snapshot, and one push per
finished update: "PC remote updated" or, urgent, "PC remote update undone").
When the update replaced the service's own exe (the running one is renamed
to `.old`), the service exits with an error after the host is back and the
service manager starts the new one (install.ps1 set restart-on-failure).
A refused build (bad signature, changed file) changes nothing and is
reported in status.json. The first install of
this capability needs one elevated `install.ps1` run.

## Before-trip checklist

Live status with one-tap fixes where possible: Windows Update paused (fix:
pause 5 weeks), Tailscale key expiry for the PC and the Mac (the switch is in
the Tailscale admin console: a person's one-time step), Remote Desktop on as
a backup (fix: `rdp.fix`), power settings and Wake-on-LAN (fix:
`power.fix`), every account signed in, disk free on M:, C: and Linux against
the 25 GiB floor, push key and devices (fix: send a test), Mac watchdog
installed and synced, self-update ready, and the BIOS "restore on AC power
loss" setting (a person's one-time step).
