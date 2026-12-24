# RUN: ./test-script.ps1 -Target ./remote-script.ps1

param(
    [Parameter(Mandatory = $false)]
    [string]$Target = ".",

    [switch]$Recursive
)

$ErrorActionPreference = "Continue"

Write-Host "`n========================================" -ForegroundColor Cyan
Write-Host "     POWERSHELL SCRIPT PREFLIGHT" -ForegroundColor Cyan
Write-Host "========================================`n" -ForegroundColor Cyan

# -------------------------------------------------
# 1. Locate scripts
# -------------------------------------------------

if (-not (Test-Path -LiteralPath $Target)) {
    Write-Host "ERROR: Target path does not exist: $Target" -ForegroundColor Red
    exit 1
}

if (Test-Path -LiteralPath $Target -PathType Leaf) {
    $Files = @(Get-Item -LiteralPath $Target)
}
elseif ($Recursive) {
    $Files = @(Get-ChildItem -LiteralPath $Target -Filter "*.ps1" -File -Recurse)
}
else {
    $Files = @(Get-ChildItem -LiteralPath $Target -Filter "*.ps1" -File)
}

if ($Files.Count -eq 0) {
    Write-Host "No PowerShell scripts found." -ForegroundColor Yellow
    exit 0
}

# -------------------------------------------------
# 2. Environment information
# -------------------------------------------------

Write-Host "[ENVIRONMENT]" -ForegroundColor Cyan

Write-Host "PowerShell : $($PSVersionTable.PSVersion)"
Write-Host "Platform   : $($PSVersionTable.Platform)"
Write-Host "OS         : $([System.Runtime.InteropServices.RuntimeInformation]::OSDescription)"
Write-Host "User       : $(whoami)"
Write-Host "Scripts    : $($Files.Count)"

# -------------------------------------------------
# 3. Analyse each script
# -------------------------------------------------

foreach ($File in $Files) {

    Write-Host "`n----------------------------------------" -ForegroundColor DarkGray
    Write-Host "FILE: $($File.Name)" -ForegroundColor Yellow
    Write-Host "----------------------------------------" -ForegroundColor DarkGray

    $Tokens = $null
    $ParseErrors = $null

    $AST = [System.Management.Automation.Language.Parser]::ParseFile(
        $File.FullName,
        [ref]$Tokens,
        [ref]$ParseErrors
    )

    # Syntax validation
    if ($ParseErrors.Count -eq 0) {
        Write-Host "[GOOD] Syntax validation passed" -ForegroundColor Green
    }
    else {
        Write-Host "[BAD] Syntax errors found:" -ForegroundColor Red

        foreach ($ErrorItem in $ParseErrors) {
            Write-Host "  Line $($ErrorItem.Extent.StartLineNumber): $($ErrorItem.Message)" -ForegroundColor Red
        }
    }

    # -------------------------------------------------
    # Command discovery
    # -------------------------------------------------

    Write-Host "`n[COMMAND AVAILABILITY]" -ForegroundColor Cyan

    $Commands = $AST.FindAll({
        param($Node)
        $Node -is [System.Management.Automation.Language.CommandAst]
    }, $true)

    $CommandNames = @(
        $Commands |
        ForEach-Object { $_.GetCommandName() } |
        Where-Object { $_ } |
        Sort-Object -Unique
    )

    $MissingCommands = @()

    foreach ($CommandName in $CommandNames) {

        $Resolved = Get-Command $CommandName -ErrorAction SilentlyContinue

        if ($Resolved) {
            Write-Host "[OK] $CommandName ($($Resolved.CommandType))" -ForegroundColor Green
        }
        else {
            Write-Host "[UNKNOWN] $CommandName" -ForegroundColor Yellow
            $MissingCommands += $CommandName
        }
    }

    if ($CommandNames.Count -eq 0) {
        Write-Host "No statically identifiable commands found."
    }

    # -------------------------------------------------
    # Module discovery
    # -------------------------------------------------

    Write-Host "`n[MODULE REFERENCES]" -ForegroundColor Cyan

    $ModuleReferences = @(
        $AST.FindAll({
            param($Node)
            $Node -is [System.Management.Automation.Language.CommandAst] -and
            $Node.GetCommandName() -eq "Import-Module"
        }, $true) |
        ForEach-Object {
            $_.CommandElements |
            Select-Object -Skip 1 |
            Where-Object {
                $_ -is [System.Management.Automation.Language.StringConstantExpressionAst]
            } |
            ForEach-Object { $_.Value }
        } |
        Sort-Object -Unique
    )

    if ($ModuleReferences.Count -eq 0) {
        Write-Host "No literal Import-Module references found."
    }

    foreach ($Module in $ModuleReferences) {
        if (Get-Module -ListAvailable -Name $Module) {
            Write-Host "[OK] Module: $Module" -ForegroundColor Green
        }
        else {
            Write-Host "[MISSING] Module: $Module" -ForegroundColor Red
        }
    }

    # -------------------------------------------------
    # Windows-specific indicators
    # -------------------------------------------------

    Write-Host "`n[WINDOWS COMPATIBILITY INDICATORS]" -ForegroundColor Cyan

    $WindowsPatterns = @(
        'C:\\Program Files',
        '\$env:USERPROFILE',
        '\$env:LOCALAPPDATA',
        '\$env:APPDATA',
        '\bwinget\b',
        '\bchoco\b',
        '\bscoop\b',
        '\breg\.exe\b',
        '\bGet-ItemProperty\b.*HKLM:',
        '\bSet-ItemProperty\b.*HKLM:',
        '\bNew-ItemProperty\b.*HKLM:',
        '\bGet-Service\b',
        '\bStart-Service\b',
        '\bStop-Service\b'
    )

    $Content = Get-Content -LiteralPath $File.FullName -Raw

    $FoundWindowsIndicators = @()

    foreach ($Pattern in $WindowsPatterns) {
        if ($Content -match $Pattern) {
            Write-Host "[CHECK] Windows indicator: $Pattern" -ForegroundColor Yellow
            $FoundWindowsIndicators += $Pattern
        }
    }

    if ($FoundWindowsIndicators.Count -eq 0) {
        Write-Host "[OK] No known Windows-specific indicators found" -ForegroundColor Green
    }

    # -------------------------------------------------
    # Dynamic execution and remote downloads
    # -------------------------------------------------

    Write-Host "`n[SECURITY INDICATORS]" -ForegroundColor Cyan

    $SecurityPatterns = @{
        "Dynamic execution" = '\bInvoke-Expression\b|\biex\b'
        "Remote download"   = '\bInvoke-WebRequest\b|\bInvoke-RestMethod\b|\bcurl\b|\bwget\b'
        "Shell execution"   = '\bStart-Process\b|\bProcessStartInfo\b|\bbash\b'
        "Encoded command"   = '-EncodedCommand|\s-enc(?:\s|$)'
        "Execution policy"  = 'Set-ExecutionPolicy'
    }

    foreach ($Check in $SecurityPatterns.Keys) {

        if ($Content -match $SecurityPatterns[$Check]) {
            Write-Host "[REVIEW] $Check detected" -ForegroundColor Yellow
        }
        else {
            Write-Host "[OK] $Check not detected" -ForegroundColor Green
        }
    }

    # -------------------------------------------------
    # Summary
    # -------------------------------------------------

    Write-Host "`n[SUMMARY]" -ForegroundColor Cyan

    Write-Host "Syntax errors       : $($ParseErrors.Count)"
    Write-Host "Commands identified : $($CommandNames.Count)"
    Write-Host "Commands unresolved : $($MissingCommands.Count)"
    Write-Host "Windows indicators  : $($FoundWindowsIndicators.Count)"

    if ($ParseErrors.Count -eq 0 -and $MissingCommands.Count -eq 0) {
        Write-Host "Static preflight: PASSED (with limitations)" -ForegroundColor Green
    }
    else {
        Write-Host "Static preflight: REVIEW REQUIRED" -ForegroundColor Yellow
    }
}

Write-Host "`n========================================" -ForegroundColor Cyan
Write-Host "          PREFLIGHT COMPLETED" -ForegroundColor Cyan
Write-Host "========================================`n" -ForegroundColor Cyan
