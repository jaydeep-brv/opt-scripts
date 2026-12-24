# _panoptix-win-common.ps1 — shared helpers for the Windows operator deploy scripts.
# Dot-source from deploy-*.ps1. No side effects on load.

function Resolve-ConsoleUser {
    # Operator scripts run as SYSTEM. Resolve the active interactive user and
    # their profile dir. Returns [pscustomobject]@{ User; Domain; Sid; Profile }
    # or $null if no real interactive user is present (skip service accounts).
    $cs = Get-CimInstance Win32_ComputerSystem
    $raw = $cs.UserName    # e.g. 'CONTOSO\alice' — null if no one is logged in
    if ([string]::IsNullOrWhiteSpace($raw)) {
        # Fall back to an active console/RDP session via quser.
        $q = (quser 2>$null) | Select-Object -Skip 1
        foreach ($line in $q) {
            if ($line -match '^\s*>?\s*(\S+)\s+.*\sActive\s') { $raw = $matches[1]; break }
        }
    }
    if ([string]::IsNullOrWhiteSpace($raw)) { return $null }
    if ($raw -notlike '*\*') { $raw = "$env:COMPUTERNAME\$raw" }
    $domain, $user = $raw -split '\\', 2
    if ($user -in @('SYSTEM','LOCAL SERVICE','NETWORK SERVICE')) { return $null }
    try {
        $account = New-Object -TypeName System.Security.Principal.NTAccount -ArgumentList @($domain, $user)
        $sid = $account.Translate([System.Security.Principal.SecurityIdentifier]).Value
    } catch { return $null }
    # NB: $profile is a PowerShell automatic variable — use $profilePath instead.
    $profileKey = "HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\ProfileList\$sid"
    $profilePath = (Get-ItemProperty -Path $profileKey -ErrorAction SilentlyContinue).ProfileImagePath
    if ([string]::IsNullOrWhiteSpace($profilePath)) { return $null }
    return [pscustomobject]@{ User = $user; Domain = $domain; Sid = $sid; Profile = $profilePath }
}

function Set-UserEnvVar {
    # Set a durable per-user environment variable for ANOTHER user from a SYSTEM
    # context. [Environment]::SetEnvironmentVariable(...,'User') would target the
    # running account (SYSTEM), so write directly into the target user's loaded
    # hive at HKEY_USERS\<sid>\Environment. Requires the user to be logged in (so
    # their hive is mounted) — which is the same precondition Resolve-ConsoleUser
    # already enforces. Effective for processes started after the next logon.
    param([string]$Sid, [string]$Name, [string]$Value)
    $key = "Registry::HKEY_USERS\$Sid\Environment"
    if (-not (Test-Path $key)) {
        Write-Warning "User hive not loaded ($key); '$Name' not set — log in as the user and re-run."
        return
    }
    New-ItemProperty -Path $key -Name $Name -Value $Value -PropertyType String -Force | Out-Null
}

function Protect-SecretFile {
    # Owner-only ACL for a file holding PANOPTIX_KEY_SECRET — the Windows analog
    # of the POSIX installers' `chmod 600`. Drops inherited ACEs, then grants
    # SYSTEM and Administrators full control and the owning user read/write.
    # Best-effort: a hardening failure warns but does not abort the install.
    param([string]$Path, [string]$OwnerSid)
    # *SID form avoids name/locale lookups; S-1-5-18 = SYSTEM, S-1-5-32-544 = Administrators.
    icacls $Path /inheritance:r /grant:r '*S-1-5-18:(F)' '*S-1-5-32-544:(F)' `
        ("*{0}:(R,W)" -f $OwnerSid) 2>$null | Out-Null
    if ($LASTEXITCODE -ne 0) {
        Write-Warning "Could not harden ACL on $Path (icacls exit $LASTEXITCODE); the secret may be readable by other users."
    }
}

function Write-EnvFile {
    param([string]$Path, [hashtable]$Vars, [string]$OwnerSid)
    $dir = Split-Path -Parent $Path
    New-Item -ItemType Directory -Force -Path $dir | Out-Null
    $lines = @('# Panoptix daemon heartbeat configuration (managed by operator deploy).')
    foreach ($k in $Vars.Keys) { $lines += ('{0}={1}' -f $k, $Vars[$k]) }
    # BOM-less UTF-8 (Set-Content -Encoding UTF8 emits a BOM on PowerShell 5.1).
    [System.IO.File]::WriteAllLines($Path, $lines, (New-Object System.Text.UTF8Encoding($false)))
    if ($OwnerSid) { Protect-SecretFile -Path $Path -OwnerSid $OwnerSid }
}

function Merge-ClaudeHook {
    param([string]$SettingsFile, [string]$HookCommand)
    # ConvertFrom-Json -> PSCustomObject (no -AsHashtable; that's PS 6+ only).
    $settings = [pscustomobject]@{}
    if (Test-Path -LiteralPath $SettingsFile) {
        $raw = Get-Content -Raw -LiteralPath $SettingsFile | ConvertFrom-Json
        if ($null -ne $raw) { $settings = $raw }
    }
    $hookEvents = [ordered]@{}
    foreach ($event in @('UserPromptSubmit','Stop')) {
        $hookEvents[$event] = @(@{ hooks = @(@{ type='command'; command=$HookCommand }) })
    }
    # Replace (or add) the top-level 'hooks' property; preserves other top-level keys.
    $settings | Add-Member -NotePropertyName 'hooks' -NotePropertyValue $hookEvents -Force
    New-Item -ItemType Directory -Force -Path (Split-Path -Parent $SettingsFile) | Out-Null
    # BOM-less UTF-8: a leading BOM breaks JSON parsers (Claude Code would ignore the hooks).
    [System.IO.File]::WriteAllText($SettingsFile, ($settings | ConvertTo-Json -Depth 10), (New-Object System.Text.UTF8Encoding($false)))
}

function Resolve-PythonInvocation {
    foreach ($cand in @(@{exe='py'; pre='-3'}, @{exe='python'; pre=''})) {
        if (Get-Command $cand.exe -ErrorAction SilentlyContinue) {
            return ($(if ($cand.pre -ne '') { "$($cand.exe) $($cand.pre)" } else { $cand.exe }))
        }
    }
    return $null
}
