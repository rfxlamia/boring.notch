import importlib.util
from pathlib import Path
import json
import os
import subprocess
import sys
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "Scripts/agent-hooks/bridge.py"
spec = importlib.util.spec_from_file_location("bridge", SCRIPT)
bridge = importlib.util.module_from_spec(spec)
spec.loader.exec_module(bridge)


class BridgeTests(unittest.TestCase):
    def test_command(self):
        event = bridge.normalize("codex", {"session_id": "a", "turn_id": "t", "hook_event_name": "PreToolUse",
            "tool_name": "Bash", "tool_use_id": "c", "tool_input": {"command": "git status\n--short"},
            "input-messages": ["secret prompt"]}, False)
        self.assertEqual(event["kind"], "commandStarted")
        self.assertEqual(event["command"], "git status --short")
        self.assertNotIn("secret prompt", json.dumps(event))

    def test_completion(self):
        event = bridge.normalize("codex", {"type": "agent-turn-complete", "thread-id": "a", "turn-id": "t",
            "last-assistant-message": "not forwarded"}, False)
        self.assertEqual(event["kind"], "completed")
        self.assertEqual(event["sessionId"], "a")
        self.assertNotIn("last-assistant-message", event)
        self.assertIsNone(bridge.normalize("codex", {"session_id": "a", "hook_event_name": "Stop"}, False))

    def test_waiting(self):
        event = bridge.normalize("claude", {"session_id": "a", "hook_event_name": "PreToolUse",
            "tool_name": "AskUserQuestion"}, False)
        self.assertEqual(event["kind"], "waiting")
        self.assertNotIn("command", event)

    def test_installer_preserves_config(self):
        with tempfile.TemporaryDirectory() as tmp:
            home = Path(tmp)
            codex = home / ".codex"
            codex.mkdir()
            (codex / "config.toml").write_text('notify = ["custom"]\n[features]\nfoo = true\n')
            (codex / "hooks.json").write_text('{"hooks":{"PreToolUse":[{"matcher":"Bash","hooks":[{"type":"command","command":"custom"}]}]}}')
            env = {**os.environ, "HOME": tmp, "CODEX_HOME": str(codex), "CLAUDE_CONFIG_DIR": str(home / ".claude")}
            install = [sys.executable, str(ROOT / "Scripts/agent-hooks/install.py")]
            subprocess.run(install, env=env, check=True, capture_output=True)
            first = (codex / "hooks.json").read_text()
            subprocess.run(install, env=env, check=True, capture_output=True)
            self.assertEqual(first, (codex / "hooks.json").read_text())
            self.assertIn('"command": "custom"', first)
            self.assertIn('notify = ["custom"]', (codex / "config.toml").read_text())


if __name__ == "__main__":
    unittest.main()
