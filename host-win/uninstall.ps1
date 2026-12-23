<#
.SYNOPSIS
Removes what install.ps1 added for the signed-in user.

.DESCRIPTION
1. Stops the running copy (only processes started from the install folder).
2. Removes the logon task "WinRemoteHost" and the firewall rule
   "WinRemoteHost-Tailscale-In". This needs administrator rights: Windows asks
   once (UAC), and only if one of them exists.
3. Deletes %LOCALAPPDATA%\WinRemoteHost\app and the logs (keep them with -KeepLogs).
   The pairing identity (identity.dat) stays unless -RemoveIdentity, so a
   reinstall keeps every paired iPhone and iPad.

Running it again is safe: whatever is already gone is skipped. -WhatIf shows
every step and changes nothing.

.EXAMPLE
powershell -NoProfile -ExecutionPolicy Bypass -File .\uninstall.ps1 -WhatIf
#>
[CmdletBinding(SupportsShouldProcess = $true)]
param(
    [switch]$RemoveIdentity,
    [switch]$KeepLogs,
    # Internal: set by the script itself for the elevated half.
    [switch]$ElevatedPart,
    [string]$AppDir = (Join-Path $env:LOCALAPPDATA 'WinRemoteHost\app'),
    [string]$ElevatedLog
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 3

$TaskName = 'WinRemoteHost'
$RuleName = 'WinRemoteHost-Tailscale-In'

function Step {
    [CmdletBinding(SupportsShouldProcess = $true)]
    param([string]$Target, [string]$Action, [scriptblock]$Do)
    if ($PSCmdlet.ShouldProcess($Target, $Action)) { & $Do }
}

function Test-Admin {
    $p = New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent())
    return $p.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Get-InstalledTask { Get-ScheduledTask -TaskName $TaskName -TaskPath '\' -ErrorAction SilentlyContinue }
function Get-InstalledRule { Get-NetFirewallRule -Name $RuleName -ErrorAction SilentlyContinue }

function Invoke-ElevatedPart {
    if (Get-InstalledTask) {
        Step "scheduled task \$TaskName" 'Stop and remove it' {
            Stop-ScheduledTask -TaskName $TaskName -TaskPath '\' -ErrorAction SilentlyContinue
            Unregister-ScheduledTask -TaskName $TaskName -TaskPath '\' -Confirm:$false
        }
    } else { Write-Host "No scheduled task \$TaskName." }
    if (Get-InstalledRule) {
        Step "firewall rule $RuleName" 'Remove it' { Remove-NetFirewallRule -Name $RuleName }
    } else { Write-Host "No firewall rule $RuleName." }
}

if ($ElevatedPart) {
    if ($ElevatedLog) { Start-Transcript -LiteralPath $ElevatedLog -Force | Out-Null }
    $code = 0
    try { Invoke-ElevatedPart; Write-Host 'Elevated steps done.' }
    catch { Write-Host "FAILED: $($_.Exception.Message)"; $code = 1 }
    finally { if ($ElevatedLog) { Stop-Transcript | Out-Null } }
    exit $code
}

$root = Split-Path $AppDir -Parent
$logDir = Join-Path $root 'logs'
Write-Host "Removing WinRemoteHost from $root"

# 1. Exact paths only; the tray first, so the host stops cleanly on its own.
$found = $false
foreach ($name in 'WinRemoteTray', 'WinRemoteHost') {
    $exe = Join-Path $AppDir "$name.exe"
    foreach ($p in @(Get-Process -Name $name -ErrorAction SilentlyContinue | Where-Object { $_.Path -eq $exe })) {
        $found = $true
        Step "$name.exe (pid $($p.Id))" 'Stop it' {
            if ($name -eq 'WinRemoteHost') { Wait-Process -Id $p.Id -Timeout 6 -ErrorAction SilentlyContinue }
            if (-not $p.HasExited) { Stop-Process -Id $p.Id -Force }
        }
    }
}
if (-not $found) { Write-Host 'No running copy.' }

# 2. Task and firewall rule. A standard user may not be able to see the task,
# so the UAC prompt is skipped only when nothing at all is left.
$taskVisible = [bool](Get-InstalledTask)
$ruleVisible = [bool](Get-InstalledRule)
if ($WhatIfPreference -or (Test-Admin)) {
    Invoke-ElevatedPart
} elseif (-not $taskVisible -and -not $ruleVisible -and -not (Test-Path -LiteralPath $AppDir)) {
    Write-Host 'No task, firewall rule or app folder: nothing needs administrator rights.'
} else {
    $tmp = Join-Path $env:TEMP ('WinRemoteHost-uninstall-' + [guid]::NewGuid().ToString('N') + '.ps1')
    $elevatedLog = Join-Path $env:TEMP 'WinRemoteHost-uninstall-elevated.log'
    Copy-Item -LiteralPath $PSCommandPath -Destination $tmp
    $argList = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "`"$tmp`"", '-ElevatedPart',
        '-AppDir', "`"$AppDir`"", '-ElevatedLog', "`"$elevatedLog`"")
    Write-Host 'Asking for administrator rights (UAC) to remove the logon task and the firewall rule...'
    try {
        $p = Start-Process -FilePath powershell.exe -ArgumentList $argList -Verb RunAs -WindowStyle Hidden -Wait -PassThru
    } catch {
        Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue
        Write-Warning 'Administrator rights were not granted; nothing was removed. Run uninstall.ps1 again.'
        exit 2
    }
    Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue
    if (Test-Path -LiteralPath $elevatedLog) {
        Get-Content -LiteralPath $elevatedLog | Where-Object { $_ -match '^(No |Elevated|FAILED|What if)' }
        Remove-Item -LiteralPath $elevatedLog -Force -ErrorAction SilentlyContinue
    }
    if ($p.ExitCode -ne 0) { Write-Warning "The elevated steps failed (exit $($p.ExitCode)); files were left in place."; exit 1 }
}

# 3. Files. Never follows links: only these exact folders and file.
if ((Get-Location).ProviderPath -like "$root*") { Set-Location -LiteralPath $env:TEMP }   # a folder in use can't be deleted
if (Test-Path -LiteralPath $AppDir) {
    Step $AppDir 'Delete the app folder' { Remove-Item -LiteralPath $AppDir -Recurse -Force }
} else { Write-Host "No app folder $AppDir." }
if (-not $KeepLogs) {
    if (Test-Path -LiteralPath $logDir) { Step $logDir 'Delete the logs' { Remove-Item -LiteralPath $logDir -Recurse -Force } }
    else { Write-Host "No log folder $logDir." }
}
$identity = Join-Path $root 'identity.dat'
if ($RemoveIdentity) {
    if (Test-Path -LiteralPath $identity) {
        Step $identity 'Delete the pairing identity (every paired device must pair again)' { Remove-Item -LiteralPath $identity -Force }
    } else { Write-Host 'No pairing identity.' }
} elseif (Test-Path -LiteralPath $identity) {
    Write-Host "Kept the pairing identity ($identity); add -RemoveIdentity to delete it."
}
if ((Test-Path -LiteralPath $root) -and -not (Get-ChildItem -LiteralPath $root -Force)) {
    Step $root 'Delete the empty folder' { Remove-Item -LiteralPath $root -Force }
}

if ($WhatIfPreference) { Write-Host 'Dry run (-WhatIf): nothing was changed.' } else { Write-Host 'Removed.' }
