# test-send-turn.ps1 — self-contained Windows capture-hook sanity check.
#
# Feeds a synthetic "Stop" hook payload to the installed send-turn.py and reports
# whether the server accepted the turn. Uses your most recent Claude Code
# transcript if one exists; otherwise writes a tiny synthetic transcript (still
# exercises auth + connectivity, just with minimal turn content). Credentials are
# taken from your PANOPTIX_* env vars, falling back to the heartbeat env file;
# the hook URL defaults to production unless you pass -PanoptixUrl.
#
# Usage:
#   powershell -NoProfile -ExecutionPolicy Bypass -File test-send-turn.ps1
#   powershell -NoProfile -ExecutionPolicy Bypass -File test-send-turn.ps1 -PanoptixUrl http://localhost:8443/api/hook
[CmdletBinding()]
param(
    [string]$PanoptixUrl,
    [string]$TranscriptPath
)
$ErrorActionPreference = 'Stop'
function Fail($m) { Write-Host "[FAIL] $m" -ForegroundColor Red; exit 1 }
$utf8NoBom = New-Object System.Text.UTF8Encoding($false)

$HookPath = Join-Path $env:USERPROFILE '.claude\hooks\send-turn.py'
$EnvFile  = Join-Path $env:APPDATA    'panoptix-capture\heartbeat.env'

Write-Host "== Panoptix send-turn test =="
Write-Host "  hook: $HookPath"
if (-not (Test-Path -LiteralPath $HookPath)) {
    Fail "hook not installed at $HookPath — run deploy-panoptix.ps1 (operator) or setup-dev.ps1 (dev)."
}

# ---- credentials: process env first, then the heartbeat env file -----------
$keyId  = $env:PANOPTIX_KEY_ID
$secret = $env:PANOPTIX_KEY_SECRET
$url    = $PanoptixUrl
if ([string]::IsNullOrWhiteSpace($url)) { $url = $env:PANOPTIX_URL }
if (([string]::IsNullOrWhiteSpace($keyId) -or [string]::IsNullOrWhiteSpace($secret)) -and (Test-Path -LiteralPath $EnvFile)) {
    Get-Content -LiteralPath $EnvFile | ForEach-Object {
        $t = $_.Trim()
        if ($t -eq '' -or $t.StartsWith('#') -or -not $t.Contains('=')) { return }
        $i = $t.IndexOf('='); $n = $t.Substring(0, $i).Trim(); $v = $t.Substring($i + 1).Trim()
        if ($n -eq 'PANOPTIX_KEY_ID'     -and [string]::IsNullOrWhiteSpace($keyId))  { $keyId  = $v }
        if ($n -eq 'PANOPTIX_KEY_SECRET' -and [string]::IsNullOrWhiteSpace($secret)) { $secret = $v }
    }
}
if ([string]::IsNullOrWhiteSpace($url)) { $url = 'https://panoptix-capture.unleashteams.com/api/hook' }
if ([string]::IsNullOrWhiteSpace($keyId) -or [string]::IsNullOrWhiteSpace($secret)) {
    Fail "PANOPTIX_KEY_ID/SECRET not found in your env or $EnvFile."
}
Write-Host "  key id  : $keyId"
Write-Host "  hook url: $url"

# ---- python ----------------------------------------------------------------
$py = $null
foreach ($c in @(@{ exe = 'py'; pre = '-3' }, @{ exe = 'python'; pre = '' })) {
    if (Get-Command $c.exe -ErrorAction SilentlyContinue) { $py = $c; break }
}
if ($null -eq $py) { Fail "Python 3 not found (need 'py' or 'python' on PATH)." }

# ---- transcript: newest real one, else a synthetic temp file ---------------
$synthetic = $false
if ([string]::IsNullOrWhiteSpace($TranscriptPath)) {
    $proj = Join-Path $env:USERPROFILE '.claude\projects'
    if (Test-Path -LiteralPath $proj) {
        $latest = Get-ChildItem -LiteralPath $proj -Recurse -Filter *.jsonl -ErrorAction SilentlyContinue |
            Sort-Object LastWriteTime -Descending | Select-Object -First 1
        if ($latest) { $TranscriptPath = $latest.FullName }
    }
}
if ([string]::IsNullOrWhiteSpace($TranscriptPath)) {
    $synthetic = $true
    $TranscriptPath = Join-Path $env:TEMP 'panoptix-test-transcript.jsonl'
    $lines = @(
        '{"type":"user","message":{"role":"user","content":[{"type":"text","text":"panoptix self-test turn"}]}}'
        '{"type":"assistant","message":{"role":"assistant","model":"panoptix-selftest","content":[{"type":"text","text":"ok"}],"usage":{"input_tokens":1,"output_tokens":1}}}'
    )
    [System.IO.File]::WriteAllLines($TranscriptPath, $lines, $utf8NoBom)  # BOM-less so json.loads is happy
    Write-Host "  transcript: (synthetic) $TranscriptPath"
}
else {
    Write-Host "  transcript: $TranscriptPath"
}
Write-Host ""

# ---- build payload + invoke the hook (Start-Process for reliable stdin/stderr) ----
$env:PANOPTIX_KEY_ID = $keyId
$env:PANOPTIX_KEY_SECRET = $secret
$env:PANOPTIX_URL = $url
$payload = @{ hook_event_name = 'Stop'; transcript_path = $TranscriptPath; session_id = 'panoptix-selftest' } |
    ConvertTo-Json -Compress

$tmpIn  = Join-Path $env:TEMP 'panoptix-test-send.in'
$tmpOut = Join-Path $env:TEMP 'panoptix-test-send.out'
$tmpErr = Join-Path $env:TEMP 'panoptix-test-send.err'
[System.IO.File]::WriteAllText($tmpIn, $payload, $utf8NoBom)  # BOM-less: a BOM would break json.loads(stdin)

$argList = @()
if ($py.pre -ne '') { $argList += $py.pre }
$argList += ('"{0}"' -f $HookPath)

$proc = Start-Process -FilePath $py.exe -ArgumentList $argList `
    -RedirectStandardInput $tmpIn -RedirectStandardOutput $tmpOut -RedirectStandardError $tmpErr `
    -NoNewWindow -Wait -PassThru
$rc = $proc.ExitCode
$err = ''
if (Test-Path -LiteralPath $tmpErr) { $err = (Get-Content -Raw -LiteralPath $tmpErr) }
Remove-Item $tmpIn, $tmpOut, $tmpErr -ErrorAction SilentlyContinue

if ($err -match 'not set') { Fail "hook reports credentials not set:`n$err" }
if ($err -match '401')     { Fail "HTTP 401 — key not recognized by the server:`n$err" }
if ($err -match 'Failed to send|URLError|getaddrinfo|timed out|Unexpected error|Name or service') {
    Fail "send error reaching the hook endpoint:`n$err"
}
if ([string]::IsNullOrWhiteSpace($err)) {
    Write-Host "[PASS] hook accepted the turn (no errors on stderr, exit=$rc)." -ForegroundColor Green
    if ($synthetic) { Write-Host "  (synthetic transcript — turn content is minimal; auth + send path verified)" }
    exit 0
}

Write-Host "[WARN] hook exit=$rc with unexpected stderr:" -ForegroundColor Yellow
Write-Host $err
exit 2
