import Foundation

@main
struct AgentActivityStateTests {
    static func main() {
        var state = AgentActivityState()
        func event(_ kind: AgentEventKind, _ id: String = "a", turn: String? = "t1", command: String? = nil, commandId: String? = nil, provider: AgentProvider = .codex) -> AgentEvent {
            AgentEvent(provider: provider, sessionId: id, turnId: turn, kind: kind, commandId: commandId, command: command)
        }
        precondition(state.apply(event(.turnStarted)))
        precondition(!state.apply(event(.turnStarted, "b")))
        precondition(!state.apply(event(.turnStarted, provider: .claude)))
        for i in 0..<4 {
            precondition(state.apply(event(.commandStarted, command: "test \(i)", commandId: "\(i)")))
            precondition(state.apply(event(.commandFinished, command: "test \(i)", commandId: "\(i)")))
        }
        precondition(state.session?.commands.count == 3)
        precondition(state.session?.commands.first?.text == "test 1")
        precondition(state.session?.phase == .running)
        precondition(state.apply(event(.commandStarted, command: "approve", commandId: "approval")))
        precondition(state.apply(event(.waiting, command: "approve")))
        precondition(state.session?.phase == .waiting)
        precondition(state.session?.commands.filter { $0.text == "approve" }.count == 1)
        precondition(state.apply(event(.commandFinished, command: "approve", commandId: "approval")))
        precondition(state.session?.phase == .running)
        precondition(!state.apply(event(.completed, turn: "stale")))
        precondition(state.apply(event(.completed)))
        precondition(state.session?.phase == .completed)
        precondition(!state.apply(event(.turnStarted, "b")))
        state.reset()
        precondition(state.session == nil)
        precondition(!state.apply(event(.completed)))
        precondition(state.apply(event(.turnStarted, "b")))
        precondition(state.apply(event(.ended, "b")))
        precondition(state.session == nil)
        try! testHooks()
        print("Agent activity and native hook tests passed")
    }

    static func testHooks() throws {
        let old = Data(#"{"theme":"dark","hooks":{"PreToolUse":[{"matcher":"Bash","hooks":[{"type":"command","command":"my-existing-hook"}]}]}}"#.utf8)
        let command = AgentHookSupport.command(executable: "/Applications/Boring Notch.app/Contents/Helpers/AgentBridge", provider: .codex)
        let enabled = try AgentHookSupport.configured(old, provider: .codex, command: command, enabled: true)!
        let again = try AgentHookSupport.configured(enabled, provider: .codex, command: command, enabled: true)!
        precondition(enabled == again, "Connect must be idempotent")
        let disabled = try AgentHookSupport.configured(again, provider: .codex, command: command, enabled: false)!
        let existing = try JSONSerialization.jsonObject(with: old) as! NSDictionary
        let restored = try JSONSerialization.jsonObject(with: disabled) as! NSDictionary
        precondition(existing == restored, "Disconnect must preserve unrelated config")
        let payload: [String: Any] = ["session_id": "a", "turn_id": "t", "hook_event_name": "PreToolUse",
                                      "tool_name": "Bash", "tool_input": ["command": "git status"],
                                      "transcript_path": "/tmp/rollout-a.jsonl", "prompt": "not sent"]
        let event = AgentHookSupport.normalize(provider: .codex, payload: payload)!
        precondition(event.kind == .commandStarted && event.command == "git status")
        let encoded = try JSONEncoder().encode(event)
        precondition(!String(decoding: encoded, as: UTF8.self).contains("not sent"))
        precondition(AgentHookSupport.normalize(provider: .codex, payload: ["session_id": "a", "hook_event_name": "Stop"]) == nil)
        let entry: [String: Any] = ["type": "event_msg", "payload": ["type": "task_complete", "turn_id": "t"]]
        precondition(AgentHookSupport.terminalEvent(records: [entry], turnId: "t", sessionId: "a")?.kind == .completed)
        precondition(AgentHookSupport.terminalEvent(records: [entry], turnId: "stale", sessionId: "a") == nil)
        let wait = AgentHookSupport.normalize(provider: .claude, payload: ["session_id": "a", "hook_event_name": "PreToolUse", "tool_name": "AskUserQuestion"])
        precondition(wait?.kind == .waiting)
    }
}
