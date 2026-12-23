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
5. Secure desktop (lock screen, UAC, Ctrl+Alt+Del; skip with -NoSecureDesktop):
   a. stops the "WinRemoteSecure" service if it is installed;
   b. makes %ProgramData%\WinRemoteHost owned by Administrators, full control for
      SYSTEM and Administrators, read-only for Users (one someone else made
      first is moved aside);
   c. copies the build to %ProgramFiles%\WinRemoteHost\secure (only
      administrators can change files there; the service runs them as SYSTEM);
   d. copies this user's pairing identity for the helper to
      %ProgramData%\WinRemoteHost\secure (SYSTEM and Administrators only);
   e. creates or updates the service: LocalSystem, Automatic (starts at boot,
      before anyone signs in), restarted if it fails;
   f. sets the policy value SoftwareSASGeneration (HKLM\SOFTWARE\Microsoft\
      Windows\CurrentVersion\Policies\System) so services may send
      Ctrl+Alt+Del, and only that value; the old value is recorded for
      uninstall.ps1;
   g. self-update (README-away.md): makes %ProgramData%\WinRemoteHost\update
      with staging\ (this user may write there; the ship step drops builds
      in it), work\ and backup\ (SYSTEM and Administrators only), writes
      secure\update.json (app folder, port, task) and copies the public half
      of this user's update signing key to secure\update-pub.pem. After this
      one elevated run, new builds install with no UAC prompt.
   h. -SignInScreen only: lets the helper serve the sign-in screen after a
      reboot, before anyone signs in (same port, same Tailscale-only firewall
      scope, for the Program Files copy of WinRemoteHost.exe). Off by default:
      without it the helper never listens on the network.
   The normal half also makes the update signing key, if there is none, in
   %LOCALAPPDATA%\WinRemoteHost\update-signing (this user and SYSTEM only).
6. Starts the task and the service (unless -NoStart).

Power tools and the Accounts page (optional; the logon task passes these to
the host):
  -PowerToolsConfig <file>  Windows path of power-tools.json (default: the
                            host looks in %LOCALAPPDATA%\WinRemoteHost)
  -AccountsHelper <path>    Linux path of cwb-accounts in WSL, for example
                            /home/<user>/.local/lib/cwb-remote/cwb-accounts
  -AccountsConfig <path>    Linux path of its accounts.json (default: the
                            helper's own default)
  -WslDistro <name>         the WSL distro for the helper (default Ubuntu)

Steps 3-6 need administrator rights. Run from a normal PowerShell: Windows asks
once (UAC) and only those steps run elevated. Running it again is safe: every
step replaces what an earlier run made. -WhatIf shows every step and changes nothing.

Build first, from host-win:
  dotnet publish WinRemoteHost -c Release -o publish
  dotnet publish WinRemoteTray -c Release -o publish
  dotnet publish WinRemoteSvc -c Release -o publish

.EXAMPLE
powershell -NoProfile -ExecutionPolicy Bypass -File .\install.ps1 -WhatIf
.EXAMPLE
powershell -NoProfile -ExecutionPolicy Bypass -File .\install.ps1 -Source C:\path\to\publish
.EXAMPLE
powershell -NoProfile -ExecutionPolicy Bypass -File .\install.ps1 -AccountsHelper /home/me/.local/lib/cwb-remote/cwb-accounts -AccountsConfig /home/me/.config/cwb-remote/accounts.json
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
    # Leave out the secure-desktop service (lock screen and UAC unreachable).
    [switch]$NoSecureDesktop,
    # Let the helper serve the sign-in screen after a reboot (see 5g).
    [switch]$SignInScreen,
    # Power tools settings file (Windows path); see "Power tools" above.
    [string]$PowerToolsConfig,
    # Accounts page: the WSL helper and its config (Linux paths).
    [string]$AccountsHelper,
    [string]$AccountsConfig,
    [string]$WslDistro,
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

# The host options the logon task passes on. Values are checked so they can
# be written into the task's argument string with plain double quotes.
function Get-HostArgs {
    $list = @()
    if ($Port -ne $DefaultPort) { $list += '--port', "$Port" }
    if ($PowerToolsConfig) {
        if ($PowerToolsConfig -match '["%]' -or -not [IO.Path]::IsPathRooted($PowerToolsConfig)) { throw "-PowerToolsConfig must be a full Windows path without quotes or %." }
        $list += '--power-tools', $PowerToolsConfig
    }
    foreach ($pair in @(@('--accounts-helper', $AccountsHelper), @('--accounts-config', $AccountsConfig))) {
        if (-not $pair[1]) { continue }
        if ($pair[1] -notmatch '^/[A-Za-z0-9._/+-]+$') { throw "$($pair[0]) must be a Linux path (letters, digits, . _ / + -)." }
        $list += $pair[0], $pair[1]
    }
    if ($AccountsConfig -and -not $AccountsHelper) { throw '-AccountsConfig needs -AccountsHelper.' }
    if ($WslDistro) {
        if ($WslDistro -notmatch '^[A-Za-z0-9._-]{1,64}$') { throw '-WslDistro must be a distro name (letters, digits, . _ -).' }
        $list += '--wsl-distro', $WslDistro
    }
    return ,$list
}

function Join-TaskArgs([string[]]$List) {
    ($List | ForEach-Object { if ($_ -match '\s') { "`"$_`"" } else { $_ } }) -join ' '
}

$TaskName = 'WinRemoteHost'
$RuleName = 'WinRemoteHost-Tailscale-In'
$TailscaleRanges = @('100.64.0.0/10', 'fd7a:115c:a1e0::/48')
$DefaultPort = 7788

$ServiceName = 'WinRemoteSecure'
$SecureDir = Join-Path $env:ProgramFiles 'WinRemoteHost\secure'
$DataDir = Join-Path $env:ProgramData 'WinRemoteHost'
$DataSecureDir = Join-Path $DataDir 'secure'
$SasKey = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Policies\System'
$SasName = 'SoftwareSASGeneration'
$SasRecord = Join-Path $DataDir 'sas-policy-before.txt'
$SignInRuleName = 'WinRemoteSecure-Tailscale-In'
# Owner Administrators; SYSTEM and Administrators full control; Users read; not inherited.
$DataDirSddl = 'O:BAG:SYD:P(A;OICI;FA;;;SY)(A;OICI;FA;;;BA)(A;OICI;0x1200a9;;;BU)'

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
    $taskArgs = Join-TaskArgs (Get-HostArgs)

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

    if (-not $NoSecureDesktop) { Invoke-SecureDesktopPart }

    if (-not $NoStart) {
        Step "scheduled task \$TaskName" 'Start it now (as the user, not elevated)' { Start-ScheduledTask -TaskName $TaskName -TaskPath '\' }
        if (-not $NoSecureDesktop) {
            Step "service $ServiceName" 'Start it now' { Start-Service -Name $ServiceName }
        }
    }
}

function Invoke-SecureDesktopPart {
    $svcExe = Join-Path $SecureDir 'WinRemoteSvc.exe'
    $helperExe = Join-Path $SecureDir 'WinRemoteHost.exe'
    $svc = Get-Service -Name $ServiceName -ErrorAction SilentlyContinue

    if ($svc -and $svc.Status -ne 'Stopped') {
        Step "service $ServiceName" 'Stop it so its files can be replaced (it ends its helper)' {
            Stop-Service -Name $ServiceName -Force
            (Get-Service -Name $ServiceName).WaitForStatus('Stopped', [TimeSpan]::FromSeconds(15))
        }
    }

    Step $DataDir 'Create or secure: owner Administrators; SYSTEM and Administrators full control, Users read only' {
        # Users may create folders in ProgramData. One made by someone other than
        # Administrators or SYSTEM could hold links the service would write
        # through, so it is moved aside (a rename never follows links) and a
        # fresh one is made.
        if (Test-Path -LiteralPath $DataDir) {
            $owner = (Get-Acl -LiteralPath $DataDir).GetOwner([Security.Principal.SecurityIdentifier]).Value
            if ($owner -notin @('S-1-5-32-544', 'S-1-5-18')) {
                $aside = "$DataDir.untrusted-" + (Get-Date -Format 'yyyyMMdd-HHmmss')
                Rename-Item -LiteralPath $DataDir -NewName (Split-Path $aside -Leaf)
                Write-Warning "$DataDir was owned by $owner, not Administrators; moved it to $aside."
            }
        }
        if (-not (Test-Path -LiteralPath $DataDir)) { New-Item -ItemType Directory -Path $DataDir | Out-Null }
        $acl = Get-Acl -LiteralPath $DataDir
        $acl.SetSecurityDescriptorSddlForm($DataDirSddl)
        Set-Acl -LiteralPath $DataDir -AclObject $acl
    }

    $files = @(Get-ChildItem -LiteralPath $Source -File | Where-Object { $_.Name -notlike 'WinRemoteTray.*' })
    Step $SecureDir "Replace with $($files.Count) files from $Source (service and helper; administrators-only folder)" {
        if (Test-Path -LiteralPath $SecureDir) { Remove-Item -LiteralPath $SecureDir -Recurse -Force }
        New-Item -ItemType Directory -Path $SecureDir -Force | Out-Null
        foreach ($f in $files) { Copy-Item -LiteralPath $f.FullName -Destination $SecureDir -Force }
    }

    Step (Join-Path $DataSecureDir 'identity.dat') "Copy $User's pairing identity for the helper (SYSTEM and Administrators only)" {
        & $helperExe --provision-secure
        if ($LASTEXITCODE -ne 0) { throw "--provision-secure failed (exit $LASTEXITCODE). Start the host once as $User first so it has an identity." }
    }

    $config = if ($SignInScreen) { 'signin-listener=1' } else { 'signin-listener=0' }
    Step (Join-Path $DataSecureDir 'config.txt') "Write '$config'" {
        Set-Content -LiteralPath (Join-Path $DataSecureDir 'config.txt') -Value $config -Encoding ASCII
    }

    Invoke-UpdatePart

    $bin = "`"$svcExe`""
    if ($svc) {
        Step "service $ServiceName" "Update: runs $bin as LocalSystem, Automatic (at boot, before sign-in)" {
            $cim = Get-CimInstance -ClassName Win32_Service -Filter "Name='$ServiceName'"
            $r = Invoke-CimMethod -InputObject $cim -MethodName Change -Arguments @{ PathName = $bin; StartMode = 'Automatic'; StartName = 'LocalSystem' }
            if ($r.ReturnValue -ne 0) { throw "Win32_Service.Change returned $($r.ReturnValue)" }
        }
    } else {
        Step "service $ServiceName" "Create: runs $bin as LocalSystem, Automatic (at boot, before sign-in)" {
            New-Service -Name $ServiceName -BinaryPathName $bin -DisplayName 'CWB Remote secure desktop' -StartupType Automatic `
                -Description 'Lets a paired iPhone or iPad see and use the lock screen, UAC prompts and Ctrl+Alt+Del. Added by install.ps1; removed by uninstall.ps1.' | Out-Null
        }
    }
    Step "service $ServiceName" 'Restart it 5, 10, then 60 s after a failure (counts reset daily)' {
        & sc.exe failure $ServiceName reset= 86400 actions= restart/5000/restart/10000/restart/60000 | Out-Null
        if ($LASTEXITCODE -ne 0) { throw "sc.exe failure exited $LASTEXITCODE" }
    }

    # SoftwareSASGeneration: 0 none, 1 services, 2 Ease of Access apps, 3 both.
    $cur = (Get-ItemProperty -LiteralPath $SasKey -Name $SasName -ErrorAction SilentlyContinue)
    $before = if ($cur) { [int]$cur.$SasName } else { $null }
    $want = if ($null -eq $before) { 1 } else { $before -bor 1 }
    if ($before -eq $want) {
        Write-Host "$SasName is already $before (services may send Ctrl+Alt+Del); unchanged."
    } else {
        $was = if ($null -eq $before) { 'not set' } else { "$before" }
        Step "$SasKey\$SasName" "Set to $want (was $was) so the service may send Ctrl+Alt+Del; record the old value in $SasRecord" {
            if (-not (Test-Path -LiteralPath $SasRecord)) {
                Set-Content -LiteralPath $SasRecord -Value $(if ($null -eq $before) { 'absent' } else { "$before" }) -Encoding ASCII
            }
            New-ItemProperty -LiteralPath $SasKey -Name $SasName -PropertyType DWord -Value $want -Force | Out-Null
        }
    }

    if ($SignInScreen) {
        Step "firewall rule $SignInRuleName" ("Add or replace: allow inbound TCP $Port to `"$helperExe`" only from " +
            ($TailscaleRanges -join ', ') + ' (sign-in screen after a reboot)') {
            Get-NetFirewallRule -Name $SignInRuleName -ErrorAction SilentlyContinue | Remove-NetFirewallRule
            New-NetFirewallRule -Name $SignInRuleName -DisplayName 'CWB Remote sign-in screen (Tailscale only)' `
                -Description 'Lets only Tailscale peers reach the secure-desktop helper before anyone signs in. Added by install.ps1 -SignInScreen.' `
                -Direction Inbound -Action Allow -Protocol TCP -LocalPort $Port -RemoteAddress $TailscaleRanges `
                -Program $helperExe -Profile Any -Enabled True | Out-Null
        }
    } elseif (Get-NetFirewallRule -Name $SignInRuleName -ErrorAction SilentlyContinue) {
        Step "firewall rule $SignInRuleName" 'Remove it (no -SignInScreen this time)' { Remove-NetFirewallRule -Name $SignInRuleName }
    }
}

function Invoke-UpdatePart {
    # Self-update (README-away.md). update\ inherits the data folder's rights
    # (SYSTEM and Administrators full, Users read); staging\ adds Modify for
    # the installing user only.
    $updateDir = Join-Path $DataDir 'update'
    $staging = Join-Path $updateDir 'staging'
    Step $updateDir "Create staging\ ($User may write), work\ and backup\ (SYSTEM and Administrators only)" {
        foreach ($d in @($updateDir, $staging, (Join-Path $updateDir 'work'), (Join-Path $updateDir 'backup'))) {
            if (-not (Test-Path -LiteralPath $d)) { New-Item -ItemType Directory -Path $d | Out-Null }
        }
        $acl = Get-Acl -LiteralPath $staging
        $rule = New-Object Security.AccessControl.FileSystemAccessRule($User, 'Modify', 'ContainerInherit,ObjectInherit', 'None', 'Allow')
        $acl.SetAccessRule($rule)
        Set-Acl -LiteralPath $staging -AclObject $acl
    }
    Step (Join-Path $DataSecureDir 'update.json') "Write the app folder ($AppDir), port $Port and task name for the updater" {
        $cfg = [ordered]@{ appDir = $AppDir; port = $Port; task = $TaskName }
        Set-Content -LiteralPath (Join-Path $DataSecureDir 'update.json') -Value ($cfg | ConvertTo-Json) -Encoding ASCII
    }
    $pub = Join-Path (Split-Path $AppDir -Parent) 'update-signing\update-pub.pem'
    if (Test-Path -LiteralPath $pub) {
        Step (Join-Path $DataSecureDir 'update-pub.pem') "Copy the public update key from $pub" {
            Copy-Item -LiteralPath $pub -Destination (Join-Path $DataSecureDir 'update-pub.pem') -Force
        }
    } else {
        Write-Warning "No update signing key at $pub; self-update stays off until install.ps1 runs again."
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
$needed = @($hostExeSrc, $trayExeSrc)
if (-not $NoSecureDesktop) { $needed += (Join-Path $Source 'WinRemoteSvc.exe') }
foreach ($f in $needed) {
    if (-not (Test-Path -LiteralPath $f)) { throw "Missing $f. Build first (see Get-Help .\install.ps1) or pass -Source." }
}
Write-Host "Installing WinRemoteHost for $User"
Write-Host "  from   $Source"
Write-Host "  to     $AppDir"
$hostArgs = Get-HostArgs   # fails here, before anything changes, on a bad value
Write-Host "  port   $Port (Tailscale and loopback only)"
if ($hostArgs.Count) { Write-Host "  host options  $(Join-TaskArgs $hostArgs)" }
if (-not $NoSecureDesktop) {
    $extra = if ($SignInScreen) { ', with the sign-in screen listener' } else { ', no network listener' }
    Write-Host "  secure desktop: service $ServiceName in $SecureDir$extra"
}

# Warn about an old "Block" answer to Windows' firewall prompt: blocks win over allows.
$hostExe = Join-Path $AppDir 'WinRemoteHost.exe'
try {
    $blocks = @(Get-NetFirewallApplicationFilter -Program $hostExe -ErrorAction SilentlyContinue | Get-NetFirewallRule |
        Where-Object { $_.Direction -eq 'Inbound' -and $_.Action -eq 'Block' -and $_.Enabled -eq 'True' })
    foreach ($b in $blocks) { Write-Warning "Firewall rule '$($b.DisplayName)' blocks $hostExe and wins over the allow rule. Remove it in Windows Defender Firewall." }
} catch { Write-Verbose "Could not read firewall rules: $($_.Exception.Message)" }

Stop-Installed $AppDir

$files = @(Get-ChildItem -LiteralPath $Source -File | Where-Object { $_.Name -notlike 'WinRemoteSvc.*' })
Step $AppDir "Replace the app folder with $($files.Count) files from $Source, plus uninstall.ps1" {
    if (Test-Path -LiteralPath $AppDir) { Remove-Item -LiteralPath $AppDir -Recurse -Force }
    New-Item -ItemType Directory -Path $AppDir -Force | Out-Null
    foreach ($f in $files) { Copy-Item -LiteralPath $f.FullName -Destination $AppDir -Force }
    Copy-Item -LiteralPath (Join-Path $ScriptDir 'uninstall.ps1') -Destination $AppDir -Force
}
Step $logDir 'Create the log folder (host.log, install-elevated.log)' { New-Item -ItemType Directory -Path $logDir -Force | Out-Null }
if (-not $NoSecureDesktop) {
    Step (Join-Path (Split-Path $AppDir -Parent) 'update-signing') 'Make the update signing key if there is none (this user and SYSTEM only)' {
        & (Join-Path $AppDir 'WinRemoteHost.exe') --update-keygen
        if ($LASTEXITCODE -ne 0) { Write-Warning "--update-keygen exited $LASTEXITCODE; self-update stays off." }
    }
}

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
        '-Port', $Port, '-User', "`"$User`"", '-AppDir', "`"$AppDir`"", '-ElevatedLog', "`"$elevatedLog`"",
        '-Source', "`"$Source`"")
    if ($NoStart) { $argList += '-NoStart' }
    if ($NoSecureDesktop) { $argList += '-NoSecureDesktop' }
    if ($SignInScreen) { $argList += '-SignInScreen' }
    if ($PowerToolsConfig) { $argList += '-PowerToolsConfig', "`"$PowerToolsConfig`"" }
    if ($AccountsHelper) { $argList += '-AccountsHelper', $AccountsHelper }
    if ($AccountsConfig) { $argList += '-AccountsConfig', $AccountsConfig }
    if ($WslDistro) { $argList += '-WslDistro', $WslDistro }
    Write-Host 'Asking for administrator rights (UAC) for the logon task, the firewall rule and the secure-desktop service...'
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
    Write-Host 'Installed. The tray icon (a monitor with a red pointer, under ^ next to the clock) has "Show pairing QR" and "Quit".'
    Write-Host "Logs: $logDir. Remove with: $AppDir\uninstall.ps1"
}
