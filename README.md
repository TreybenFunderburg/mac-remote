# MacRemote

Control this Mac from an iPhone over the local network. Two pieces:

- **`host/`** — `MacRemote Host.app`, a macOS menubar app. Captures the screen
  with ScreenCaptureKit, injects input with CGEvent, serves it over the LAN.
- **`client/`** — `MacRemote`, a SwiftUI iOS app. Discovers the host via Bonjour,
  renders the stream, maps touch to mouse/keyboard.
- **`shared/Protocol.swift`** — wire format, compiled into both targets.

## Two ways to run the host

TCC grants are keyed to a **bundle identity**, not to a user. That is why
granting Claude or Ghostty screen access did nothing for `MacRemote Host.app` —
it is its own identity with its own (empty) grants.

### A. Headless, inheriting another app's grants — works today

`host-cli/` builds a bare executable. A non-bundled binary is attributed to the
**responsible process** that launched it, so when it is started from a shell
inside an app that already holds Screen Recording and Accessibility, it inherits
both. Nothing new to approve.

```bash
cd host-cli && swift build -c release
./.build/release/macremotehost ABCD-1234   # pick any pairing code
```

Trade-off: the grant is borrowed. It dies when the launching session ends, it
will not survive a reboot, and a LaunchAgent cannot replace it — launchd holds
no grants of its own, so a relaunch from launchd produces a host that can see
nothing.

### B. The `.app`, granted properly — survives reboots

`host/` builds `MacRemote Host.app`. Enable it in System Settings → Privacy &
Security under **Screen Recording** *and* **Accessibility**. Without the first
there is no picture; without the second `CGEvent.post()` is silently dropped, so
you get a picture and taps do nothing. The app polls every 2s and starts serving
once both are on.

These toggles cannot be scripted — the TCC database is SIP-protected.

## First launch on the phone

Dev-signed builds need the developer certificate trusted once:
Settings → General → VPN & Device Management → trust your developer profile.
Enter the pairing code shown in the host's menu (or the one you passed to
`macremotehost`).

## Verifying

`host-cli` also builds a probe that connects, pulls frames and writes one to
disk — use it to tell "the host is broken" apart from "the phone can't reach it":

```bash
./.build/release/probe 127.0.0.1 ABCD-1234 /tmp/probe.jpg
```

## Architecture

Raw TCP over Network.framework, length-prefixed frames
(`[UInt32 BE length][UInt8 type][payload]`). No HTTP or WebSocket layer — both
ends are native, so a browser handshake would be dead weight.

**Transport security:** TLS-PSK, with the pairing code as the pre-shared key
(`CHACHA20_POLY1305_SHA256`). This authenticates the client *and* encrypts the
stream, so screen contents aren't readable by others on the Wi-Fi. A wrong code
fails as a TLS handshake error.

**Video:** ScreenCaptureKit → VideoToolbox H.264 (AVCC; SPS/PPS sent first as `videoConfig`). Frames are dropped rather
than queued when the client is slow, so latency doesn't accumulate. Idle screens
cost nothing — SCStream's unchanged-frame status is skipped.

## Laptop mode (iPhone Duo)

Fold the Duo into the laptop posture and the UI splits: Mac screen on the top
half, Magic-Trackpad surface on the bottom.

Detection uses SwiftUI's `onHingeChange` (iOS 27.1+), reading
`DeviceHinge.status` — `.partiallyOpen` is the laptop posture. `Status` is a
struct of static values, not an enum, so the code compares rather than switches.

Two things the API does not provide, and how they're handled:

- **No current-posture accessor.** `onHingeChange` reports transitions only, and
  there is no environment value for the present state, so launching while
  already folded reports nothing. A `UIHingeInteraction` is attached in parallel
  to catch an initial update, and the control bar has a manual laptop-mode
  toggle as a backstop.
- **No fold-region geometry.** UIKit exposes the hinge's status and angle but
  not where the fold falls, so the split is 50/50 via `GeometryReader`.

### Button bar

Under the trackpad: `⟨⟨ | Left | Right | ⟩⟩`. The chevrons switch virtual
desktops (Control+Arrow, the same command a three-finger swipe sends). Left and
Right are explicit clicks, so there is a path that doesn't depend on tap
heuristics.

### Automatic keyboard

The host watches the Mac's focused UI element through the Accessibility API —
the same permission input injection already needs — and sends `focusState` to
the phone when it changes. Click into a text field on the Mac and the phone's
keyboard rises on its own; move focus away and it drops.

Detection is in two tiers. Native controls are matched by role
(`AXTextField`, `AXTextArea`, `AXComboBox`). Web inputs and custom editors
report assorted roles, so those fall back to a behavioural test: a focused
element whose `AXValue` is *settable* and *is a string*. The string check
matters — sliders and steppers also have settable values.

It is polled every 0.6s rather than observed, because `AXObserver`
notifications are per-process and would mean attaching to every app the user
switches to, including ones launched mid-session. `AXUIElementSetMessagingTimeout`
is set to 0.25s so a beachballing app can't block the poll thread.

Known gap: apps that draw their own text views without exposing standard
accessibility attributes — some terminals, code editors and Electron apps — may
not be detected. The manual keyboard button covers those; it pins open and
ignores auto-dismiss until you close it.

### Trackpad gestures

| Gesture | Action | Delivered as |
|---|---|---|
| 1-finger drag | Move cursor | Relative `CGEvent` with real deltas |
| Tap | Left click | `mouseDown`/`Up` at cursor |
| Two-finger tap | Right click | `rightMouseDown`/`Up` |
| Tap-tap-hold + drag | Drag lock | Held `mouseDown` |
| Two-finger drag | Scroll | Phased `CGEvent` scroll |
| Pinch | Zoom | **Cmd+scroll** |
| 3/4-finger swipe ←→ | Switch Spaces | **Ctrl+←/→** |
| 3/4-finger swipe ↑ | Mission Control | **Ctrl+↑** |
| 3/4-finger swipe ↓ | App Exposé | **Ctrl+↓** |

**Why the bold entries are approximations:** macOS's native gesture events
(`NSEvent` magnify, rotate, swipe) cannot be synthesized — CoreGraphics exposes
no public `kCGEventGesture`. Those gestures are therefore sent as the documented
keyboard equivalents. The visible outcome matches, but apps that listen for
`NSEvent` gestures specifically (some drawing and CAD tools' rotate) will not
respond. Rotate is not mapped at all for this reason.

Scrolling *is* real trackpad scrolling: `kCGScrollWheelEventScrollPhase` (99)
plus the continuous flag means macOS applies momentum and rubber-banding rather
than treating it as a mouse wheel.

Pointer acceleration is velocity-dependent (`gain = 1.6 + 0.055·√speed`, capped
at 6×), matching how macOS trades precision at low speed for reach at high
speed. A flat multiplier feels either sluggish or uncontrollable.

Haptics use `UIImpactFeedbackGenerator`: `.rigid` on click-down, `.soft` on
release, `.light` on gesture recognition. Generators are prepared at init
because an unprepared one has a first-fire delay that reads as an unresponsive
trackpad.

## Touch mapping (handheld mode)

| Gesture | Action |
|---|---|
| 1-finger drag | Move cursor (holds left button when drag lock is on) |
| Tap / double tap | Left click / double click |
| Long press | Right click |
| 2-finger drag | Mac scroll wheel |
| Pinch | Zoom the phone's view |
| 3-finger drag | Pan while zoomed |
| 3-finger tap | Show/hide the control bar |

Two fingers is bound to scrolling rather than view-panning because scrolling a
web page is much more frequent than panning a zoomed screen.

## Rebuilding

```bash
cd host   && xcodegen generate && open MacRemoteHost.xcodeproj
cd client && xcodegen generate && open MacRemote.xcodeproj
```

Set `DEVELOPMENT_TEAM` and `bundleIdPrefix` in each `project.yml` to your own
before generating. Use the team ID (the cert's `OU` field), not the ID in the
identity's common name.

Reinstall to the phone:

```bash
cd client && xcodebuild -project MacRemote.xcodeproj -scheme MacRemote \
  -destination 'platform=iOS,id=<DEVICE_UDID>' \
  -allowProvisioningUpdates -derivedDataPath ./.dd build
xcrun devicectl device install app --device <DEVICE_UDID> \
  .dd/Build/Products/Debug-iphoneos/MacRemote.app
rm -rf .dd
```

### Simulator build (Xcode 26.0.x, no signing)

Xcode 26.0.x's SDK lacks the iOS 27.1 hinge symbols, so compile them out with
an untracked `client/Local.xcconfig` (copy `Local.xcconfig.example`):

```bash
cd client && xcodebuild -project MacRemote.xcodeproj -scheme MacRemote \
  -destination 'generic/platform=iOS Simulator' -xcconfig Local.xcconfig \
  -derivedDataPath ./.dd CODE_SIGNING_ALLOWED=NO build
rm -rf .dd
```

## TestFlight

`client/testflight.sh` archives the app (Release, automatic signing, Apple
Distribution) and exports an .ipa with `client/ExportOptions-AppStore.plist`;
`--upload` sends it to App Store Connect for internal TestFlight testing only.
The team ID and bundle ID live only in the untracked `client/Local.xcconfig`.
It needs an App Store Connect API key (`ASC_KEY_ID`, `~/.appstoreconnect`) and
the app record, which only the App Store Connect web UI can create.

App icons: `AppIcon` (monitor and bolt) is the default. `AppIcon-Terminal`
and `AppIcon-Radar` are alternate icons, picked in Settings (the gear on the
Wall). `ASSETCATALOG_COMPILER_ALTERNATE_APPICON_NAMES` lists them.

## Windows host

`host-win/` is a Windows host for the same client (protocol v2: pinned TLS 1.3
plus a key challenge, over Tailscale). See `host-win/README.md` and
`PLAN-windows-ipad-iphone.md`. In the app, tap **Scan pairing QR** and scan
the QR the host writes (`--write-pairing-qr`), or open **Windows PC** and paste
the `mrw2://` link. Connected hosts are saved under **Favorites** (secrets in
the Keychain, one item per favorite; the last working 100.x address is tried
if the name doesn't resolve).

A Windows host opens the **Pit Wall** app (below). A Mac host keeps the
original screen view. The rest of this section describes that original view.

With a Windows host the original view also: shows Ctrl/Alt/Shift/Win and the extra
keys (long-press a modifier to hold it), maps swipes to Win+Ctrl+arrows,
Win+Tab and Win+D, reconnects by itself after a network change (last frame
stays up with a banner), sets a quality ceiling from the network (Auto or Data
saver in the dial menu), shows fps, Mbit/s, RTT and session MB, and moves
clipboard text both ways (clipboard menu on the key bar).

Layouts (all hosts), chosen per device type and orientation from the layout
menu and remembered: **Direct touch** (iPhone landscape puts the controls in
side rails beside the picture; iPad landscape puts them in a strip below),
**Split with trackpad** (picture at its natural height above a trackpad; the
default in portrait, and what the foldable's hinge selects), and **Trackpad
over picture** (the picture is a relative trackpad; pinch zooms this view and
it pans to follow the cursor). The app's own UI runs at 120 Hz on ProMotion
(`CADisableMinimumFrameDurationOnPhone`); the stream stays at 60 fps or less.

## Pit Wall (Windows hosts)

Five tabs, with a floating glass tab bar. The bar hides on the Screen and on a session page.

- **Wall** (home): account usage bars, the red "needs you" board with 1 Yes /
  2 Always / 3 No, busy/waiting/idle counts, vitals, storage with the 25 GiB
  floor, services, and quick tiles. The radar in the header shows one dot per
  session. It works with no video.
- **Sessions**: every Claude and Codex session, waits first. Swipe right to
  jump in, left to stop (or "Move now" during a switch). A session page shows
  the last transcript lines and a reply box; Stop asks first. A banner offers
  a switch when the active account nears its limit, and a progress card
  follows the switch.
- **Screen**: the PC. Portrait fills the height inside the safe area; pinch
  to zoom; the view follows the cursor. Landscape puts glass rails on both
  sides, with L and R hold buttons, and keeps the taskbar above the home bar.
  The puck at the bottom grows into the Thumb Island when a session waits.
- **Actions**: typed actions from the host's catalog, in the host's groups.
  Actions with fields open a short form. Medium risk needs a slide, high risk
  a slide and Face ID, shut down also a typed word. Face ID comes before the
  proof the PC checks; "Move anyway" in a switch needs it too.
- **Accounts**: Cards and Usage pages. Claude 1-11 and Codex 1-3 (rename on
  the phone, or name them in the host config; never an email). Usage shows
  the 5-hour and week bars, when each resets, status, session count and a
  red dot on the active account. Ask / Auto / Off switching per tool with the
  threshold, Use now, the switch plan, Claude sign-in (open the page, paste
  the code) and Codex device-code sign-in.

Touch on the Screen:

| Gesture | Does |
| --- | --- |
| Tap | Left click |
| Double tap | Double click |
| Hold 350 ms | Magnifier; lift = click |
| In the magnifier, tap a second finger | Right click |
| In the magnifier, hold still 0.6 s more | Mouse down (drag), lift = drop |
| Two-finger tap | Right click |
| Two-finger double tap | Fit / Fill |
| Two-finger pan / pinch | Scroll / zoom |
| Three-finger tap | Hide or show the controls |
| Three-finger swipe left/right | Alt+Tab (keeps Alt down until you lift) |
| Three-finger swipe up / down | Task View / Show desktop |
| Four-finger swipe (iPhone) | Next / previous virtual desktop |

Pointer mode (phone default) moves the cursor like a trackpad. Touch mode
(iPad default) clicks under the finger; in Touch mode on the phone, a tap on
the bottom 24 pt of the picture opens the Taskbar Shelf.

Keys: the strip above the keyboard has Esc, Shift+Tab, Ctrl, an arrow nub,
1 2 3 and Enter; swipe it for Tab/Alt/Win/Shift/Home/End/PgUp/PgDn, F1-F12,
Delete and Ctrl+Alt+Del. Tap a modifier for the next key, double-tap to lock
it, hold to hold it. With Ctrl or Alt on, a typed letter is sent as a key, so
Ctrl then C is Ctrl+C. A hardware keyboard sends every key; Cmd acts as Ctrl.
App shortcuts use Ctrl+Option+Cmd: K keys, 1/2/3 monitor, S Sessions,
A Actions, F Fit/Fill, W Wall.

Notifications: a new wait posts a notification with 1 Yes / 2 Always / 3 No.
Each needs the phone unlocked. An answer given while the app is not
connected waits in a queue and is sent when it reconnects, if the same
prompt is still open and the answer is under 30 minutes old; otherwise a
"not sent" notification says so. A notification is cleared once its wait
ends.

The phone answers by meaning (yes / always / no) plus the time the prompt
opened. The host finds the matching numbered option and refuses if the
prompt has changed. Message IDs and shapes for sessions, status, actions
(0x40-0x5F), accounts (0x60-0x6F) and routines (0x80-0x87) are in `shared/Protocol.swift`, the one
source for the Swift side; `client/Sources/Model/ControlWire.swift` maps them
to the app's models. A list with one bad entry keeps the others.

### Routines, widgets, controls and Siri

The Actions tab starts with the PC's **routines** (Away mode, Game mode,
Morning check, Restart stuck session, Clean up, Wake screen). A tap shows the
steps first; the run then shows each step's progress and a summary. The PC
decides the steps (host-win/README.md, Routines); the phone only names one.

The **widget extension** (`client/Widgets`, bundle id = the app's +
`.widgets`) adds Home Screen widgets (Waiting sessions, Account usage, PC),
Lock Screen widgets (a usage gauge, "2 waiting"), two Control Center
controls (Lock PC, Game mode) and a Live Activity while a routine or an
account switch runs. The app writes a small snapshot into the App Group
(`group.<app bundle id>`) whenever its numbers change; the widgets only read
it, so they show what the app last saw and say how old it is. Tapping a
widget opens the right tab (`cwbremote://tab/...`).

**Shortcuts and Siri**: "Run Away mode", "Answer Claude yes", "Lock PC",
"Wake PC" and "What's waiting" (plus "Run a routine"). Every one that
changes the PC opens the app on a confirm sheet; nothing runs from a widget,
control or Siri by itself. "What's waiting" answers from the snapshot.
An Apple Watch app is not built; it could reuse the same snapshot later.

Debug builds take `-pitwallMock YES` to run every tab on made-up data with no
PC (see `MockPitWallSource.swift`). Other `-pit...` launch arguments for
screenshots are listed in `PitWallRoot.swift`; `-pitNoNotifyPrompt YES` skips
the notification permission prompt.

### Tests

```bash
cd client && xcodebuild test -project MacRemote.xcodeproj -scheme MacRemote \
  -destination 'platform=iOS Simulator,name=<a simulator>' -xcconfig <xcconfig with NO_HINGE_API> \
  -derivedDataPath ./.dd CODE_SIGNING_ALLOWED=NO
```

The deployment target is iOS 26. Source files are in synchronized groups, so a
new file in `client/Sources` or `client/Tests` needs no project edit.

## Known limits

- Dev-signed builds expire in 7 days on a free account, 1 year on a paid one.
  Re-run the install commands above when it stops launching.
- One client at a time; a second connection displaces the first.
- Mac host: main display only. The Windows host has a monitor picker.
- No audio.

## Porting to other platforms (iPad, Windows, …)

What carries over unchanged:

- **The wire protocol** (`shared/Protocol.swift`) is plain TCP with
  `[UInt32 BE length][UInt8 type][payload]` frames. Every integer and float32
  is big-endian. Any language can speak it.
- **The whole iOS client** already targets iPad (`TARGETED_DEVICE_FAMILY: "1,2"`).
  It needs iPad layout polish, not a port. Laptop mode (Duo hinge) just never
  fires there.

What a Windows host needs to replace:

- **Capture + encode:** ScreenCaptureKit + VideoToolbox → e.g. Desktop
  Duplication API + Media Foundation H.264 (or NVENC/QuickSync). Send
  SPS/PPS as `videoConfig` before the first `videoFrame`, AVCC-framed.
- **Input:** `CGEvent` → `SendInput`. The Spaces/Mission Control shortcuts map
  to Win+Ctrl+←/→ and Win+Tab.
- **Focus detection** (auto keyboard): AX API → UI Automation
  (`IUIAutomation::GetFocusedElement`, check for the Value/Text pattern).
- **Transport security:** TLS 1.3 PSK with the pairing code as the key
  (`TLS_CHACHA20_POLY1305_SHA256`). Schannel has no external-PSK support, so use
  OpenSSL or similar on Windows. The PSK is the UTF-8 bytes of the pairing code
  and the PSK identity is `macremote` (see `Server.tlsOptions`).
- **Discovery:** Bonjour `_macremote._tcp` → DNS-SD/mDNS on Windows, or just
  type the IP in the client's manual-connect field.
