import Foundation
import Network

@main
struct AgentBridge {
    static func main() {
        guard CommandLine.arguments.count >= 2,
              let provider = AgentProvider(rawValue: CommandLine.arguments[1]) else { return }
        let limit = 4 * 1024 * 1024
        var input = Data()
        while input.count <= limit {
            guard let chunk = try? FileHandle.standardInput.read(upToCount: min(65_536, limit + 1 - input.count)), !chunk.isEmpty else { break }
            input.append(chunk)
        }
        guard input.count <= limit,
              let payload = (try? JSONSerialization.jsonObject(with: input)) as? [String: Any],
              var event = AgentHookSupport.normalize(provider: provider, payload: payload) else { return }
        if event.title == nil {
            let env = ProcessInfo.processInfo.environment
            let home = FileManager.default.homeDirectoryForCurrentUser
            if provider == .codex {
                let root = env["CODEX_HOME"].map { URL(fileURLWithPath: $0) } ?? home.appendingPathComponent(".codex")
                event.title = AgentHookSupport.tailRecords(root.appendingPathComponent("session_index.jsonl"))
                    .first { $0["id"] as? String == event.sessionId }
                    .flatMap { AgentHookSupport.text($0["thread_name"], limit: 200) }
            } else if let path = event.transcriptPath {
                let root = (env["CLAUDE_CONFIG_DIR"].map { URL(fileURLWithPath: $0) } ?? home.appendingPathComponent(".claude"))
                    .resolvingSymlinksInPath()
                let file = URL(fileURLWithPath: path).resolvingSymlinksInPath()
                if file.path.hasPrefix(root.path + "/"), file.pathExtension == "jsonl" {
                    for record in AgentHookSupport.tailRecords(file) {
                        if record["type"] as? String == "custom-title" {
                            event.title = AgentHookSupport.text(record["customTitle"], limit: 200); break
                        }
                        if record["type"] as? String == "ai-title" {
                            event.title = AgentHookSupport.text(record["aiTitle"], limit: 200); break
                        }
                    }
                }
            }
        }
        guard event.isValid, var message = try? JSONEncoder().encode(event) else { return }
        message.append(10)
        guard message.count <= 8192 else { return }
        let connection = NWConnection(host: "127.0.0.1", port: 47184, using: .tcp)
        let done = DispatchSemaphore(value: 0)
        connection.stateUpdateHandler = { state in
            switch state {
            case .ready:
                connection.send(content: message, completion: .contentProcessed { _ in done.signal() })
            case .failed, .cancelled: done.signal()
            default: break
            }
        }
        connection.start(queue: DispatchQueue(label: "boringnotch.agent.bridge"))
        _ = done.wait(timeout: .now() + .milliseconds(350))
        connection.cancel()
        // Never return a hook decision or nonzero status to the harness.
    }
}
