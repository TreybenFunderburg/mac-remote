<#
.SYNOPSIS
Stages a new build for the WinRemoteSecure service to install, with no UAC prompt.

.DESCRIPTION
The ship step's last move (README-away.md, "Self-update"). Runs as the signed-in
user, never elevated:
1. checks that -Source holds WinRemoteHost.exe, WinRemoteTray.exe and
   WinRemoteSvc.exe (a dotnet publish of all three into one folder);
2. runs that build's WinRemoteHost.exe --stage-update, which signs a SHA-256
   manifest with this user's update key (%LOCALAPPDATA%\WinRemoteHost\
   update-signing, made by install.ps1) and writes
   %ProgramData%\WinRemoteHost\update\staging\{files\, manifest.json, manifest.sig};
3. waits up to 3 minutes for the service's verdict in
   %ProgramData%\WinRemoteHost\update\status.json and prints it.

The service checks the signature and every hash, stops the tray and host,
installs the build into the app folder and its own folder, starts them, and
rolls back by itself if the host does not answer within 60 s.

The first install still needs one elevated run of install.ps1 (it creates the
staging folder, the service's update settings and copies the public key).

.EXAMPLE
powershell -NoProfile -ExecutionPolicy Bypass -File .\tools\stage-update.ps1 -Source C:\path\to\publish -Version 1.4.0
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)][string]$Source,
    [Parameter(Mandatory = $true)][ValidatePattern('^[0-9A-Za-z][0-9A-Za-z.+-]{0,39}$')][string]$Version,
    [ValidateRange(0, 600)][int]$WaitSeconds = 180
)
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 3

$Source = (Resolve-Path -LiteralPath $Source).ProviderPath
foreach ($f in 'WinRemoteHost.exe', 'WinRemoteTray.exe', 'WinRemoteSvc.exe') {
    if (-not (Test-Path -LiteralPath (Join-Path $Source $f))) { throw "Missing $f in $Source (publish WinRemoteHost, WinRemoteTray and WinRemoteSvc into one folder)." }
}
$statusPath = Join-Path $env:ProgramData 'WinRemoteHost\update\status.json'
$before = if (Test-Path -LiteralPath $statusPath) { (Get-Item -LiteralPath $statusPath).LastWriteTimeUtc } else { [DateTime]::MinValue }

& (Join-Path $Source 'WinRemoteHost.exe') --stage-update $Source --update-version $Version
if ($LASTEXITCODE -ne 0) { throw "Staging failed (exit $LASTEXITCODE)." }
if ($WaitSeconds -eq 0) { Write-Host 'Staged; not waiting for the service.'; exit 0 }

Write-Host "Waiting up to $WaitSeconds s for the WinRemoteSecure service to install version $Version..."
$deadline = (Get-Date).AddSeconds($WaitSeconds)
while ((Get-Date) -lt $deadline) {
    Start-Sleep -Seconds 5
    if (-not (Test-Path -LiteralPath $statusPath)) { continue }
    if ((Get-Item -LiteralPath $statusPath).LastWriteTimeUtc -le $before) { continue }
    $st = Get-Content -LiteralPath $statusPath -Raw | ConvertFrom-Json
    # A refusal (bad signature, changed file) may carry no version.
    if (-not $st.last) { continue }
    if ($st.last.result -ne 'refused' -and $st.last.version -ne $Version) { continue }
    Write-Host "Result: $($st.last.result): $($st.last.detail)"
    if ($st.last.result -eq 'applied') { exit 0 } else { exit 1 }
}
Write-Warning "No verdict within $WaitSeconds s. Is the WinRemoteSecure service installed and running? See $statusPath."
exit 2
