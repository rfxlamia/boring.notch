#!/usr/bin/env python3
"""Opt-in installer; merge hooks, back up changed files, preserve other notify handlers."""
import json
import os
from pathlib import Path
import shlex
import shutil
import sys
import time

HOME = Path.home()
BRIDGE_DIR = HOME / ".local/share/boring-notch-agent"
BRIDGE = BRIDGE_DIR / "bridge.py"


def write_backup(path, contents):
    previous = path.read_text() if path.exists() else None
    if previous == contents:
        return
    path.parent.mkdir(parents=True, exist_ok=True)
    if path.exists():
        backup = path.with_name(path.name + ".boring-notch-backup-" + str(time.time_ns()))
        shutil.copy2(path, backup)
        print("Backup:", backup)
    temp = path.with_name(path.name + ".boring-notch-tmp-" + str(os.getpid()))
    try:
        with temp.open("x") as f:
            f.write(contents)
        temp.chmod(path.stat().st_mode & 0o777 if path.exists() else 0o600)
        temp.replace(path)
    finally:
        if temp.exists():
            temp.unlink()


def merge_hooks(path, provider, specs):
    config = json.loads(path.read_text()) if path.exists() else {}
    if not isinstance(config, dict):
        raise ValueError(f"Expected a JSON object: {path}")
    hooks = config.setdefault("hooks", {})
    command = shlex.join([sys.executable, str(BRIDGE), provider])
    for event, matcher in specs:
        groups = hooks.setdefault(event, [])
        if any(isinstance(group, dict) and group.get("matcher", "") == matcher and
               any(isinstance(h, dict) and h.get("command") == command for h in group.get("hooks", []))
               for group in groups):
            continue
        entry = {"hooks": [{"type": "command", "command": command}]}
        if matcher:
            entry["matcher"] = matcher
        groups.append(entry)
    write_backup(path, json.dumps(config, indent=2, ensure_ascii=False) + "\n")
    print("Installed", provider, "hooks in", path)


def codex_notify(config):
    original = config.read_text() if config.exists() else ""
    try:
        import tomllib
    except ImportError:
        print("Python 3.11+ required to safely edit Codex notify. Configure it manually:")
        print("notify = " + json.dumps([sys.executable, str(BRIDGE), "codex"]))
        return
    parsed = tomllib.loads(original)
    desired = [sys.executable, str(BRIDGE), "codex"]
    if "notify" in parsed:
        if parsed["notify"] != desired:
            print("Existing Codex notify preserved. Chain the bridge from your existing handler for Done notifications:")
            print(shlex.join(desired) + ' "$1"')
        return
    # Top-level TOML key must precede any [table].
    write_backup(config, "notify = " + json.dumps(desired, ensure_ascii=False) + "\n" + original)


def main():
    if sys.version_info < (3, 9):
        raise SystemExit("Python 3.9+ is required (3.11+ for automatic Codex notify setup).")
    providers = sys.argv[1:] or ["codex", "claude"]
    if any(p not in ("codex", "claude") for p in providers):
        raise SystemExit("Usage: python3 install.py [codex] [claude]")
    BRIDGE_DIR.mkdir(parents=True, exist_ok=True)
    shutil.copy2(Path(__file__).with_name("bridge.py"), BRIDGE)
    BRIDGE.chmod(0o700)
    if "codex" in providers:
        home = Path(os.environ.get("CODEX_HOME", HOME / ".codex"))
        merge_hooks(home / "hooks.json", "codex", [
            ("UserPromptSubmit", ""), ("PreToolUse", "Bash"), ("PostToolUse", ""),
            ("PermissionRequest", ""), ("Interrupt", ""), ("SessionEnd", ""),
        ])
        codex_notify(home / "config.toml")
    if "claude" in providers:
        home = Path(os.environ.get("CLAUDE_CONFIG_DIR", HOME / ".claude"))
        merge_hooks(home / "settings.json", "claude", [
            ("UserPromptSubmit", ""), ("PreToolUse", "Bash|AskUserQuestion"),
            ("PostToolUse", ""), ("PostToolUseFailure", ""),
            ("PermissionRequest", ""), ("Notification", "permission_prompt"),
            ("Stop", ""), ("SessionEnd", ""),
        ])
    print("Restart the selected harnesses and approve the hooks if prompted.")


if __name__ == "__main__":
    try:
        main()
    except (OSError, ValueError, TypeError, AttributeError) as error:
        raise SystemExit(f"Hook install stopped: {error}")
