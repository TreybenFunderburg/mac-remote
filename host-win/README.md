# WinRemoteHost (Windows host, protocol v2)

C#/.NET 10 host for the MacRemote iOS client. See `../PLAN-windows-ipad-iphone.md`.

Status: **M1** (picture only). Desktop Duplication of the primary monitor →
D3D11 video processor (BGRA → NV12 on the GPU) → Media Foundation hardware
H.264 (NVIDIA's NVENC MFT) → AVCC `videoFrame`s, SPS/PPS as `videoConfig`,
exactly as `shared/Protocol.swift` defines them. Transport is protocol v2:
TLS 1.3 (Schannel) with a self-signed ECDSA P-256 certificate pinned by the
client, then a 256-bit key challenge. It listens only on Tailscale addresses
(100.64.0.0/10) and loopback. Input, focus, tray UI and the logon task come in
M2-M5.

## Build and run (on Windows)

```powershell
dotnet build host-win.slnx -c Release
.\WinRemoteHost\bin\Release\net10.0-windows\WinRemoteHost.exe --write-pairing $env:LOCALAPPDATA\WinRemoteHost\pairing.txt
```

The pairing link (`mrw2://host:7788?k=<key>&pin=<cert pin>`) contains the key.
Keep it private, never commit it, and delete the file once the device is paired.
`--repair` generates a new certificate and key, which revokes every paired
device. The identity is stored with DPAPI in `%LOCALAPPDATA%\WinRemoteHost`.

Options: `--fps 30`, `--mbps 6`, `--max-width 1920`, `--port 7788`,
`--loopback-only`, `--pair-host <name>` (host name written into the link),
`--constant-rate` (diagnostic: encode every interval even on an idle desktop).

The first time it listens on the Tailscale address, Windows Firewall asks
whether to allow it. Allow **private networks only** (Tailscale is a private
network on this PC), or let `install.ps1` (M5) create the tailnet-only rule.

## Probe

```powershell
.\Probe\bin\Release\net10.0-windows\Probe.exe 127.0.0.1 --pair pairing.txt --frames 60 --dump out.h264 --frame key.h264
.\Probe\...\Probe.exe 127.0.0.1 --pair pairing.txt --wrong-key     # expect helloFail and no video bytes
```

An idle desktop sends frames only when something changes; use `--seconds 10`
to report what arrives, or run the host with `--constant-rate` to measure
throughput.
