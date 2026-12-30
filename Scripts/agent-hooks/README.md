# Agent activity (V7 MVP)

The Agent tab follows the first Codex or Claude Code session that submits a prompt or emits a command/waiting event. Other sessions are ignored while it is held. There are at most three command rows, with one line per command. A check means the command returned (not that it necessarily succeeded). The collapsed notch shows a running indicator, Input when permission or a supported question is pending, and Done for five seconds after turn completion. No navigation into a harness, reply, approval controls, session picker, assistant output, or multi-session registry.

## Install

1. Download the `boring-notch-agent-dmg` artifact from the [Build Agent MVP DMG workflow](https://github.com/rfxlamia/boring.notch/actions), unzip it and open the DMG. Quit the original Boring Notch first; the fork retains its bundle identifier and replaces it. Drag Boring Notch to Applications.
2. This personal fork is ad-hoc signed, not Apple-notarized. Verify the checksum and source before running it. macOS may require explicit approval in Privacy & Security. The fork workflow disables the upstream Sparkle updater to prevent replacing this build.
3. Launch the app. In Terminal, run the hook installer (requires python3 3.9+, preferably 3.11+):

   ```sh
   python3 "/Volumes/Boring Notch Agent/Agent Hooks/install.py"
   ```

   Add `codex` or `claude` at the end to install only one harness.

4. Restart your local Codex/Claude Code sessions. Codex may require you to review/trust the new hooks using its hook management UI or command. Submit a prompt and run a shell command. Open the notch or choose the Agent tab.

The installer merges user-scope hooks, backs up changed configuration files, and copies the bridge to `~/.local/share/boring-notch-agent/bridge.py`. Existing unrelated hook entries are retained. If Codex already has a notify handler, the installer preserves it and prints a command for manually chaining the bridge; until then, Codex Done will not appear. The standard Codex notify event is used rather than its potentially blocked Stop hook. Claude Stop is the supported completion signal; another Stop hook may continue the turn, in which case subsequent activity cancels Done.

## Scope and limitations

- Local harness execution only; remote/cloud/SSH sessions require their own event transport and are not supported.
- Read-only, best-effort events over TCP loopback (127.0.0.1:47184); no cloud, transcript output, prompt, or command execution by the app. Local processes can spoof the unauthenticated endpoint. Displayed commands may include sensitive arguments, so disable/remove hooks before handling secrets or screen sharing.
- Session names are best-effort from explicit harness metadata or bounded local session-index/title records. If unavailable, the app shows Untitled session.
- Waiting relies on supported permission/question events. Not every harness/UI or approval mode emits those events.
- If a process is killed without a completion/termination event, use the notch context menu **Reset agent monitoring**. Hooks do not replay past activity; the next event may claim the session.
- To uninstall hooks, remove only the entries invoking the copied bridge from the harness configuration, or restore the timestamped backup if no other changes were made. Remove the bridge directory afterward.
- App build and Swift reducer tests run on the GitHub-hosted macOS runner. Python bridge tests also run on other platforms.

Hook references: [Codex hooks](https://developers.openai.com/codex/hooks), [Codex configuration](https://developers.openai.com/codex/config-reference), [Claude Code hooks](https://code.claude.com/docs/en/hooks).
