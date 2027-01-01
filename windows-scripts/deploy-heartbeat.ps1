# deploy-heartbeat.ps1 — operator (SYSTEM-context) heartbeat installer for Windows.
# Mirror of deploy-heartbeat.sh. Resolves the active console user, embeds
# heartbeat.py, writes the per-user env file + wrapper, and registers a
# per-user Scheduled Task that runs as that user.
#
# Usage (run as SYSTEM via the EDR, or as admin):
#   powershell -NoProfile -ExecutionPolicy Bypass -File deploy-heartbeat.ps1 `
#       -KeyId <id> -KeySecret <secret> [-HeartbeatUrl <url>]
[CmdletBinding()]
param(
    [Parameter(Mandatory=$true)][string]$KeyId,
    [Parameter(Mandatory=$true)][string]$KeySecret,
    [string]$HeartbeatUrl = 'https://app.unleashteams.com/api/v1/panoptix/daemon/heartbeats'
)
$ErrorActionPreference = 'Stop'

# Baked version — standalone-file fallback (no sibling VERSION file when SCP'd).
# KEEP IN SYNC with panoptix-capture/VERSION and the deploy-heartbeat.sh constant.
$PANOPTIX_VERSION = '1.5.0'

$ScriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
. (Join-Path $ScriptDir '_panoptix-win-common.ps1')

# ---- Embedded heartbeat.py (mirror of daemon/heartbeat.py) -----------------
# NOTE: this here-string is the embedded copy. When daemon/heartbeat.py changes,
# regenerate this block AND bump VERSION (see panoptix-capture/CLAUDE.md).
$HeartbeatPySource = @'
#!/usr/bin/env python3
"""
heartbeat.py — UT-106 Panoptix daemon heartbeat sender.

Runs once per timer fire (10-min cadence on Linux via systemd, macOS via
LaunchAgent). Builds the heartbeat payload, signs it with the developer's
PANOPTIX_KEY, and POSTs to the backend ingest endpoint.

Stateless except for two on-disk files in PANOPTIX_STATE_DIR:
    machine.id         UUIDv4 stamped at first run; stable across upgrades
    heartbeat.seq      monotonic counter, fsync'd before each POST

Out-of-cycle invocation (AC-3): if PANOPTIX_STATE_DIR/self-heal.trigger
exists, the script reads its ISO8601 timestamp, clears it, and sends a
heartbeat with self_heal_trigger=true and last_self_heal_at set.

Requires only the Python 3 standard library.
"""

import contextlib
import hashlib
import hmac
import json
import os
import re
import socket
import sys
import time
import urllib.error
import urllib.request
import uuid
from pathlib import Path

# Platform flag, evaluated once at import. Tests patch heartbeat.IS_WINDOWS (and
# inject a fake heartbeat.msvcrt) to exercise the Windows branches on POSIX CI.
IS_WINDOWS = os.name == "nt"

if IS_WINDOWS:
    import msvcrt
    fcntl = None
    pwd = None
else:
    import fcntl
    import pwd
    msvcrt = None

# ---- Configuration ---------------------------------------------------------

PANOPTIX_URL = os.getenv(
    "PANOPTIX_HEARTBEAT_URL",
    "https://app.unleashteams.com/api/v1/panoptix/daemon/heartbeats",
)
KEY_ID = os.getenv("PANOPTIX_KEY_ID", "")
KEY_SECRET = os.getenv("PANOPTIX_KEY_SECRET", "")
DAEMON_VERSION = os.getenv("PANOPTIX_DAEMON_VERSION", "1.0.0")


def _effective_user_and_home():
    """Resolve user + home for the running daemon.

    POSIX: from the process effective uid (pwd), NOT env vars — systemd User=
    / launchd UserName= don't always propagate $USER/$HOME. Windows: there is
    no uid; read USERNAME/USERPROFILE (Task Scheduler runs the task in the
    target user's context, so these are correct).
    """
    if IS_WINDOWS:
        name = os.environ.get("USERNAME") or "unknown"
        home = os.environ.get("USERPROFILE") or str(Path.home())
        return name, Path(home)
    try:
        entry = pwd.getpwuid(os.getuid())
        return entry.pw_name, Path(entry.pw_dir)
    except KeyError:
        return os.getenv("USER", "unknown"), Path(os.getenv("HOME", "/"))


OS_USER, USER_HOME = _effective_user_and_home()

DEFAULT_STATE_DIR_LINUX = Path("/var/lib/panoptix-capture")
DEFAULT_STATE_DIR_MAC = USER_HOME / "Library" / "Application Support" / "panoptix-capture"

# Hooks installed in the developer's ~/.claude — anchored to USER_HOME (not
# Path.home() / $HOME) so a daemon launched as root probes the right user's
# home directory after dropping privileges, not /root.
SETTINGS_PATH = USER_HOME / ".claude" / "settings.json"
SEND_TURN_PATH = USER_HOME / ".claude" / "hooks" / "send-turn.py"

POST_TIMEOUT_SECONDS = 5


# ---- Cross-platform file locking -------------------------------------------

@contextlib.contextmanager
def _locked(f, exclusive=True):
    """Lock an open file for the duration of the block.

    POSIX: fcntl.flock (shared or exclusive). Windows: msvcrt byte-range lock
    over the first byte (exclusive only — msvcrt has no shared mode, which is
    safe here because the seq/capture counters have a single writer). On
    Windows a read-only handle may refuse a lock; we degrade to best-effort
    rather than crash, since the counter is advisory under a single writer.
    """
    if IS_WINDOWS:
        locked = False
        try:
            f.seek(0)
            msvcrt.locking(f.fileno(), msvcrt.LK_LOCK, 1)
            locked = True
        except OSError:
            locked = False
        try:
            yield
        finally:
            if locked:
                try:
                    f.seek(0)
                    msvcrt.locking(f.fileno(), msvcrt.LK_UNLCK, 1)
                except OSError:
                    pass
    else:
        fcntl.flock(f.fileno(), fcntl.LOCK_EX if exclusive else fcntl.LOCK_SH)
        try:
            yield
        finally:
            fcntl.flock(f.fileno(), fcntl.LOCK_UN)


# ---- Path helpers ----------------------------------------------------------

def state_dir() -> Path:
    """Return the on-disk state directory, honouring PANOPTIX_STATE_DIR override."""
    override = os.getenv("PANOPTIX_STATE_DIR")
    if override:
        return Path(override)
    if IS_WINDOWS:
        base = os.getenv("LOCALAPPDATA") or str(USER_HOME / "AppData" / "Local")
        return Path(base) / "panoptix-capture"
    if sys.platform == "darwin":
        return DEFAULT_STATE_DIR_MAC
    return DEFAULT_STATE_DIR_LINUX


def machine_id_path() -> Path:
    return state_dir() / "machine.id"


def seq_path() -> Path:
    return state_dir() / "heartbeat.seq"


def captures_counter_path() -> Path:
    return state_dir() / "captures.counter"


def self_heal_trigger_path() -> Path:
    return state_dir() / "self-heal.trigger"


def boot_time_path() -> Path:
    return state_dir() / "boot.epoch"


# ---- Identity + sequence ---------------------------------------------------

def read_or_create_machine_id() -> str:
    """Return the UUID stamped at install time; create on first run."""
    p = machine_id_path()
    p.parent.mkdir(parents=True, exist_ok=True)
    if p.exists():
        existing = p.read_text(encoding="utf-8").strip()
        if existing:
            return existing
    new_id = str(uuid.uuid4())
    p.write_text(new_id + "\n", encoding="utf-8")
    return new_id


def next_seq_with_flock() -> int:
    """Increment + fsync the seq counter under an exclusive lock."""
    p = seq_path()
    p.parent.mkdir(parents=True, exist_ok=True)
    if not p.exists():
        p.write_text("0\n", encoding="utf-8")

    with open(p, "r+", encoding="utf-8") as f:
        with _locked(f, exclusive=True):
            raw = f.read().strip() or "0"
            try:
                current = int(raw)
            except ValueError:
                current = 0
            new = current + 1
            f.seek(0)
            f.write(str(new) + "\n")
            f.truncate()
            f.flush()
            os.fsync(f.fileno())
            return new


def read_captures_counter() -> int:
    """Read the captures-since-last-HB counter without modifying it. Returns 0 if absent."""
    p = captures_counter_path()
    if not p.exists():
        return 0
    with open(p, "r", encoding="utf-8") as f:
        with _locked(f, exclusive=False):
            raw = f.read().strip() or "0"
            try:
                return int(raw)
            except ValueError:
                return 0


def reset_captures_counter() -> None:
    """Zero the captures-since-last-HB counter under an exclusive lock.

    Called only after the server confirms 204 so captures counts are not
    silently lost on network errors.
    """
    p = captures_counter_path()
    if not p.exists():
        return
    with open(p, "r+", encoding="utf-8") as f:
        with _locked(f, exclusive=True):
            f.seek(0)
            f.write("0\n")
            f.truncate()
            f.flush()
            os.fsync(f.fileno())


def consume_self_heal_trigger() -> str:
    """Return the ISO8601 timestamp from self-heal.trigger and remove the file.

    Returns empty string if no trigger present. The trigger file is one line:
    an ISO8601 timestamp (UTC) written by panoptix-capture's self-heal routine.
    """
    p = self_heal_trigger_path()
    if not p.exists():
        return ""
    try:
        ts = p.read_text(encoding="utf-8").strip()
    except OSError:
        ts = ""
    try:
        p.unlink()
    except OSError:
        pass
    return ts


# ---- Posture inspection ----------------------------------------------------

def sha256_of_file(path: Path) -> str:
    """Return 'sha256:<hex>' or empty string if the file isn't present."""
    if not path.exists():
        return ""
    h = hashlib.sha256()
    try:
        with open(path, "rb") as f:
            for chunk in iter(lambda: f.read(65536), b""):
                h.update(chunk)
        return "sha256:" + h.hexdigest()
    except OSError:
        return ""


_PYTHON_LAUNCHER = re.compile(r"(?:python(?:3(?:\.\d+)?)?|py)(?:\.exe)?", re.IGNORECASE)
_PY_VERSION_FLAG = re.compile(r"-\d+(?:\.\d+)?")


def _runs_hook_plainly(command: str) -> bool:
    """True for `<python> <path>/send-turn.py`, the only command shape the installers write.

    Interpreter and path vary by OS (python3 ~/..., py -3 "C:\\...", /usr/bin/python3 ...),
    so only their shape is checked; anything extra (arguments, `|| true`, a different
    program merely mentioning the file) means the hook may not be running.
    """
    tokens = [t.strip('"') for t in re.findall(r'"[^"]*"|\S+', command)]
    if len(tokens) < 2:
        return False
    launcher, *flags, target = tokens
    return (bool(_PYTHON_LAUNCHER.fullmatch(re.split(r"[\\/]", launcher)[-1]))
            and all(_PY_VERSION_FLAG.fullmatch(f) for f in flags)
            and re.split(r"[\\/]", target)[-1] == "send-turn.py")


def panoptix_hook_settings_hash(path: Path) -> str:
    """'sha256:<hex>' over just the settings that run the Panoptix hook, or ''.

    The developer's settings file is personal (permissions, model, plugins, their own
    hooks), so hashing it whole can never match one expected value per version. This
    covers which events run the hook, with what matcher and timeout, and whether the
    command still plainly runs it — the parts that decide whether capture happens.
    """
    try:
        cfg = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, UnicodeDecodeError, json.JSONDecodeError):
        return ""
    hooks = cfg.get("hooks") if isinstance(cfg, dict) else None
    if not isinstance(hooks, dict):
        return ""
    entries = []
    for event, groups in hooks.items():
        for group in groups if isinstance(groups, list) else []:
            if not isinstance(group, dict):
                continue
            for hook in group.get("hooks") or []:
                if not isinstance(hook, dict) or "send-turn.py" not in str(hook.get("command", "")):
                    continue
                entries.append({
                    "event": event,
                    "matcher": group.get("matcher", ""),
                    "type": hook.get("type"),
                    "timeout": hook.get("timeout"),
                    "runs_hook": _runs_hook_plainly(str(hook["command"])),
                })
    if not entries:
        return ""
    canonical = json.dumps(sorted(entries, key=lambda e: json.dumps(e, sort_keys=True)),
                           sort_keys=True, separators=(",", ":"))
    return "sha256:" + hashlib.sha256(canonical.encode("utf-8")).hexdigest()


def hook_is_installed() -> bool:
    """True iff settings.json references the send-turn hook on Stop or UserPromptSubmit."""
    if not SETTINGS_PATH.exists():
        return False
    try:
        cfg = json.loads(SETTINGS_PATH.read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError):
        return False
    hooks = cfg.get("hooks", {})
    if not isinstance(hooks, dict):
        return False
    referenced = json.dumps(hooks)
    return "send-turn.py" in referenced and SEND_TURN_PATH.exists()


def daemon_uptime_seconds() -> int:
    """Approximate seconds since the daemon's first heartbeat-cycle on this boot.

    We persist a boot.epoch file the first time we run after a reboot. The
    file is rewritten if the kernel boot id changes (Linux) or the timestamp
    is wildly newer than the file's contents.
    """
    p = boot_time_path()
    p.parent.mkdir(parents=True, exist_ok=True)
    now = int(time.time())
    if p.exists():
        try:
            stamp = int(p.read_text(encoding="utf-8").strip())
            if 0 < stamp <= now:
                return max(0, now - stamp)
        except (ValueError, OSError):
            pass
    p.write_text(str(now) + "\n", encoding="utf-8")
    return 0


# ---- HMAC signing ----------------------------------------------------------

def sign_request(secret: str, body_bytes: bytes, timestamp: str) -> str:
    """HMAC-SHA256 over '{timestamp}|' + body_bytes — mirrors send-turn.py."""
    if not secret:
        return ""
    message = f"{timestamp}|".encode("utf-8") + body_bytes
    return hmac.new(secret.encode("utf-8"), message, hashlib.sha256).hexdigest()


# ---- Payload assembly ------------------------------------------------------

def build_payload(machine_id: str,
                    seq: int,
                    captures_count: int,
                    self_heal_iso: str) -> dict:
    """Build the heartbeat body matching DaemonHeartbeatRequest (UT-106 AC-2)."""
    payload = {
        "machine_id": machine_id,
        "seq": seq,
        "daemon_version": DAEMON_VERSION,
        "hook_installed": hook_is_installed(),
        "settings_yml_hash": panoptix_hook_settings_hash(SETTINGS_PATH),
        "send_turn_py_hash": sha256_of_file(SEND_TURN_PATH),
        "captures_sent_since_last_hb": int(captures_count),
        "uptime_s": daemon_uptime_seconds(),
        "hostname": socket.gethostname(),
        "os_user": OS_USER,
        "self_heal_trigger": bool(self_heal_iso),
    }
    if self_heal_iso:
        payload["last_self_heal_at"] = self_heal_iso
    # Drop empty optional hashes so the server doesn't store stub strings
    if not payload["settings_yml_hash"]:
        payload.pop("settings_yml_hash")
    if not payload["send_turn_py_hash"]:
        payload.pop("send_turn_py_hash")
    return payload


# ---- Network ---------------------------------------------------------------

def post_heartbeat(payload: dict) -> int:
    """POST the heartbeat. Returns HTTP status code; 0 on transport error."""
    body_bytes = json.dumps(payload).encode("utf-8")
    timestamp = str(int(time.time()))
    signature = sign_request(KEY_SECRET, body_bytes, timestamp)
    headers = {
        "Content-Type": "application/json",
        "X-Panoptix-Key-Id": KEY_ID,
        "X-Panoptix-Timestamp": timestamp,
        "X-Panoptix-Signature": signature,
    }
    req = urllib.request.Request(
        PANOPTIX_URL, data=body_bytes, headers=headers, method="POST"
    )
    try:
        with urllib.request.urlopen(req, timeout=POST_TIMEOUT_SECONDS) as resp:
            return resp.status
    except urllib.error.HTTPError as e:
        return e.code
    except urllib.error.URLError as e:
        sys.stderr.write(f"[panoptix-heartbeat] transport error: {e}\n")
        return 0


# ---- Entry point -----------------------------------------------------------

def main() -> int:
    if not KEY_ID or not KEY_SECRET:
        sys.stderr.write(
            "[panoptix-heartbeat] PANOPTIX_KEY_ID/SECRET unset; skipping send.\n"
        )
        return 0

    machine_id = read_or_create_machine_id()
    seq = next_seq_with_flock()
    # Read counter WITHOUT zeroing — only zero after the server confirms 204 so
    # captures counts are not silently discarded on network errors or server failures.
    captures = read_captures_counter()
    self_heal_iso = consume_self_heal_trigger()
    payload = build_payload(machine_id, seq, captures, self_heal_iso)

    status = post_heartbeat(payload)
    if status == 204:
        reset_captures_counter()
        return 0
    if status == 429:
        sys.stderr.write("[panoptix-heartbeat] rate-limited; will retry next cycle.\n")
        return 0
    if status == 401:
        # Permanent auth failure — key revoked or misconfigured. Return non-zero so
        # systemd marks the unit failed and the operator gets an alert via
        # journalctl / systemd status. Without this, permanent auth breakage is invisible.
        sys.stderr.write(
            "[panoptix-heartbeat] FATAL: 401 Unauthorized — PANOPTIX_KEY_ID/SECRET invalid "
            "or key revoked. Fix keys.json and restart the service.\n"
        )
        return 1
    sys.stderr.write(f"[panoptix-heartbeat] non-204 status: {status}; will retry next cycle.\n")
    return 0  # transient server/network errors — do not alert systemd


if __name__ == "__main__":
    sys.exit(main())
'@

# ---- Resolve target user ---------------------------------------------------
$u = Resolve-ConsoleUser
if ($null -eq $u) { Write-Error 'No interactive user resolved; aborting.'; exit 4 }
Write-Host "[deploy] target user: $($u.Domain)\$($u.User)  profile: $($u.Profile)"

$StateDir = Join-Path $u.Profile 'AppData\Local\panoptix-capture'
$LogDir   = Join-Path $StateDir 'logs'
$EnvDir   = Join-Path $u.Profile 'AppData\Roaming\panoptix-capture'
$EnvFile  = Join-Path $EnvDir 'heartbeat.env'
$HeartbeatPy = Join-Path $StateDir 'heartbeat.py'
$WrapperPath = Join-Path $StateDir 'panoptix-heartbeat.ps1'
New-Item -ItemType Directory -Force -Path $StateDir, $LogDir, $EnvDir | Out-Null

# ---- Write the embedded client + env file ----------------------------------
# BOM-less + LF so the deployed file's sha256 matches the canonical (a BOM or
# CRLF would make the backend posture-drift detector fire on a correct install).
[System.IO.File]::WriteAllText($HeartbeatPy, ($HeartbeatPySource -replace "`r`n", "`n"), (New-Object System.Text.UTF8Encoding($false)))
Write-EnvFile -Path $EnvFile -OwnerSid $u.Sid -Vars @{
    PANOPTIX_KEY_ID         = $KeyId
    PANOPTIX_KEY_SECRET     = $KeySecret
    PANOPTIX_HEARTBEAT_URL  = $HeartbeatUrl
    PANOPTIX_DAEMON_VERSION = $PANOPTIX_VERSION
}

# ---- Render the wrapper (inline; same logic as windows/panoptix-heartbeat.ps1) ----
$pyInvoke = Resolve-PythonInvocation
if ($null -eq $pyInvoke) { Write-Error "Python 3 not found on target."; exit 5 }
$parts = $pyInvoke -split ' ', 2
$pyExe = $parts[0]; $pyPre = if ($parts.Count -gt 1) { $parts[1] } else { '' }
$wrapper = @"
`$ErrorActionPreference = 'Stop'
`$EnvFile     = '$EnvFile'
`$HeartbeatPy = '$HeartbeatPy'
`$PythonExe   = '$pyExe'
`$PythonArgs  = @('$pyPre')
`$LogDir      = '$LogDir'
New-Item -ItemType Directory -Force -Path `$LogDir | Out-Null
`$OutLog = Join-Path `$LogDir 'heartbeat.out.log'
`$ErrLog = Join-Path `$LogDir 'heartbeat.err.log'
if (Test-Path -LiteralPath `$EnvFile) {
    foreach (`$line in Get-Content -LiteralPath `$EnvFile) {
        `$t = `$line.Trim()
        if (`$t -eq '' -or `$t.StartsWith('#')) { continue }
        `$eq = `$t.IndexOf('='); if (`$eq -lt 1) { continue }
        Set-Item -Path ('Env:{0}' -f `$t.Substring(0,`$eq).Trim()) -Value `$t.Substring(`$eq+1).Trim()
    }
}
`$argList = @(); foreach (`$a in `$PythonArgs) { if (`$a -ne '') { `$argList += `$a } }
`$argList += ('"{0}"' -f `$HeartbeatPy)
# A launch failure must exit non-zero so Task Scheduler's LastTaskResult flags a
# heartbeat that never sent (see windows/panoptix-heartbeat.ps1 for the rationale).
try {
`$proc = Start-Process -FilePath `$PythonExe -ArgumentList `$argList -RedirectStandardOutput `$OutLog -RedirectStandardError `$ErrLog -Wait -PassThru -NoNewWindow
} catch {
Add-Content -LiteralPath `$ErrLog -ErrorAction SilentlyContinue -Value ('[panoptix-heartbeat] wrapper FAILED to launch ' + `$PythonExe + ': ' + `$_.Exception.Message)
exit 1
}
exit `$proc.ExitCode
"@
Set-Content -LiteralPath $WrapperPath -Value $wrapper -Encoding UTF8

# ---- Pick a hidden launch method -------------------------------------------
# Prefer the wscript.exe VBS shim (GUI process, launches PowerShell with window
# style 0, so no console is created). Fall back to powershell.exe -WindowStyle
# Hidden when WSH is absent, disabled by policy, or blocked.
$useWsh = $false
$wscriptExe = (Get-Command 'wscript.exe' -ErrorAction SilentlyContinue).Source
if ($wscriptExe) {
    $probePath = Join-Path ([System.IO.Path]::GetTempPath()) ('panoptix-wsh-probe-' + [guid]::NewGuid().ToString('N') + '.vbs')
    try {
        [System.IO.File]::WriteAllText($probePath, 'WScript.Quit 0', [System.Text.Encoding]::ASCII)
        $probe = Start-Process -FilePath $wscriptExe -ArgumentList @('//B', '//Nologo', ('"{0}"' -f $probePath)) -Wait -PassThru
        $useWsh = ($probe.ExitCode -eq 0)
    } catch {
        $useWsh = $false
    } finally {
        Remove-Item -LiteralPath $probePath -ErrorAction SilentlyContinue
    }
}

if ($useWsh) {
    $LauncherPath = Join-Path $StateDir 'panoptix-heartbeat.vbs'
    $launcher = @"
Set sh = CreateObject("WScript.Shell")
sh.Run "powershell.exe -NoProfile -ExecutionPolicy Bypass -File ""$WrapperPath""", 0, False
"@
    Set-Content -LiteralPath $LauncherPath -Value $launcher -Encoding Unicode
    $taskExe = 'wscript.exe'
    $taskArgs = '//B //Nologo "{0}"' -f $LauncherPath
    Write-Host '[deploy] WSH available; using wscript.exe hidden launcher.'
} else {
    $taskExe = 'powershell.exe'
    $taskArgs = '-NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File "{0}"' -f $WrapperPath
    Write-Host '[deploy] WSH unavailable; using powershell.exe -WindowStyle Hidden.'
}

# ---- Register a per-user Scheduled Task (runs as the target user) ----------
$taskName = 'Panoptix\Heartbeat'
$action = New-ScheduledTaskAction -Execute $taskExe -Argument $taskArgs
$trigger = New-ScheduledTaskTrigger -AtLogOn -User ("{0}\{1}" -f $u.Domain, $u.User)
# Omit -RepetitionDuration entirely: on Windows PowerShell 5.1 [TimeSpan]::MaxValue
# overflows the Task Scheduler COM duration and either throws or silently disables
# repetition. Absent duration == repeat indefinitely, which is what we want.
$trigger.Repetition = (New-ScheduledTaskTrigger -Once -At (Get-Date) `
    -RepetitionInterval (New-TimeSpan -Minutes 10)).Repetition
$settings = New-ScheduledTaskSettingsSet -MultipleInstances IgnoreNew `
    -StartWhenAvailable -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries
$principal = New-ScheduledTaskPrincipal -UserId ("{0}\{1}" -f $u.Domain, $u.User) -RunLevel Limited
Register-ScheduledTask -TaskName $taskName -Action $action -Trigger $trigger `
    -Settings $settings -Principal $principal -Force | Out-Null
Write-Host "[deploy] Scheduled Task '$taskName' registered for $($u.User)."
Write-Host "[deploy] done (version $PANOPTIX_VERSION)."
