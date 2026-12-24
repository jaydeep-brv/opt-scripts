# verify-heartbeat.ps1 — self-contained Windows heartbeat sanity check.
#
# Fires ONE heartbeat through the installed wrapper (the exact path the Scheduled
# Task uses) and reports PASS/FAIL by reading the result. The wrapper loads the
# env file and runs heartbeat.py, truncating its logs each run, so the log we
# read reflects only this fire. Read-only apart from bumping the heartbeat seq
# counter — exactly what a normal scheduled fire does.
#
# Usage:
#   powershell -NoProfile -ExecutionPolicy Bypass -File verify-heartbeat.ps1
[CmdletBinding()]
param()
$ErrorActionPreference = 'Stop'

$StateDir = Join-Path $env:LOCALAPPDATA 'panoptix-capture'
$EnvFile  = Join-Path $env:APPDATA    'panoptix-capture\heartbeat.env'
$Wrapper  = Join-Path $StateDir 'panoptix-heartbeat.ps1'
$LogDir   = Join-Path $StateDir 'logs'
$ErrLog   = Join-Path $LogDir 'heartbeat.err.log'
$OutLog   = Join-Path $LogDir 'heartbeat.out.log'
$TaskName = '\Panoptix\Heartbeat'

function Fail($m) { Write-Host "[FAIL] $m" -ForegroundColor Red; exit 1 }

Write-Host "== Panoptix heartbeat verify =="
Write-Host "  state dir : $StateDir"
Write-Host "  env file  : $EnvFile"
Write-Host "  wrapper   : $Wrapper"
Write-Host ""

if (-not (Test-Path -LiteralPath $EnvFile)) {
    Fail "env file missing — run deploy-heartbeat.ps1 (operator) or setup-dev.ps1 (dev) first."
}
if (-not (Test-Path -LiteralPath $Wrapper)) {
    Fail "wrapper missing — the daemon is not installed. Run deploy-heartbeat.ps1 / setup-dev.ps1."
}

Write-Host "  env file contents (secret redacted):"
Get-Content -LiteralPath $EnvFile | ForEach-Object {
    $t = $_.Trim()
    if ($t -eq '' -or $t.StartsWith('#') -or -not $t.Contains('=')) { return }
    if ($t -match '^\s*PANOPTIX_KEY_SECRET\s*=') { Write-Host "    PANOPTIX_KEY_SECRET=<redacted>" }
    else { Write-Host "    $t" }
}
Write-Host ""

Write-Host "  firing the wrapper once..."
& powershell.exe -NoProfile -ExecutionPolicy Bypass -File $Wrapper
$rc = $LASTEXITCODE

$err = ''
if (Test-Path -LiteralPath $ErrLog) { $err = (Get-Content -Raw -LiteralPath $ErrLog) }
$out = ''
if (Test-Path -LiteralPath $OutLog) { $out = (Get-Content -Raw -LiteralPath $OutLog) }

# Show the registered Scheduled Task's last result, if present (informational).
try {
    $info = Get-ScheduledTaskInfo -TaskName $TaskName -ErrorAction Stop
    Write-Host ("  scheduled task : LastRunTime={0}  LastTaskResult={1}" -f $info.LastRunTime, $info.LastTaskResult)
} catch {
    Write-Host "  scheduled task : (not registered — run install.ps1 / deploy-heartbeat.ps1 to schedule it)"
}
Write-Host ""

if ($err -match '401') {
    Fail "HTTP 401 — key not recognized. Check PANOPTIX_KEY_ID/SECRET against the server key store.`n--- stderr ---`n$err"
}
if ($err -match 'transport error|URLError|getaddrinfo|timed out|Failed to send|Name or service') {
    Fail "transport/network error reaching the heartbeat endpoint:`n--- stderr ---`n$err"
}
if ([string]::IsNullOrWhiteSpace($err)) {
    Write-Host "[PASS] heartbeat accepted (HTTP 204 — err.log is empty, wrapper exit=$rc)." -ForegroundColor Green
    if (-not [string]::IsNullOrWhiteSpace($out)) { Write-Host "  stdout: $($out.Trim())" }
    exit 0
}

Write-Host "[WARN] wrapper exit=$rc with unexpected stderr:" -ForegroundColor Yellow
Write-Host $err
exit 2
