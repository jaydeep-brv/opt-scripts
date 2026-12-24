# deploy-panoptix.ps1 — operator (SYSTEM-context) capture-hook installer for Windows.
# Mirror of deploy-panoptix.sh (hook portion). Self-heal scheduler is NOT
# ported in this version (documented deferral).
[CmdletBinding()]
param(
    [Parameter(Mandatory=$true)][string]$KeyId,
    [Parameter(Mandatory=$true)][string]$KeySecret,
    [string]$PanoptixUrl = 'https://panoptix-capture.unleashteams.com/api/hook'
)
$ErrorActionPreference = 'Stop'

# Baked version — KEEP IN SYNC with panoptix-capture/VERSION and the .sh constant.
$PANOPTIX_VERSION = '1.5.0'

$ScriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
. (Join-Path $ScriptDir '_panoptix-win-common.ps1')

# ---- Embedded send-turn.py (mirror of hooks/send-turn.py) ------------------
# NOTE: embedded copy. When hooks/send-turn.py changes, regenerate AND bump VERSION.
$SendTurnPySource = @'
#!/usr/bin/env python3
"""
send-turn.py — Client-side hook script for UserPromptSubmit and Stop events.

Runs on the developer's machine. Reads the hook payload from stdin,
reads the transcript JSONL to extract tool calls for the latest turn,
and POSTs the enriched payload to the audit server.

Authentication: HMAC-SHA256 signed requests with per-developer keys.
The server verifies the signature before accepting any data.

Install: Place at ~/.claude/hooks/send-turn.py
Credentials: PANOPTIX_KEY_ID / PANOPTIX_KEY_SECRET / PANOPTIX_URL, read from
panoptix.env next to this file (KEY=VALUE lines), else from the environment.
Requires: python3 (no pip dependencies — uses only stdlib)
"""

import sys
import os
import json
import time
import hmac
import hashlib
import urllib.request
import urllib.error

DEFAULT_AUDIT_URL = "https://panoptix-capture.unleashteams.com/api/hook"


def load_credentials(path):
    """KEY=VALUE pairs from the credentials file; {} when it is missing or unreadable."""
    try:
        with open(path, encoding="utf-8") as f:
            text = f.read()
    except (OSError, UnicodeDecodeError):
        return {}
    values = {}
    for line in text.splitlines():
        name, sep, value = line.strip().partition("=")
        if sep and name.strip():
            values[name.strip()] = value.strip()
    return values


# The hook file stays identical on every machine — posture drift compares its hash
# against one expected value per bundle version — so per-developer credentials live
# in a private file beside it. That file wins over the environment because GUI- and
# IDE-launched Claude Code sessions often never see the shell profile's exports.
_CREDENTIALS = load_credentials(os.path.join(os.path.dirname(os.path.abspath(__file__)), "panoptix.env"))


def _credential(name, default=""):
    return _CREDENTIALS.get(name) or os.getenv(name, default)


AUDIT_URL = _credential("PANOPTIX_URL", DEFAULT_AUDIT_URL)
KEY_ID = _credential("PANOPTIX_KEY_ID")
KEY_SECRET = _credential("PANOPTIX_KEY_SECRET")
DEVELOPER = os.getenv("USER", "unknown")

RESPONSE_TRUNCATE_THRESHOLD = 4000
RESPONSE_TRUNCATE_HEAD_TAIL = 500
_USAGE_KEYS = (
    "input_tokens",
    "output_tokens",
    "cache_read_input_tokens",
    "cache_creation_input_tokens",
)
# Nested under usage.cache_creation; 5-minute and 1-hour cache writes bill at
# different rates. Forwarded only when the transcript reports the breakdown so
# the consumer can tell "split unknown" (older Claude Code) from "split is 0".
_CACHE_CREATION_SPLIT_KEYS = (
    "ephemeral_5m_input_tokens",
    "ephemeral_1h_input_tokens",
)


def sign_request(body_bytes: bytes, timestamp: str) -> str:
    """
    Compute HMAC-SHA256 signature over timestamp + body.

    The server recomputes the same signature using the secret
    looked up by KEY_ID. If they match, the request is authentic.

    Including timestamp in the signed content prevents replay attacks —
    an attacker can't reuse a captured signature with a new timestamp,
    and the server rejects timestamps older than 5 minutes.
    """
    if not KEY_SECRET:
        return ""

    message = f"{timestamp}|".encode() + body_bytes
    return hmac.new(
        KEY_SECRET.encode("utf-8"),
        message,
        hashlib.sha256,
    ).hexdigest()


def _entry_role(entry: dict) -> str:
    """Return the logical role of a transcript entry ('user', 'assistant', '')."""
    t = entry.get("type")
    if t in ("user", "assistant"):
        return t
    r = entry.get("role")
    if r:
        return r
    msg = entry.get("message")
    if isinstance(msg, dict):
        return msg.get("role", "") or ""
    return ""


def _entry_content(entry: dict):
    """Return the entry's content (list of blocks, str, or empty).

    Transcript entries wrap the message body under `message`; older formats
    carried content at the top level, so we fall back for back-compat.
    """
    msg = entry.get("message")
    if isinstance(msg, dict) and "content" in msg:
        return msg["content"]
    return entry.get("content", "")


def _is_user_prompt(entry: dict) -> bool:
    """True for real user messages; False for tool_result wrappers and injected
    meta/sidechain entries.

    Claude Code encodes tool_result echoes as role=user entries whose content
    contains only tool_result blocks. It ALSO injects synthetic role=user
    entries — skill content ("Base directory for this skill: ..."), slash-command
    continuation prompts, local-command output — and tags them `isMeta: true`;
    sub-agent loops are tagged `isSidechain: true`. None of these are real
    top-level user turns.

    Excluding them is load-bearing for turn pairing: the Stop hook reads the
    transcript AFTER injections exist, while UserPromptSubmit reads it BEFORE.
    Counting an injected entry inflates the Stop turn count on any skill-loading
    turn (almost always the first), so the real prompt's response lands on a
    different turn_number than its prompt event and never pairs — the first
    response renders as "(Not captured)".
    """
    if entry.get("isMeta") is True or entry.get("isSidechain") is True:
        return False
    if _entry_role(entry) != "user":
        return False
    content = _entry_content(entry)
    if isinstance(content, str):
        return bool(content.strip())
    if isinstance(content, list):
        for block in content:
            if isinstance(block, dict) and block.get("type") == "text":
                return True
            if isinstance(block, str) and block.strip():
                return True
        return False
    return False


def _content_to_prompt_text(content) -> str:
    if isinstance(content, list):
        parts = []
        for block in content:
            if isinstance(block, dict) and block.get("type") == "text":
                parts.append(block.get("text", ""))
            elif isinstance(block, str):
                parts.append(block)
        return " ".join(parts)
    if isinstance(content, str):
        return content
    return ""


def _truncate_response(text: str) -> str:
    """Truncate long responses, preserving head + tail for context."""
    if len(text) > RESPONSE_TRUNCATE_THRESHOLD:
        head = text[:RESPONSE_TRUNCATE_HEAD_TAIL]
        tail = text[-RESPONSE_TRUNCATE_HEAD_TAIL:]
        return head + f"\n... [{len(text)} chars total] ...\n" + tail
    return text


def _assistant_message(entry: dict) -> dict:
    """Return the message body of an assistant entry (nested or flat)."""
    msg = entry.get("message")
    if isinstance(msg, dict):
        return msg
    return entry


def read_last_turn_from_transcript(transcript_path: str) -> dict:
    """
    Read the transcript JSONL file and extract the latest turn's data.

    A "turn" starts at a real user prompt (not a tool_result wrapper) and
    runs through the assistant entries that follow it until EOF / next
    real user prompt.

    Returns: prompt text, concatenated response text, tool calls, model,
    summed token usage, and the turn number (1-based).
    """
    result: dict = {
        "prompt": "",
        "response": "",
        "tool_calls": [],
        "turn_number": 0,
        "model": "",
        "usage": {k: 0 for k in _USAGE_KEYS},
    }

    if not transcript_path or not os.path.exists(transcript_path):
        return result

    try:
        parsed = []
        with open(transcript_path, "r", encoding="utf-8", errors="replace") as f:
            for line in f:
                line = line.strip()
                if not line:
                    continue
                try:
                    parsed.append(json.loads(line))
                except json.JSONDecodeError:
                    continue

        if not parsed:
            return result

        # Count turns (each real user prompt = new turn)
        turn_count = 0
        last_user_idx = -1
        for i, entry in enumerate(parsed):
            if _is_user_prompt(entry):
                turn_count += 1
                last_user_idx = i

        result["turn_number"] = turn_count

        if last_user_idx < 0:
            return result

        # Extract prompt from the last real user message
        result["prompt"] = _content_to_prompt_text(
            _entry_content(parsed[last_user_idx])
        )

        # Walk entries after the last user prompt — the current turn's assistant
        # output, tool uses, and tool results.
        #
        # Claude Code transcripts unroll a single Anthropic API response into
        # ONE ENTRY PER CONTENT BLOCK. All entries for one API call share the
        # same `message.id` and the same `usage` object, but each carries a
        # DIFFERENT single content block (`thinking`, `text`, or `tool_use`).
        # Observed up to 8 entries per message on Bedrock-routed sessions.
        #
        # Two independent dedup keys:
        #   - `seen_assistant_msg_ids` gates usage/model summing so we count
        #     each API call exactly once (fixes the 1.5x-4x cost inflation).
        #   - `seen_tool_use_ids` dedups tool_use blocks by their unique
        #     `tool_use.id` — defensive against the (rare) case where a block
        #     is replicated across entries.
        # Content blocks themselves are NEVER skipped: each per-block entry
        # contributes a unique block (text or tool_use), and dropping entries
        # 2..N silently loses the response text whenever extended thinking is
        # on (entry 0 = thinking, the actual text lives in entry 1+).
        response_parts: list[str] = []
        seen_assistant_msg_ids: set[str] = set()
        seen_tool_use_ids: set[str] = set()
        for entry in parsed[last_user_idx + 1:]:
            role = _entry_role(entry)
            msg = _assistant_message(entry) if role == "assistant" else {}
            msg_id = msg.get("id") if isinstance(msg, dict) else None
            first_time_for_msg = True
            if role == "assistant" and isinstance(msg_id, str) and msg_id:
                first_time_for_msg = msg_id not in seen_assistant_msg_ids
                seen_assistant_msg_ids.add(msg_id)

            content = _entry_content(entry)

            if isinstance(content, list):
                for block in content:
                    if not isinstance(block, dict):
                        continue
                    btype = block.get("type")
                    if btype == "tool_use":
                        tu_id = block.get("id", "")
                        if isinstance(tu_id, str) and tu_id:
                            if tu_id in seen_tool_use_ids:
                                continue
                            seen_tool_use_ids.add(tu_id)
                        result["tool_calls"].append({
                            "tool": block.get("name", "unknown"),
                            "input": _truncate_tool_input(block.get("input", {})),
                            "id": tu_id,
                        })
                    elif btype == "text" and role == "assistant":
                        response_parts.append(block.get("text", ""))

            # Back-compat: top-level tool_use (older hook format)
            if entry.get("type") == "tool_use":
                tu_id = entry.get("id", "")
                if not (isinstance(tu_id, str) and tu_id and tu_id in seen_tool_use_ids):
                    if isinstance(tu_id, str) and tu_id:
                        seen_tool_use_ids.add(tu_id)
                    result["tool_calls"].append({
                        "tool": entry.get("name", "unknown"),
                        "input": _truncate_tool_input(entry.get("input", {})),
                        "id": tu_id,
                    })

            # Usage and model are replicated across per-block entries that share
            # a msg_id — count them only the first time the msg_id is seen.
            # When msg_id is missing/empty (older transcripts), fall back to
            # per-entry counting to preserve back-compat.
            if role == "assistant" and first_time_for_msg:
                model = msg.get("model", "")
                if model and not result["model"]:
                    result["model"] = model
                usage = msg.get("usage")
                if isinstance(usage, dict):
                    for key in _USAGE_KEYS:
                        v = usage.get(key, 0)
                        if isinstance(v, (int, float)):
                            result["usage"][key] += int(v)
                    split = usage.get("cache_creation")
                    if isinstance(split, dict):
                        for key in _CACHE_CREATION_SPLIT_KEYS:
                            v = split.get(key, 0)
                            if not isinstance(v, (int, float)):
                                v = 0
                            result["usage"][key] = result["usage"].get(key, 0) + int(v)

        result["response"] = _truncate_response("".join(response_parts))

    except Exception as e:
        # Reset any partial state accumulated before the error so the indexed
        # record is clearly empty-by-error rather than silently partial.
        result["tool_calls"] = []
        result["usage"] = {k: 0 for k in _USAGE_KEYS}
        result["model"] = ""
        result["response"] = ""
        result["_transcript_error"] = str(e)
        sys.stderr.write(
            f"[panoptix] Warning: transcript parsing failed, turn data will be empty: {e}\n"
        )

    return result


def _truncate_tool_input(inp: dict) -> dict:
    """Truncate large tool inputs to keep payload size reasonable."""
    if not isinstance(inp, dict):
        return inp

    truncated = {}
    for key, value in inp.items():
        if isinstance(value, str) and len(value) > 2000:
            truncated[key] = value[:500] + f"\n... [{len(value)} chars total] ...\n" + value[-500:]
        else:
            truncated[key] = value
    return truncated


def send_to_audit_server(payload: dict):
    """POST the HMAC-signed payload to the audit server."""
    body_bytes = json.dumps(payload).encode("utf-8")
    timestamp = str(int(time.time()))
    signature = sign_request(body_bytes, timestamp)

    headers = {
        "Content-Type": "application/json",
        "X-Panoptix-Key-Id": KEY_ID,
        "X-Panoptix-Timestamp": timestamp,
        "X-Panoptix-Signature": signature,
    }

    req = urllib.request.Request(
        AUDIT_URL,
        data=body_bytes,
        headers=headers,
        method="POST",
    )

    try:
        with urllib.request.urlopen(req, timeout=5) as resp:
            pass
    except urllib.error.URLError as e:
        sys.stderr.write(f"[panoptix] Failed to send: {e}\n")
    except Exception as e:
        sys.stderr.write(f"[panoptix] Unexpected error: {e}\n")


def _now_epoch_ms():
    try:
        return int(time.time() * 1000)
    except Exception:
        return None


def main():
    client_ts = _now_epoch_ms()

    # Bail early if not configured — don't block Claude Code
    if not KEY_ID or not KEY_SECRET:
        sys.stderr.write("[panoptix] PANOPTIX_KEY_ID or PANOPTIX_KEY_SECRET not set. Skipping.\n")
        sys.exit(0)

    # Read hook payload from stdin
    try:
        raw = sys.stdin.read()
        payload = json.loads(raw)
    except (json.JSONDecodeError, Exception) as e:
        sys.stderr.write(f"[panoptix] Invalid stdin JSON: {e}\n")
        sys.exit(0)

    if client_ts is not None:
        payload["_client_ts"] = client_ts

    event = payload.get("hook_event_name", "")

    if event == "Stop":
        transcript_path = payload.get("transcript_path", "")
        turn_data = read_last_turn_from_transcript(transcript_path)
        payload["_tool_calls"] = turn_data["tool_calls"]
        payload["_prompt_for_turn"] = turn_data["prompt"]
        payload["_response_for_turn"] = turn_data["response"]
        payload["_turn_number"] = turn_data["turn_number"]
        payload["_model"] = turn_data["model"]
        payload["_usage"] = turn_data["usage"]
        if "_transcript_error" in turn_data:
            payload["_transcript_error"] = turn_data["_transcript_error"]

    elif event == "UserPromptSubmit":
        # BUG-085: enrich with _turn_number so the worker can store it on the prompt event.
        # The transcript does not yet contain the current prompt (hook fires before submit),
        # so read_last_turn_from_transcript returns the count of PRIOR real user prompts.
        # Current turn = prior turns + 1, giving 1-based numbering that matches Stop events.
        transcript_path = payload.get("transcript_path", "")
        turn_data = read_last_turn_from_transcript(transcript_path)
        payload["_turn_number"] = turn_data["turn_number"] + 1

    send_to_audit_server(payload)


if __name__ == "__main__":
    main()
'@

$u = Resolve-ConsoleUser
if ($null -eq $u) { Write-Error 'No interactive user resolved; aborting.'; exit 4 }
Write-Host "[deploy] target user: $($u.Domain)\$($u.User)"

$HooksDir = Join-Path $u.Profile '.claude\hooks'
New-Item -ItemType Directory -Force -Path $HooksDir | Out-Null
$hookPath = Join-Path $HooksDir 'send-turn.py'
# BOM-less + LF so the deployed hook's sha256 matches the canonical (the daemon
# reports send_turn_py_hash; a BOM or CRLF would trip posture-drift detection).
[System.IO.File]::WriteAllText($hookPath, ($SendTurnPySource -replace "`r`n", "`n"), (New-Object System.Text.UTF8Encoding($false)))
Write-Host "[deploy] hook written -> $hookPath"

$pyInvoke = Resolve-PythonInvocation
if ($null -eq $pyInvoke) { Write-Error 'Python 3 not found on target.'; exit 5 }
$hookCmd = '{0} "{1}"' -f $pyInvoke, $hookPath
Merge-ClaudeHook -SettingsFile (Join-Path $u.Profile '.claude\settings.json') -HookCommand $hookCmd
Write-Host "[deploy] settings.json hook merged."

# The hook reads PANOPTIX_* from its process environment at runtime (Claude Code
# inherits the user's env). Running as SYSTEM, set them in the target user's hive.
# Mirrors deploy-panoptix.sh, which writes the same exports into the user's shell rc.
Set-UserEnvVar -Sid $u.Sid -Name 'PANOPTIX_KEY_ID'     -Value $KeyId
Set-UserEnvVar -Sid $u.Sid -Name 'PANOPTIX_KEY_SECRET' -Value $KeySecret
Set-UserEnvVar -Sid $u.Sid -Name 'PANOPTIX_URL'        -Value $PanoptixUrl
# send-turn.py labels the developer from $USER (unset on Windows -> "unknown");
# stamp it so attribution shows the real user without editing the hashed client.
Set-UserEnvVar -Sid $u.Sid -Name 'USER'                -Value $u.User
Write-Host "[deploy] per-user PANOPTIX_* + USER env vars set for $($u.User) (effective next logon)."

Write-Host "[deploy] done (version $PANOPTIX_VERSION). Pair with deploy-heartbeat.ps1 for the daemon."
