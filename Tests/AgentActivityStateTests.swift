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
        print("Agent activity state tests passed")
    }
}
