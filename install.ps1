# install.ps1 — service installer
# Run from an ELEVATED PowerShell:  powershell -ExecutionPolicy Bypass -File .\install.ps1
#
# What it does (in order):
#   1. Verifies elevation (service install is a no-go without it).
#   2. Stops any standalone instance of the engine so the supervised one owns the bench.
#   3. Copies the binary to a stable ProgramData location under a neutral
#      Windows-style service name (services must not live in user folders that
#      get cleaned or moved).
#   4. Firewall rule: inbound TCP 4000 — the engine's control panel port.
#      The existing web streamer on 8080 is NOT touched (explicitly checked).
#   5. Installs + starts the Windows service (auto-start, failure-restart ladder).
#      The service spawns the engine child on the active console desktop and
#      resurrects it within ~2 s if it is killed from Task Manager.
#
# Reboot behavior: service is AUTO_START with failure actions → PC restart
# brings the whole stack back with zero action.

$ErrorActionPreference = 'Stop'

# ── Neutral Windows-style naming ─────────────────────────────────────────
# Service + exe + folder look like ordinary system infrastructure, matching
# the naming convention Windows itself uses for background services.
$svcName    = 'SvcHostHub'
$dispName   = 'Service Host Hub'
$desc       = 'Provides background service hosting and supervision for system components.'
$port       = 4000
$srcExe     = Join-Path $PSScriptRoot 'Output\Release_x64\ServiceHub.WebService.exe'
$destDir    = Join-Path $env:ProgramData 'SvcHostHub'
$destExe    = Join-Path $destDir  'svchosthub.exe'

# ── 1. Elevation gate ────────────────────────────────────────────────────
$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()
           ).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $isAdmin) {
    Write-Host '[X] Run this script from an ELEVATED PowerShell (right-click -> Run as Administrator).' -ForegroundColor Red
    exit 1
}

if (-not (Test-Path $srcExe)) {
    Write-Host "[X] Build output not found: $srcExe" -ForegroundColor Red
    exit 1
}

# ── 2. Standalone instance down (supervised mode owns the engine now) ────
$running = Get-Process -Name 'ServiceHub.WebService' -ErrorAction SilentlyContinue
if ($running) {
    Write-Host '[*] Stopping standalone engine instance...'
    $running | Stop-Process -Force
    Start-Sleep -Seconds 2
}

# ── 3. Stable deployment location ────────────────────────────────────────
if (-not (Test-Path $destDir)) { New-Item -ItemType Directory -Path $destDir | Out-Null }
Copy-Item $srcExe $destExe -Force
Write-Host "[OK] Binary deployed: $destExe"

# ── 4. Firewall — open TCP 4000 only; 8080 streamer untouched ────────────
$existing8080 = Get-NetFirewallRule -ErrorAction SilentlyContinue |
    Get-NetFirewallPortFilter -ErrorAction SilentlyContinue |
    Where-Object { $_.LocalPort -eq 8080 }
if ($existing8080) {
    Write-Host '[OK] Port 8080 web streamer rules found — left untouched.'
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
    Write-Host '[*] Service already registered — removing old registration first...'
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
