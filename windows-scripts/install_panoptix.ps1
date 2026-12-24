# install_panoptix.ps1 — Idempotent Windows wrapper for Panoptix setup and verification.
#
# Downloads the remote Panoptix deployment and verification scripts into an
# isolated temporary directory, executes them sequentially (fail-fast), and:
#   - On any error: cleans up only the wrapper's temporary directory/scripts
#     (does NOT roll back machine changes made by deploy-*.ps1) and keeps this
#     wrapper intact so it can be re-run.
#   - On full success: cleans up the temporary directory/scripts and
#     self-deletes this wrapper script.
#
# Usage:
#   powershell -NoProfile -ExecutionPolicy Bypass -File install_panoptix.ps1 <key> <secret>
#   .\install_panoptix.ps1 -KeyId <key> -KeySecret <secret>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true, Position = 0)]
    [ValidateNotNullOrEmpty()]
    [string]$KeyId,

    [Parameter(Mandatory = $true, Position = 1)]
    [ValidateNotNullOrEmpty()]
    [string]$KeySecret,

    [Parameter(Mandatory = $false)]
    [string]$PanoptixUrl = '',

    [Parameter(Mandatory = $false)]
    [string]$HeartbeatUrl = '',

    [Parameter(Mandatory = $false)]
    [string]$DiagnoseUrl = ''
)

$ErrorActionPreference = 'Stop'

# Ensure TLS 1.2 is enabled on Windows PowerShell 5.1 for HTTPS downloads.
try {
    [Net.ServicePointManager]::SecurityProtocol = `
        [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
} catch {
    # Ignore on platforms/runtimes where SecurityProtocol is managed by the OS.
}

$WrapperPath = $MyInvocation.MyCommand.Path
$WorkDir = Join-Path ([System.IO.Path]::GetTempPath()) ("panoptix-install-" + [System.Guid]::NewGuid().ToString('N'))
$InstallSucceeded = $false

$RemoteScripts = @(
    @{
        Name = '_panoptix-win-common.ps1'
        Url  = 'https://gist.githubusercontent.com/dakbhavesh/88f3358e77da81849d1964bffbbe84dc/raw/13114565c4a9c7caf9d7598018084a71e374bd49/_panoptix-win-common.ps1'
    },
    @{
        Name = 'deploy-panoptix.ps1'
        Url  = 'https://gist.githubusercontent.com/dakbhavesh/88f3358e77da81849d1964bffbbe84dc/raw/13114565c4a9c7caf9d7598018084a71e374bd49/deploy-panoptix.ps1'
    },
    @{
        Name = 'deploy-heartbeat.ps1'
        Url  = 'https://gist.githubusercontent.com/dakbhavesh/88f3358e77da81849d1964bffbbe84dc/raw/13114565c4a9c7caf9d7598018084a71e374bd49/deploy-heartbeat.ps1'
    },
    @{
        Name = 'test-send-turn.ps1'
        Url  = 'https://gist.githubusercontent.com/dakbhavesh/88f3358e77da81849d1964bffbbe84dc/raw/13114565c4a9c7caf9d7598018084a71e374bd49/test-send-turn.ps1'
    },
    @{
        Name = 'verify-heartbeat.ps1'
        Url  = 'https://gist.githubusercontent.com/dakbhavesh/88f3358e77da81849d1964bffbbe84dc/raw/13114565c4a9c7caf9d7598018084a71e374bd49/verify-heartbeat.ps1'
    }
)

if (-not [string]::IsNullOrWhiteSpace($DiagnoseUrl)) {
    $RemoteScripts += @{
        Name = 'diagnose-heartbeat.ps1'
        Url  = $DiagnoseUrl
    }
}

function Write-Info([string]$Message) {
    Write-Host "[panoptix-wrapper] $Message"
}

function Write-Err([string]$Message) {
    Write-Host "[panoptix-wrapper] ERROR: $Message" -ForegroundColor Red
}

function Get-PowerShellExe {
    $cmd = Get-Command 'powershell.exe' -ErrorAction SilentlyContinue
    if ($null -eq $cmd) {
        $cmd = Get-Command 'pwsh' -ErrorAction SilentlyContinue
    }
    if ($null -eq $cmd) {
        throw 'Neither powershell.exe nor pwsh was found on PATH.'
    }
    return $cmd.Source
}

function Invoke-StepScript {
    param(
        [Parameter(Mandatory = $true)][string]$PsExe,
        [Parameter(Mandatory = $true)][string]$ScriptPath,
        [Parameter(Mandatory = $false)][string[]]$Arguments = @()
    )

    if (-not (Test-Path -LiteralPath $ScriptPath)) {
        throw "Downloaded script not found: $ScriptPath"
    }

    $argList = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $ScriptPath) + $Arguments
    & $PsExe @argList
    if ($LASTEXITCODE -ne 0) {
        $name = Split-Path -Leaf $ScriptPath
        throw "$name failed with exit code $LASTEXITCODE"
    }
}

try {
    $psExe = Get-PowerShellExe

    Write-Info "Creating isolated workspace: $WorkDir"
    New-Item -ItemType Directory -Path $WorkDir -Force | Out-Null

    Write-Info 'Downloading remote scripts...'
    foreach ($item in $RemoteScripts) {
        $destPath = Join-Path $WorkDir $item.Name
        Invoke-WebRequest -Uri $item.Url -OutFile $destPath -UseBasicParsing
        if (-not (Test-Path -LiteralPath $destPath) -or ((Get-Item -LiteralPath $destPath).Length -eq 0)) {
            throw "Downloaded file is missing or empty: $($item.Name)"
        }
        Write-Info "  Downloaded $($item.Name)"
    }

    # Step 1: Deploy capture hook
    Write-Info 'Step 1/4: Running deploy-panoptix.ps1...'
    $deployPanoptixArgs = @('-KeyId', $KeyId, '-KeySecret', $KeySecret)
    if (-not [string]::IsNullOrWhiteSpace($PanoptixUrl)) {
        $deployPanoptixArgs += @('-PanoptixUrl', $PanoptixUrl)
    }
    Invoke-StepScript -PsExe $psExe -ScriptPath (Join-Path $WorkDir 'deploy-panoptix.ps1') -Arguments $deployPanoptixArgs

    # Step 2: Deploy heartbeat daemon
    Write-Info 'Step 2/4: Running deploy-heartbeat.ps1...'
    $deployHeartbeatArgs = @('-KeyId', $KeyId, '-KeySecret', $KeySecret)
    if (-not [string]::IsNullOrWhiteSpace($HeartbeatUrl)) {
        $deployHeartbeatArgs += @('-HeartbeatUrl', $HeartbeatUrl)
    }
    Invoke-StepScript -PsExe $psExe -ScriptPath (Join-Path $WorkDir 'deploy-heartbeat.ps1') -Arguments $deployHeartbeatArgs

    # Step 3: Test capture hook
    Write-Info 'Step 3/4: Running test-send-turn.ps1...'
    $testTurnArgs = @()
    if (-not [string]::IsNullOrWhiteSpace($PanoptixUrl)) {
        $testTurnArgs += @('-PanoptixUrl', $PanoptixUrl)
    }
    Invoke-StepScript -PsExe $psExe -ScriptPath (Join-Path $WorkDir 'test-send-turn.ps1') -Arguments $testTurnArgs

    # Step 4: Verify heartbeat daemon
    Write-Info 'Step 4/4: Running verify-heartbeat.ps1...'
    Invoke-StepScript -PsExe $psExe -ScriptPath (Join-Path $WorkDir 'verify-heartbeat.ps1')

    # Optional Step 5: Diagnostics (only if -DiagnoseUrl was provided)
    if (-not [string]::IsNullOrWhiteSpace($DiagnoseUrl)) {
        Write-Info 'Optional: Running diagnose-heartbeat.ps1...'
        Invoke-StepScript -PsExe $psExe -ScriptPath (Join-Path $WorkDir 'diagnose-heartbeat.ps1')
    }

    $InstallSucceeded = $true
    Write-Info 'All installation and verification steps succeeded.'
} catch {
    Write-Err $_.Exception.Message
    exit 1
} finally {
    # Wrapper-scoped cleanup: always remove our temp directory and downloaded scripts.
    # Does NOT undo any machine changes made by deploy-panoptix.ps1 / deploy-heartbeat.ps1.
    if (Test-Path -LiteralPath $WorkDir) {
        Remove-Item -LiteralPath $WorkDir -Recurse -Force -ErrorAction SilentlyContinue
        Write-Info "Cleaned up wrapper temp directory: $WorkDir"
    }

    # Self-delete wrapper only when every step succeeded.
    if ($InstallSucceeded -and -not [string]::IsNullOrWhiteSpace($WrapperPath) -and (Test-Path -LiteralPath $WrapperPath)) {
        try {
            Remove-Item -LiteralPath $WrapperPath -Force -ErrorAction Stop
            Write-Info "Self-deleted wrapper: $WrapperPath"
        } catch {
            Start-Process -WindowStyle Hidden -FilePath 'cmd.exe' -ArgumentList "/c ping -n 2 127.0.0.1 >nul & del /f /q `"$WrapperPath`""
            Write-Info "Scheduled self-deletion of wrapper: $WrapperPath"
        }
    }
}
