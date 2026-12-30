import Foundation
import Network
import SwiftUI
import os

/// The bridge is read-only. Accept a single bounded JSON line from loopback only.
private final class AgentEventServer {
    private let queue = DispatchQueue(label: "boringnotch.agent.events")
    private let listener: NWListener
    private static let maxBytes = 8192

    init(onEvent: @escaping (AgentEvent) -> Void) throws {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: 47184)
        listener = try NWListener(using: parameters)
        listener.stateUpdateHandler = { state in
            if case .failed(let error) = state {
                Logger(subsystem: "theboringteam.boringnotch", category: "Agent").error("Agent listener failed: \(error.localizedDescription)")
            }
        }
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else { connection.cancel(); return }
            guard case .hostPort(let host, _) = connection.endpoint,
                  case .ipv4(let ip) = host, ip == IPv4Address("127.0.0.1") else {
                connection.cancel()
                return
            }
            connection.start(queue: self.queue)
            self.queue.asyncAfter(deadline: .now() + 2) { connection.cancel() }
            self.read(connection, buffer: Data(), onEvent: onEvent)
        }
        listener.start(queue: queue)
    }

    private func read(_ connection: NWConnection, buffer: Data, onEvent: @escaping (AgentEvent) -> Void) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: Self.maxBytes) { [weak self] data, _, complete, error in
            guard let self, error == nil else { connection.cancel(); return }
            var received = buffer
            received.append(data ?? Data())
            guard received.count <= Self.maxBytes else { connection.cancel(); return }
            if let end = received.firstIndex(of: 10) {
                if let event = try? JSONDecoder().decode(AgentEvent.self, from: Data(received[..<end])), event.isValid {
                    onEvent(event)
                }
                connection.cancel()
            } else if complete || received.count == Self.maxBytes {
                connection.cancel()
            } else {
                self.read(connection, buffer: received, onEvent: onEvent)
            }
        }
    }
}

@MainActor
final class AgentActivityMonitor: ObservableObject {
    static let shared = AgentActivityMonitor()
    @Published private(set) var session: AgentSession?
    private var state = AgentActivityState()
    private var completionTask: Task<Void, Never>?
    private var transcriptTask: Task<Void, Never>?
    private var watchedTurn: String?
    private var server: AgentEventServer?

    private init() {
        do {
            server = try AgentEventServer { [weak self] event in
                Task { @MainActor in self?.receive(event) }
            }
        } catch {
            Logger(subsystem: "theboringteam.boringnotch", category: "Agent").error("Cannot start agent listener: \(error.localizedDescription)")
        }
    }

    private func receive(_ event: AgentEvent) {
        guard AgentConnections.shared.connected.contains(event.provider) else { return }
        AgentConnections.shared.markSeen(event.provider)
        guard state.apply(event) else { return }
        session = state.session
        completionTask?.cancel()
        if session == nil || session?.phase == .completed {
            transcriptTask?.cancel()
            transcriptTask = nil
            watchedTurn = nil
        } else if event.provider == .codex, let turn = session?.turnId,
                  let path = event.transcriptPath, watchedTurn != turn,
                  let url = AgentConnections.shared.codexTranscript(path) {
            watchCodexTurn(url: url, turn: turn, sessionId: event.sessionId)
        }
        if session?.phase == .completed {
            completionTask = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(5)) } catch { return }
                self?.reset()
            }
        }
    }

    // Inspect only the current session's rollout while it is active; never scan the session tree.
    private func watchCodexTurn(url: URL, turn: String, sessionId: String) {
        transcriptTask?.cancel()
        watchedTurn = turn
        transcriptTask = Task { [weak self] in
            var lastSize: UInt64?
            while !Task.isCancelled {
                let result = await Task.detached(priority: .utility) { () -> (UInt64?, AgentEvent?) in
                    let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
                    let size = (attributes?[.size] as? NSNumber)?.uint64Value
                    guard let size, size != lastSize else { return (size, nil) }
                    return (size, AgentHookSupport.terminalEvent(records: AgentHookSupport.tailRecords(url), turnId: turn, sessionId: sessionId))
                }.value
                guard !Task.isCancelled else { return }
                lastSize = result.0
                if let event = result.1 {
                    self?.receive(event)
                    return
                }
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
            }
        }
    }

    func reset() {
        transcriptTask?.cancel()
        transcriptTask = nil
        watchedTurn = nil
        completionTask?.cancel()
        completionTask = nil
        state.reset()
        session = nil
    }
}

private struct AgentProviderIcon: View {
    let provider: AgentProvider
    var body: some View {
        Image(systemName: provider == .codex ? "chevron.left.forwardslash.chevron.right" : "asterisk")
            .font(.system(size: 14, weight: .semibold))
            .foregroundStyle(provider == .codex ? Color.blue : Color.orange)
            .accessibilityLabel(provider.label)
    }
}

private struct AgentStatusIcon: View {
    let phase: AgentPhase
    var body: some View {
        switch phase {
        case .running:
            ProgressView().controlSize(.small).tint(.blue)
                .accessibilityLabel("Running")
        case .waiting:
            Image(systemName: "exclamationmark.circle").foregroundStyle(.orange)
                .accessibilityLabel("Waiting for input")
        case .completed:
            Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                .accessibilityLabel("Completed")
        }
    }
}

struct AgentActivityCollapsedView: View {
    static let wingWidth: CGFloat = 54
    let session: AgentSession
    let notchWidth: CGFloat
    let notchHeight: CGFloat

    var body: some View {
        HStack(spacing: 0) {
            AgentProviderIcon(provider: session.provider)
                .frame(width: Self.wingWidth)
            Color.black.frame(width: max(0, notchWidth - 20))
            HStack(spacing: 3) {
                AgentStatusIcon(phase: session.phase)
                if session.phase != .running {
                    Text(session.phase == .waiting ? "Input" : "Done")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(session.phase == .waiting ? Color.orange : Color.green)
                }
            }
            .frame(width: Self.wingWidth)
        }
        .frame(height: notchHeight)
    }
}

@MainActor
struct AgentActivityView: View {
    let session: AgentSession?
    @ObservedObject private var connections = AgentConnections.shared
    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            if let session {
                HStack(spacing: 8) {
                    AgentProviderIcon(provider: session.provider)
                    Text(session.title ?? "Untitled session")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Spacer(minLength: 8)
                    AgentStatusIcon(phase: session.phase)
                }
                VStack(alignment: .leading, spacing: 7) {
                    ForEach(session.commands) { command in
                        HStack(spacing: 9) {
                            commandIcon(command.phase)
                                .frame(width: 16)
                            Text(command.text)
                                .font(.system(size: 12, design: .monospaced))
                                .foregroundStyle(commandColor(command.phase))
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                Text("No active session")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(.white)
                Text("Connect an agent, then start a prompt.")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                HStack(spacing: 10) {
                    connectionRow(.codex)
                    connectionRow(.claude)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: 114, alignment: .topLeading)
        .padding(.top, 4)
        .clipped()
    }

    private func connectionRow(_ provider: AgentProvider) -> some View {
        let connected = connections.connected.contains(provider)
        return HStack(spacing: 7) {
            AgentProviderIcon(provider: provider)
                .frame(width: 20)
            VStack(alignment: .leading, spacing: 2) {
                Text(provider.label)
                    .foregroundStyle(.white)
                    .font(.system(size: 12, weight: .semibold))
                    .lineLimit(1)
                Text(connected ? (provider == .codex && !connections.seen.contains(provider) ? "Trust hooks in Codex" : "Connected") : "Not connected")
                    .font(.system(size: 10))
                    .foregroundStyle(connected ? Color.green : Color.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 4)
            Button(connected ? "Disconnect" : "Connect") { connections.toggle(provider) }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .font(.system(size: 10, weight: .medium))
                .fixedSize()
        }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 10))
    }

    private func commandIcon(_ phase: AgentCommandPhase) -> some View {
        Image(systemName: phase == .running ? "circle.fill" : phase == .waiting ? "exclamationmark.circle" : phase == .failed ? "xmark" : "checkmark")
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(commandColor(phase))
    }

    private func commandColor(_ phase: AgentCommandPhase) -> Color {
        switch phase {
        case .running: return .blue
        case .waiting: return .orange
        case .returned: return .green
        case .failed: return .red
        }
    }
}
