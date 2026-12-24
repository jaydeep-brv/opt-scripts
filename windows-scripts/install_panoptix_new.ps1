
# install_panoptix_fixed.ps1
# Updated wrapper: run this as a .ps1 file, not through ScriptBlock::Create().
# The wrapper downloads and executes the pinned Panoptix deployment scripts.
# It does not roll back machine changes if a deployment step fails.
# This version intentionally does NOT self-delete.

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

try {
    [Net.ServicePointManager]::SecurityProtocol =
        [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
} catch {
    # Keep the operating system's TLS defaults if this setting is unavailable.
}

$WorkDir = Join-Path ([System.IO.Path]::GetTempPath()) (
    'panoptix-install-' + [System.Guid]::NewGuid().ToString('N')
)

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

function Write-Info {
    param([string]$Message)
    Write-Host "[panoptix-wrapper] $Message"
}

function Write-ErrorMessage {
    param([string]$Message)
    Write-Host "[panoptix-wrapper] ERROR: $Message" -ForegroundColor Red
}

function Invoke-StepScript {
    param(
        [Parameter(Mandatory = $true)][string]$ScriptPath,
        [Parameter(Mandatory = $false)][string[]]$Arguments = @()
    )

    if (-not (Test-Path -LiteralPath $ScriptPath)) {
        throw "Downloaded script not found: $ScriptPath"
    }

    # Use the current PowerShell executable to run each child script as a file.
    $psExe = (Get-Process -Id $PID).Path
    if ([string]::IsNullOrWhiteSpace($psExe)) {
        $psExe = (Get-Command powershell.exe -ErrorAction Stop).Source
    }

    $argList = @(
        '-NoLogo',
        '-NoProfile',
        '-ExecutionPolicy', 'Bypass',
        '-File', $ScriptPath
    ) + $Arguments

    & $psExe @argList
    $exitCode = $LASTEXITCODE

    if ($exitCode -ne 0) {
        $name = Split-Path -Leaf $ScriptPath
        throw "$name failed with exit code $exitCode"
    }
}

$InstallSucceeded = $false

try {
    Write-Info "Creating temporary workspace: $WorkDir"
    New-Item -ItemType Directory -Path $WorkDir -Force | Out-Null

    Write-Info 'Downloading deployment and verification scripts...'
    foreach ($item in $RemoteScripts) {
        $destPath = Join-Path $WorkDir $item.Name
        Invoke-WebRequest -Uri $item.Url -OutFile $destPath -UseBasicParsing

        if (-not (Test-Path -LiteralPath $destPath) -or
            (Get-Item -LiteralPath $destPath).Length -eq 0) {
            throw "Downloaded file is missing or empty: $($item.Name)"
        }

        Write-Info "Downloaded $($item.Name)"
    }

    Write-Info 'Step 1/4: Deploying Panoptix capture hook...'
    $deployPanoptixArgs = @('-KeyId', $KeyId, '-KeySecret', $KeySecret)
    if (-not [string]::IsNullOrWhiteSpace($PanoptixUrl)) {
        $deployPanoptixArgs += @('-PanoptixUrl', $PanoptixUrl)
    }
    Invoke-StepScript -ScriptPath (Join-Path $WorkDir 'deploy-panoptix.ps1') `
        -Arguments $deployPanoptixArgs

    Write-Info 'Step 2/4: Deploying heartbeat daemon...'
    $deployHeartbeatArgs = @('-KeyId', $KeyId, '-KeySecret', $KeySecret)
    if (-not [string]::IsNullOrWhiteSpace($HeartbeatUrl)) {
        $deployHeartbeatArgs += @('-HeartbeatUrl', $HeartbeatUrl)
    }
    Invoke-StepScript -ScriptPath (Join-Path $WorkDir 'deploy-heartbeat.ps1') `
        -Arguments $deployHeartbeatArgs

    Write-Info 'Step 3/4: Testing capture hook...'
    $testTurnArgs = @()
    if (-not [string]::IsNullOrWhiteSpace($PanoptixUrl)) {
        $testTurnArgs += @('-PanoptixUrl', $PanoptixUrl)
    }
    Invoke-StepScript -ScriptPath (Join-Path $WorkDir 'test-send-turn.ps1') `
        -Arguments $testTurnArgs

    Write-Info 'Step 4/4: Verifying heartbeat daemon...'
    Invoke-StepScript -ScriptPath (Join-Path $WorkDir 'verify-heartbeat.ps1')

    if (-not [string]::IsNullOrWhiteSpace($DiagnoseUrl)) {
        Write-Info 'Running optional heartbeat diagnostics...'
        Invoke-StepScript -ScriptPath (Join-Path $WorkDir 'diagnose-heartbeat.ps1')
    }

    $InstallSucceeded = $true
    Write-Info 'All installation and verification steps completed successfully.'
}
catch {
    Write-ErrorMessage $_.Exception.Message
    Write-ErrorMessage 'The wrapper will remain available. Changes made by earlier deployment steps are not automatically rolled back.'
    exit 1
}
finally {
    if (Test-Path -LiteralPath $WorkDir) {
        Remove-Item -LiteralPath $WorkDir -Recurse -Force -ErrorAction SilentlyContinue
        Write-Info 'Removed temporary downloaded scripts.'
    }
}

if ($InstallSucceeded) {
    Write-Info 'The installer file was kept on disk; it was not self-deleted.'
}
