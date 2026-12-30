#!/usr/bin/env python3
"""Translate supported harness events into tiny read-only local messages."""
import json
import os
from pathlib import Path
import socket
import sys

PORT = 47184
LIMIT = 4 * 1024 * 1024


def text(value, limit):
    if not isinstance(value, str):
        return None
    return " ".join(value.splitlines()).strip()[:limit] or None


def tail_records(path, limit=262144):
    try:
        with path.open("rb") as f:
            f.seek(0, os.SEEK_END)
            size = f.tell()
            f.seek(max(0, size - limit))
            if size > limit:
                f.readline()
            for line in reversed(f.read(limit).splitlines()):
                try:
                    record = json.loads(line)
                    if isinstance(record, dict):
                        yield record
                except (ValueError, UnicodeError):
                    continue
    except OSError:
        return


def title_for(provider, payload, sid):
    for key in ("session_title", "session_name", "thread_name"):
        if title := text(payload.get(key), 200):
            return title
    if provider == "codex":
        root = Path(os.environ.get("CODEX_HOME", Path.home() / ".codex"))
        for item in tail_records(root / "session_index.jsonl"):
            if item.get("id") == sid:
                return text(item.get("thread_name"), 200)
    elif isinstance(payload.get("transcript_path"), str):
        try:
            root = Path(os.environ.get("CLAUDE_CONFIG_DIR", Path.home() / ".claude")).resolve()
            path = Path(payload["transcript_path"]).resolve()
            if path.suffix == ".jsonl" and root in path.parents:
                for item in tail_records(path):
                    if item.get("type") == "custom-title":
                        return text(item.get("customTitle"), 200)
                    if item.get("type") == "ai-title":
                        return text(item.get("aiTitle"), 200)
        except (OSError, ValueError, RuntimeError):
            pass
    return None


def normalize(provider, payload, lookup_title=True):
    if not isinstance(payload, dict) or provider not in ("codex", "claude"):
        return None
    hook = payload.get("hook_event_name")
    if provider == "codex" and payload.get("type") == "agent-turn-complete":
        hook = "TurnComplete"
    sid = text(payload.get("session_id") or payload.get("thread-id"), 256)
    if not sid:
        return None
    tool = payload.get("tool_name")
    tool_input = payload.get("tool_input")
    command = text(tool_input.get("command"), 1200) if isinstance(tool_input, dict) and tool in ("Bash", "shell_command", "exec_command") else None
    command_id = text(payload.get("tool_use_id"), 256)
    kind = None
    if hook == "UserPromptSubmit":
        kind = "turnStarted"
    elif hook == "PreToolUse":
        if tool == "AskUserQuestion":
            kind = "waiting"
        elif command:
            kind = "commandStarted"
    elif hook == "PermissionRequest":
        kind = "waiting"
    elif hook == "Notification" and payload.get("notification_type") == "permission_prompt":
        kind = "waiting"
    elif hook in ("PostToolUse", "PostToolUseFailure"):
        if command:
            kind = "commandFailed" if hook == "PostToolUseFailure" else "commandFinished"
            response = payload.get("tool_response")
            if isinstance(response, dict) and isinstance(response.get("exit_code"), int) and response["exit_code"] != 0:
                kind = "commandFailed"
        else:
            kind = "resumed"
    elif hook == "TurnComplete" or (provider == "claude" and hook == "Stop"):
        kind = "completed"
    elif hook in ("SessionEnd", "Interrupt"):
        kind = "ended"
    if not kind:
        return None
    event = {"version": 1, "provider": provider, "sessionId": sid, "kind": kind}
    for key, value in (
        ("turnId", text(payload.get("turn_id") or payload.get("turn-id"), 256)),
        ("title", title_for(provider, payload, sid) if lookup_title else None),
        ("commandId", command_id if command else None),
        ("command", command),
    ):
        if value:
            event[key] = value
    return event


def main():
    try:
        provider = sys.argv[1]
        # Codex notify passes the JSON as an argument; hooks use standard input.
        raw = sys.argv[2].encode() if len(sys.argv) > 2 else sys.stdin.buffer.read(LIMIT + 1)
        if len(raw) > LIMIT:
            return
        event = normalize(provider, json.loads(raw))
        if event:
            message = json.dumps(event, ensure_ascii=False).encode() + b"\n"
            if len(message) <= 8192:
                with socket.create_connection(("127.0.0.1", PORT), timeout=0.2) as sock:
                    sock.sendall(message)
    except (OSError, ValueError, TypeError, IndexError, UnicodeError):
        # Monitoring must never block the agent or alter a hook decision.
        pass


if __name__ == "__main__":
    main()
