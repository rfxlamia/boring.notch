# Agent activity (V7 MVP)

One active Codex or Claude Code session, at most three single-line command rows, and compact running / Input / Done state. The first detected session wins; no session registry, external session navigation, approval or reply controls.

## Install and connect

1. Download the `boring-notch-agent-dmg` artifact from [GitHub Actions](https://github.com/rfxlamia/boring.notch/actions), unzip, open the DMG, and drag **Boring Notch.app** to Applications. Quit the original version first. The fork retains its bundle ID and replaces the upstream app.
2. The build is ad-hoc signed, not Apple-notarized. Verify source and checksum before opening. macOS may require explicit approval in Privacy & Security. The fork workflow disables the upstream updater.
3. Open Boring Notch → Agent tab → **Connect** next to Codex or Claude Code. In the macOS folder picker select that agent's configuration folder (normally `~/.codex` or `~/.claude`). Only select the relevant folder, not your entire home directory. Boring Notch stores a security-scoped bookmark for this access.
4. Restart the harness if necessary. Codex requires review/trust of newly added hooks using its own hook management UI. Then submit a prompt. There is no terminal setup command, Python/runtime installation, or Keychain prompt.
5. **Disconnect** removes the fork's own hook entries and leaves unrelated configuration intact. The app backs up the prior JSON configuration on each edit. Move the app to Applications before connecting and keep it there; the hook invokes its bundled native helper.

## How it works

- A native Swift executable bundled in the app translates supported harness hooks into bounded local events. The app never sends a decision back to a harness. Both providers' existing configurations are preserved; no changes to Codex `config.toml` or its `notify`.
- Codex completion: observe `task_complete` / `turn_aborted` for the current turn in its rollout JSONL file (size check once per second only while tracking that turn, bounded tail read on changes). No recursive session discovery or polling other sessions. This relies on the hook's transcript path pointing to a rollout within the selected sessions folder.
- Claude completion: observe the Stop lifecycle hook; another Stop hook may continue the turn, in which case subsequent activity cancels Done. Done holds for five seconds.
- Only hook metadata, commands and terminal turn markers are processed; no password, provider credential, quota API, prompt or assistant output is sent or retained. The local unauthenticated TCP endpoint accepts loopback events only; local processes could spoof an event.
- Titles are best-effort from available harness metadata; an absent title displays Untitled session. Waiting relies on the harness emitting supported permission/question events. Command check means returned, not necessarily successful.
- Remote/cloud/SSH execution is out of scope. If a process dies without a termination event or its rollout is unavailable, use **Reset agent monitoring** from the notch context menu.
- Swift state/configuration/normalization tests and app build run on the macOS CI runner. Real harness and sandbox picker smoke tests should also be performed on a Mac.

Hook references: [Codex hooks](https://developers.openai.com/codex/hooks), [Claude Code hooks](https://code.claude.com/docs/en/hooks).
