# install.ps1 - service installer (one-command client setup)
# Client runs one PowerShell line (see SETUP.md). This script:
#   0. Self-elevates (relaunches itself with Run As Administrator).
#   1. Finds the engine exe next to the script (svchosthub.exe /
#      ServiceHub.WebService.exe), or the repo build output if run locally.
#   2. Stops any standalone instance so the supervised one owns the bench.
#   3. Copies the binary to a stable ProgramData location under a neutral
#      Windows-style service name.
#   4. Firewall rule: inbound TCP 4000. Port 8080 streamer is untouched.
#   5. Installs + starts the Windows service (auto-start, failure-restart ladder).
#      The service spawns the engine child on the active console desktop and
#      resurrects it within ~2 s if it is killed from Task Manager.
#
# Reboot behavior: service is AUTO_START with failure actions → PC restart
# brings the whole stack back with zero action.

param(
    [string]$ExePath = '',
    [switch]$Elevated
)

$ErrorActionPreference = 'Stop'

# ── 0. Self-elevation ────────────────────────────────────────────────────
# A service install needs Administrator. If the caller is not elevated,
# relaunch this exact script in an elevated window and wait for it.
$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()
           ).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $isAdmin -and -not $Elevated) {
    $self = $PSCommandPath
    $argList = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "`"$self`"", '-Elevated')
    if ($ExePath) { $argList += @('-ExePath', "`"$ExePath`"") }
    Write-Host '[*] Elevating to Administrator (accept the UAC prompt)...'
    $p = Start-Process powershell -Verb RunAs -ArgumentList $argList -PassThru -Wait
    exit $p.ExitCode
}

# ── Neutral Windows-style naming ─────────────────────────────────────────
# Service + exe + folder look like ordinary system infrastructure, matching
# the naming convention Windows itself uses for background services.
$svcName    = 'SvcHostHub'
$dispName   = 'Service Host Hub'
$desc       = 'Provides background service hosting and supervision for system components.'
$port       = 4000
$destDir    = Join-Path $env:ProgramData 'SvcHostHub'
$destExe    = Join-Path $destDir  'svchosthub.exe'

# ── 1. Locate the engine exe ─────────────────────────────────────────────
# Client layout: install.ps1 + svchosthub.exe uploaded to GitHub and both
# downloaded into the same folder. Repo layout: Output\Release_x64\...
$srcExe = ''
if ($ExePath) {
    if (Test-Path $ExePath) { $srcExe = (Resolve-Path $ExePath).Path }
    else { Write-Host "[X] -ExePath not found: $ExePath" -ForegroundColor Red; exit 1 }
}
else {
    $candidates = @(
        (Join-Path $PSScriptRoot 'svchosthub.exe'),
        (Join-Path $PSScriptRoot 'ServiceHub.WebService.exe'),
        (Join-Path (Get-Location) 'svchosthub.exe'),
        (Join-Path (Get-Location) 'ServiceHub.WebService.exe'),
        (Join-Path $PSScriptRoot 'Output\Release_x64\svchosthub.exe'),
        (Join-Path $PSScriptRoot 'Output\Release_x64\ServiceHub.WebService.exe')
    )
    foreach ($c in $candidates) {
        if (Test-Path $c) { $srcExe = (Resolve-Path $c).Path; break }
    }
}
if (-not $srcExe) {
    Write-Host '[X] Engine exe not found. Place svchosthub.exe next to install.ps1, or pass -ExePath <file>.' -ForegroundColor Red
    exit 1
}
Write-Host "[OK] Engine exe: $srcExe"

# ── 2. Existing install down (ONLY this app's process names; nothing else) ──
# Order matters: stop the supervisor first, then kill its child engine so the
# exe file lock is released before we copy. We match EXACT image names only -
# svchosthub / ServiceHub.WebService - so the separate web streamer on 8080
# (whatever its exe is called) is never touched.
$svc = Get-Service -Name $svcName -ErrorAction SilentlyContinue
if ($svc -and $svc.Status -ne 'Stopped') {
    Write-Host '[*] Stopping existing service supervisor...'
    Stop-Service -Name $svcName -Force -ErrorAction SilentlyContinue
    Start-Sleep -Seconds 2
}
$mine = Get-Process -Name 'svchosthub', 'ServiceHub.WebService' -ErrorAction SilentlyContinue
if ($mine) {
    Write-Host '[*] Stopping running engine process(es)...'
    $mine | Stop-Process -Force -ErrorAction SilentlyContinue
    Start-Sleep -Seconds 2
}

# ── 3. Stable deployment location ────────────────────────────────────────
if (-not (Test-Path $destDir)) { New-Item -ItemType Directory -Path $destDir | Out-Null }
# Copy with retry: a just-killed process can hold the image for a moment.
$copied = $false
for ($i = 0; $i -lt 15; $i++) {
    try {
        Copy-Item $srcExe $destExe -Force -ErrorAction Stop
        $copied = $true
        break
    }
    catch {
        Start-Sleep -Milliseconds 800
    }
}
if (-not $copied) {
    Write-Host "[X] Could not replace $destExe - a process is still holding it. Close it and re-run." -ForegroundColor Red
    exit 1
}
Write-Host "[OK] Binary deployed: $destExe"

# ── 4. Firewall - open TCP 4000 only; 8080 streamer untouched ────────────
$existing8080 = Get-NetFirewallRule -ErrorAction SilentlyContinue |
    Get-NetFirewallPortFilter -ErrorAction SilentlyContinue |
    Where-Object { $_.LocalPort -eq 8080 }
if ($existing8080) {
    Write-Host '[OK] Port 8080 web streamer rules found - left untouched.'
}

$rule = Get-NetFirewallRule -DisplayName 'Service Host Hub (TCP 4000)' -ErrorAction SilentlyContinue
if (-not $rule) {
    New-NetFirewallRule -DisplayName 'Service Host Hub (TCP 4000)' `
        -Direction Inbound -Protocol TCP -LocalPort $port `
        -Action Allow -Profile Any | Out-Null
    Write-Host "[OK] Firewall rule added: inbound TCP $port"
}
else {
    Write-Host "[OK] Firewall rule for TCP $port already present."
}

# ── 5. Service install ───────────────────────────────────────────────────
$existing = Get-Service -Name $svcName -ErrorAction SilentlyContinue
if ($existing) {
    Write-Host '[*] Service already registered - removing old registration first...'
    Stop-Service -Name $svcName -Force -ErrorAction SilentlyContinue
    Start-Sleep -Seconds 2
    sc.exe delete $svcName | Out-Null
    Start-Sleep -Seconds 1
}

sc.exe create $svcName binPath= "`"$destExe`" --service" start= auto DisplayName= $dispName | Out-Null
if ($LASTEXITCODE -ne 0) { Write-Host '[X] sc.exe create failed.' -ForegroundColor Red; exit 1 }

# Failure ladder: any crash of the service itself restarts it (5s/10s/30s).
sc.exe failure $svcName reset= 86400 actions= restart/5000/restart/10000/restart/30000 | Out-Null
sc.exe description $svcName $desc | Out-Null

Start-Service -Name $svcName
Start-Sleep -Seconds 3

$svc = Get-Service -Name $svcName
if ($svc.Status -eq 'Running') {
    Write-Host "[OK] Service '$svcName' is RUNNING."
    Write-Host '     Panel:      http://localhost:4000'
    Write-Host '     Web streamer (8080): untouched.'
    Write-Host ''
    Write-Host '  - Kill the child exe in Task Manager -> it respawns in ~2 s.'
    Write-Host '  - PC restart -> everything comes back automatically (auto-start).'
    Write-Host '  - To stop everything for real: panel Exit button, or'
    Write-Host "      Stop-Service $svcName"
    Write-Host '  - To uninstall: powershell -ExecutionPolicy Bypass -File .\uninstall.ps1'
}
else {
    Write-Host "[!] Service registered but status is: $($svc.Status). Check services.msc -> $svcName" -ForegroundColor Yellow
}
