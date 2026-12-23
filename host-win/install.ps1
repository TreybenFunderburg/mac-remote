<#
.SYNOPSIS
Installs WinRemoteHost for the signed-in user.

.DESCRIPTION
1. Stops a running copy (only processes started from the install folder).
2. Copies the build to %LOCALAPPDATA%\WinRemoteHost\app (replacing the old copy)
   and puts uninstall.ps1 next to it.
3. Registers the logon task "WinRemoteHost": starts WinRemoteTray.exe when this
   user signs in, as this user, never elevated (RunLevel Limited), restarted every
   minute if it fails to start. The tray restarts the host itself after a crash.
4. Adds the inbound firewall rule "WinRemoteHost-Tailscale-In": TCP to the host's
   port, for WinRemoteHost.exe only, from Tailscale addresses only
   (100.64.0.0/10 and fd7a:115c:a1e0::/48).
5. Starts the task (unless -NoStart).

Steps 3-5 need administrator rights. Run from a normal PowerShell: Windows asks
once (UAC) and only those steps run elevated. Running it again is safe: every
step replaces what an earlier run made. -WhatIf shows every step and changes nothing.

Build first, from host-win:
  dotnet publish WinRemoteHost -c Release -o publish
  dotnet publish WinRemoteTray -c Release -o publish

.EXAMPLE
powershell -NoProfile -ExecutionPolicy Bypass -File .\install.ps1 -WhatIf
.EXAMPLE
powershell -NoProfile -ExecutionPolicy Bypass -File .\install.ps1 -Source C:\path\to\publish
#>
[CmdletBinding(SupportsShouldProcess = $true)]
param(
    # Folder holding WinRemoteHost.exe, WinRemoteTray.exe and their DLLs
    # (default: publish\ next to this script).
    [string]$Source,
    [ValidateRange(1, 65535)][int]$Port = 7788,
    # The account the task runs as; defaults to whoever runs this script.
    [string]$User = "$env:USERDOMAIN\$env:USERNAME",
    [switch]$NoStart,
    # Internal: set by the script itself for the elevated half.
    [switch]$ElevatedPart,
    [string]$AppDir,
    [string]$ElevatedLog
)

# The elevated half logs from its first line, so a failure is never silent
# (it runs hidden, and its exit code is all the normal half sees otherwise).
if ($ElevatedPart -and $ElevatedLog) {
    try { Start-Transcript -LiteralPath $ElevatedLog -Force -WhatIf:$false | Out-Null } catch { }
}

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 3

# Defaults are set here, not in param(): Windows PowerShell 5.1 leaves
# $PSScriptRoot empty in param() defaults when run with -File, and the old
# default (Join-Path $PSScriptRoot 'publish') made every elevated run exit 1
# during parameter binding, before it could write its log.
$ScriptDir = if ($PSScriptRoot) { $PSScriptRoot } else { Split-Path -Parent $MyInvocation.MyCommand.Path }
if (-not $Source) { $Source = Join-Path $ScriptDir 'publish' }
if (-not $AppDir) { $AppDir = Join-Path $env:LOCALAPPDATA 'WinRemoteHost\app' }

$TaskName = 'WinRemoteHost'
$RuleName = 'WinRemoteHost-Tailscale-In'
$TailscaleRanges = @('100.64.0.0/10', 'fd7a:115c:a1e0::/48')
$DefaultPort = 7788

function Step {
    # One change, shown by -WhatIf instead of done.
    [CmdletBinding(SupportsShouldProcess = $true)]
    param([string]$Target, [string]$Action, [scriptblock]$Do)
    if ($PSCmdlet.ShouldProcess($Target, $Action)) { & $Do }
}

function Test-Admin {
    $p = New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent())
    return $p.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Stop-Installed([string]$Dir) {
    # Exact paths only. The tray goes first: its exit closes the host's standard
    # input, so the host stops cleanly and releases any held keys.
    $found = $false
    foreach ($name in 'WinRemoteTray', 'WinRemoteHost') {
        $exe = Join-Path $Dir "$name.exe"
        foreach ($p in @(Get-Process -Name $name -ErrorAction SilentlyContinue | Where-Object { $_.Path -eq $exe })) {
            $found = $true
            Step "$name.exe (pid $($p.Id))" 'Stop the running copy' {
                if ($name -eq 'WinRemoteHost') { Wait-Process -Id $p.Id -Timeout 6 -ErrorAction SilentlyContinue }
                if (-not $p.HasExited) { Stop-Process -Id $p.Id -Force }
            }
        }
    }
    if (-not $found) { Write-Host "No running copy under $Dir." }
}

function Invoke-ElevatedPart {
    $trayExe = Join-Path $AppDir 'WinRemoteTray.exe'
    $hostExe = Join-Path $AppDir 'WinRemoteHost.exe'
    $taskArgs = if ($Port -ne $DefaultPort) { "--port $Port" } else { '' }

    $shown = if ($taskArgs) { "`"$trayExe`" $taskArgs" } else { "`"$trayExe`"" }
    Step "scheduled task \$TaskName" ("Register or replace: at logon of $User run $shown " +
        "as $User (interactive, not elevated); restart every 1 min if it fails, up to 999 times; no time limit") {
        $actionArgs = @{ Execute = $trayExe; WorkingDirectory = $AppDir }
        if ($taskArgs) { $actionArgs.Argument = $taskArgs }
        $action = New-ScheduledTaskAction @actionArgs
        $trigger = New-ScheduledTaskTrigger -AtLogOn -User $User
        $principal = New-ScheduledTaskPrincipal -UserId $User -LogonType Interactive -RunLevel Limited
        $settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -StartWhenAvailable `
            -ExecutionTimeLimit ([TimeSpan]::Zero) -RestartCount 999 -RestartInterval (New-TimeSpan -Minutes 1) `
            -MultipleInstances IgnoreNew
        Register-ScheduledTask -TaskName $TaskName -TaskPath '\' -Action $action -Trigger $trigger -Principal $principal `
            -Settings $settings -Force -Description 'WinRemoteHost tray and remote-control host (installed by install.ps1)' | Out-Null
    }

    Step "firewall rule $RuleName" ("Add or replace: allow inbound TCP $Port to `"$hostExe`" only from " +
        ($TailscaleRanges -join ', ') + ' (all profiles)') {
        Get-NetFirewallRule -Name $RuleName -ErrorAction SilentlyContinue | Remove-NetFirewallRule
        New-NetFirewallRule -Name $RuleName -DisplayName 'WinRemoteHost (Tailscale only)' `
            -Description 'Lets only Tailscale peers reach WinRemoteHost. Added by install.ps1; removed by uninstall.ps1.' `
            -Direction Inbound -Action Allow -Protocol TCP -LocalPort $Port -RemoteAddress $TailscaleRanges `
            -Program $hostExe -Profile Any -Enabled True | Out-Null
    }

    if (-not $NoStart) {
        Step "scheduled task \$TaskName" 'Start it now (as the user, not elevated)' { Start-ScheduledTask -TaskName $TaskName -TaskPath '\' }
    }
}

# --- the elevated half, started by the normal half below -------------------
if ($ElevatedPart) {
    $code = 0
    try { Invoke-ElevatedPart; Write-Host 'Elevated steps done.' }
    catch { Write-Host "FAILED: $($_.Exception.Message)"; $code = 1 }
    finally { if ($ElevatedLog) { try { Stop-Transcript | Out-Null } catch { } } }
    exit $code
}

# --- the normal half -------------------------------------------------------
$logDir = Join-Path (Split-Path $AppDir -Parent) 'logs'
$hostExeSrc = Join-Path $Source 'WinRemoteHost.exe'
$trayExeSrc = Join-Path $Source 'WinRemoteTray.exe'
foreach ($f in $hostExeSrc, $trayExeSrc) {
    if (-not (Test-Path -LiteralPath $f)) { throw "Missing $f. Build first (see Get-Help .\install.ps1) or pass -Source." }
}
Write-Host "Installing WinRemoteHost for $User"
Write-Host "  from   $Source"
Write-Host "  to     $AppDir"
Write-Host "  port   $Port (Tailscale and loopback only)"

# Warn about an old "Block" answer to Windows' firewall prompt: blocks win over allows.
$hostExe = Join-Path $AppDir 'WinRemoteHost.exe'
try {
    $blocks = @(Get-NetFirewallApplicationFilter -Program $hostExe -ErrorAction SilentlyContinue | Get-NetFirewallRule |
        Where-Object { $_.Direction -eq 'Inbound' -and $_.Action -eq 'Block' -and $_.Enabled -eq 'True' })
    foreach ($b in $blocks) { Write-Warning "Firewall rule '$($b.DisplayName)' blocks $hostExe and wins over the allow rule. Remove it in Windows Defender Firewall." }
} catch { Write-Verbose "Could not read firewall rules: $($_.Exception.Message)" }

Stop-Installed $AppDir

$files = @(Get-ChildItem -LiteralPath $Source -File)
Step $AppDir "Replace the app folder with $($files.Count) files from $Source, plus uninstall.ps1" {
    if (Test-Path -LiteralPath $AppDir) { Remove-Item -LiteralPath $AppDir -Recurse -Force }
    New-Item -ItemType Directory -Path $AppDir -Force | Out-Null
    foreach ($f in $files) { Copy-Item -LiteralPath $f.FullName -Destination $AppDir -Force }
    Copy-Item -LiteralPath (Join-Path $ScriptDir 'uninstall.ps1') -Destination $AppDir -Force
}
Step $logDir 'Create the log folder (host.log, install-elevated.log)' { New-Item -ItemType Directory -Path $logDir -Force | Out-Null }

if ($WhatIfPreference) {
    Write-Host 'These steps need administrator rights (one UAC prompt in a real run):'
    Invoke-ElevatedPart
} elseif (Test-Admin) {
    Invoke-ElevatedPart
} else {
    # Elevate only the task and firewall steps. A temporary copy of this script
    # is used because an elevated process may not see the folder it came from.
    $tmp = Join-Path $env:TEMP ('WinRemoteHost-install-' + [guid]::NewGuid().ToString('N') + '.ps1')
    $elevatedLog = Join-Path $logDir 'install-elevated.log'
    Copy-Item -LiteralPath $PSCommandPath -Destination $tmp
    $argList = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "`"$tmp`"", '-ElevatedPart',
        '-Port', $Port, '-User', "`"$User`"", '-AppDir', "`"$AppDir`"", '-ElevatedLog', "`"$elevatedLog`"")
    if ($NoStart) { $argList += '-NoStart' }
    Write-Host 'Asking for administrator rights (UAC) for the logon task and the firewall rule...'
    try {
        $p = Start-Process -FilePath powershell.exe -ArgumentList $argList -Verb RunAs -WindowStyle Hidden -Wait -PassThru
    } catch {
        Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue
        Write-Warning 'Administrator rights were not granted: the files are copied, but there is no logon task or firewall rule. Run install.ps1 again.'
        exit 2
    }
    Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue
    if (Test-Path -LiteralPath $elevatedLog) { Get-Content -LiteralPath $elevatedLog | Where-Object { $_ -notmatch '^\*{10}|^(Start|End) time|^(Username|RunAs User|Configuration Name|Machine|Host Application|Process ID|PSVersion|PSEdition|PSCompatibleVersions|BuildVersion|CLRVersion|WSManStackVersion|PSRemotingProtocolVersion|SerializationVersion|OS):|^Transcript ' } }
    if ($p.ExitCode -ne 0) { Write-Warning "The elevated steps failed (exit $($p.ExitCode)); see $elevatedLog."; exit 1 }
}

if ($WhatIfPreference) { Write-Host 'Dry run (-WhatIf): nothing was changed.' }
else {
    Write-Host 'Installed. The tray icon (WinRemoteHost) has "Show pairing QR" and "Quit".'
    Write-Host "Logs: $logDir. Remove with: $AppDir\uninstall.ps1"
}
