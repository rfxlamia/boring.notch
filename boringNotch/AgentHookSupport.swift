import Foundation

/// Pure hook configuration and event parsing, shared with the bundled CLI.
enum AgentHookSupport {
    static let marker = "boring-notch-agent-v7"
    static func quote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    static func command(executable: String, provider: AgentProvider) -> String {
        "\(quote(executable)) \(provider.rawValue) \(marker)"
    }

    static func configured(_ data: Data?, provider: AgentProvider, command: String, enabled: Bool) throws -> Data? {
        var config: [String: Any] = [:]
        if let data {
            guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                throw CocoaError(.fileReadCorruptFile)
            }
            config = object
        }
        guard let existing = config["hooks"] as? [String: Any] ?? (config["hooks"] == nil ? [:] : nil) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        var hooks = existing
        var changed = false
        // Remove only our own, explicitly marked commands, never another application's hook.
        for event in Array(hooks.keys) {
            guard let groups = hooks[event] as? [[String: Any]] else { continue }
            var retained: [[String: Any]] = []
            for var group in groups {
                guard let handlers = group["hooks"] as? [[String: Any]] else {
                    retained.append(group); continue
                }
                let filtered = handlers.filter {
                    guard let c = $0["command"] as? String else { return true }
                    return c != command && !c.hasSuffix(" \(provider.rawValue) \(marker)")
                }
                if filtered.count != handlers.count {
                    changed = true
                    if filtered.isEmpty { continue }
                    group["hooks"] = filtered
                }
                retained.append(group)
            }
            if retained.isEmpty { hooks.removeValue(forKey: event) }
            else { hooks[event] = retained }
        }
        if enabled {
            let specs: [(String, String)] = provider == .codex
                ? [("UserPromptSubmit", ""), ("PreToolUse", "Bash"), ("PostToolUse", ""),
                   ("PermissionRequest", ""), ("Interrupt", ""), ("SessionEnd", "")]
                : [("UserPromptSubmit", ""), ("PreToolUse", "Bash|AskUserQuestion"), ("PostToolUse", ""),
                   ("PostToolUseFailure", ""), ("PermissionRequest", ""), ("Notification", "permission_prompt"),
                   ("Stop", ""), ("SessionEnd", "")]
            for (event, matcher) in specs {
                guard let groups = hooks[event] as? [[String: Any]] ?? (hooks[event] == nil ? [] : nil) else {
                    throw CocoaError(.fileReadCorruptFile)
                }
                var group: [String: Any] = ["hooks": [["type": "command", "command": command, "timeout": 1]]]
                if !matcher.isEmpty { group["matcher"] = matcher }
                hooks[event] = groups + [group]
            }
            changed = true
        }
        guard changed else { return nil }
        if hooks.isEmpty { config.removeValue(forKey: "hooks") }
        else { config["hooks"] = hooks }
        return try JSONSerialization.data(withJSONObject: config, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]) + Data([10])
    }

    static func text(_ value: Any?, limit: Int) -> String? {
        guard let value = value as? String else { return nil }
        let cleaned = value.components(separatedBy: .newlines).joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty ? nil : String(cleaned.prefix(limit))
    }

    static func normalize(provider: AgentProvider, payload: [String: Any]) -> AgentEvent? {
        guard let session = text(payload["session_id"], limit: 256), let hook = payload["hook_event_name"] as? String else { return nil }
        let tool = payload["tool_name"] as? String ?? ""
        let input = payload["tool_input"] as? [String: Any]
        let command = ["Bash", "shell_command", "exec_command"].contains(tool) ? text(input?["command"], limit: 1200) : nil
        let kind: AgentEventKind
        switch hook {
        case "UserPromptSubmit": kind = .turnStarted
        case "PreToolUse":
            if tool == "AskUserQuestion" { kind = .waiting }
            else if command != nil { kind = .commandStarted }
            else { return nil }
        case "PermissionRequest": kind = .waiting
        case "Notification" where payload["notification_type"] as? String == "permission_prompt": kind = .waiting
        case "PostToolUse", "PostToolUseFailure":
            if command != nil {
                let response = payload["tool_response"] as? [String: Any]
                let failed = hook == "PostToolUseFailure" || ((response?["exit_code"] as? Int ?? 0) != 0)
                kind = failed ? .commandFailed : .commandFinished
            } else { kind = .resumed }
        case "Stop" where provider == .claude: kind = .completed
        case "SessionEnd", "Interrupt": kind = .ended
        default: return nil
        }
        let title = ["session_title", "session_name", "thread_name"].compactMap { text(payload[$0], limit: 200) }.first
        return AgentEvent(provider: provider, sessionId: session,
                          turnId: text(payload["turn_id"], limit: 256), title: title, kind: kind,
                          commandId: command == nil ? nil : text(payload["tool_use_id"], limit: 256),
                          command: command, transcriptPath: text(payload["transcript_path"], limit: 4096))
    }

    /// Bounded reads, never persist or render transcript text. Drop partial first/last lines.
    static func tailRecords(_ url: URL, limit: Int = 262_144) -> [[String: Any]] {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return [] }
        defer { try? handle.close() }
        guard let size = try? handle.seekToEnd() else { return [] }
        let offset = size > UInt64(limit) ? size - UInt64(limit) : 0
        do {
            try handle.seek(toOffset: offset)
            guard let data = try handle.read(upToCount: limit) else { return [] }
            var lines = data.split(separator: 10, omittingEmptySubsequences: false)
            if offset > 0, !lines.isEmpty { lines.removeFirst() }
            if !lines.isEmpty { lines.removeLast() }
            return lines.reversed().compactMap { (try? JSONSerialization.jsonObject(with: Data($0))) as? [String: Any] }
        } catch { return [] }
    }

    static func terminalEvent(records: [[String: Any]], turnId: String, sessionId: String) -> AgentEvent? {
        for record in records {
            guard record["type"] as? String == "event_msg",
                  let payload = record["payload"] as? [String: Any],
                  payload["turn_id"] as? String == turnId else { continue }
            switch payload["type"] as? String {
            case "task_complete":
                let failed = payload["error"] != nil && !(payload["error"] is NSNull)
                return AgentEvent(provider: .codex, sessionId: sessionId, turnId: turnId, kind: failed ? .ended : .completed)
            case "turn_aborted": return AgentEvent(provider: .codex, sessionId: sessionId, turnId: turnId, kind: .ended)
            case "task_started": return nil
            default: continue
            }
        }
        return nil
    }
}
