import Foundation

enum AgentProvider: String, Codable {
    case codex, claude
    var label: String { self == .codex ? "Codex" : "Claude Code" }
}

enum AgentEventKind: String, Codable {
    case turnStarted, commandStarted, commandFinished, commandFailed, waiting, resumed, completed, ended
}

struct AgentEvent: Codable {
    var version = 1
    let provider: AgentProvider
    let sessionId: String
    var turnId: String? = nil
    var title: String? = nil
    let kind: AgentEventKind
    var commandId: String? = nil
    var command: String? = nil
    var transcriptPath: String? = nil

    var isValid: Bool {
        version == 1 && !sessionId.isEmpty && sessionId.count <= 256
            && (turnId?.count ?? 0) <= 256 && (title?.count ?? 0) <= 200
            && (commandId?.count ?? 0) <= 256 && (command?.count ?? 0) <= 1200
            && (transcriptPath?.count ?? 0) <= 4096
    }
}

enum AgentPhase { case running, waiting, completed }
enum AgentCommandPhase { case running, waiting, returned, failed }

struct AgentCommand: Identifiable {
    let id: String
    let text: String
    var phase: AgentCommandPhase
}

struct AgentSession {
    let provider: AgentProvider
    let id: String
    var turnId: String?
    var title: String?
    var phase: AgentPhase = .running
    var commands: [AgentCommand] = []
}

/// Holds exactly one session and three commands; no session registry, history or polling.
struct AgentActivityState {
    private(set) var session: AgentSession?

    mutating func reset() { session = nil }

    @discardableResult
    mutating func apply(_ event: AgentEvent) -> Bool {
        guard event.isValid else { return false }
        if let current = session {
            guard current.id == event.sessionId, current.provider == event.provider else { return false }
            if event.kind != .turnStarted,
               let activeTurn = current.turnId, let incomingTurn = event.turnId,
               activeTurn != incomingTurn { return false }
            if current.phase == .completed {
                // Claude Stop can be followed by a continuation if another hook blocks it.
                guard [.turnStarted, .commandStarted, .waiting, .resumed].contains(event.kind) else { return false }
            }
        } else {
            guard [.turnStarted, .commandStarted, .waiting].contains(event.kind) else { return false }
        }

        if event.kind == .ended {
            reset()
            return true
        }
        var current = session ?? AgentSession(provider: event.provider, id: event.sessionId, turnId: event.turnId)
        if event.kind == .turnStarted {
            if current.phase == .completed || event.turnId == nil || current.turnId != event.turnId {
                current.commands.removeAll()
            }
            current.turnId = event.turnId
        } else if current.turnId == nil {
            current.turnId = event.turnId
        }
        if let title = event.title, !title.isEmpty { current.title = title }

        let command = event.command?.trimmingCharacters(in: .whitespacesAndNewlines)
        // PermissionRequest need not contain a tool-use ID. Match only an unresolved command.
        let matching = current.commands.lastIndex {
            if let id = event.commandId, $0.id == id { return true }
            return command != nil && $0.text == command && ($0.phase == .running || $0.phase == .waiting)
                && (event.commandId == nil || $0.id.hasPrefix("permission:"))
        }
        switch event.kind {
        case .turnStarted, .resumed:
            current.phase = .running
        case .commandStarted, .waiting:
            current.phase = event.kind == .waiting ? .waiting : .running
            let phase: AgentCommandPhase = event.kind == .waiting ? .waiting : .running
            if let command, !command.isEmpty {
                if let matching {
                    let previous = current.commands[matching]
                    current.commands[matching] = AgentCommand(id: event.commandId ?? previous.id, text: command, phase: phase)
                } else {
                    current.commands.append(AgentCommand(id: event.commandId ?? "permission:" + UUID().uuidString, text: command, phase: phase))
                    if current.commands.count > 3 { current.commands.removeFirst() }
                }
            }
        case .commandFinished, .commandFailed:
            if let matching {
                current.commands[matching].phase = event.kind == .commandFailed ? .failed : .returned
            }
            if current.phase != .completed {
                current.phase = current.commands.contains(where: { $0.phase == .waiting }) ? .waiting : .running
            }
        case .completed:
            current.phase = .completed
        case .ended:
            break
        }
        session = current
        return true
    }
}
