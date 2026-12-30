import Foundation
import Network
import SwiftUI
import ThinkingOrbs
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

/// A harness-neutral activity glyph from ThinkingOrbs (MIT).
/// Run one small Canvas animation only while the tracked agent is running.
private struct AgentActivityIcon: View {
    let provider: AgentProvider
    var size: CGFloat = 12
    var animating = false

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var epoch = Date()

    var body: some View {
        Group {
            if animating {
                if reduceMotion {
                    OrbCanvas(state: .solving, size: .small, dark: true,
                              t: 0.6, renderSize: size)
                } else {
                    TimelineView(.animation(minimumInterval: 1.0 / 24.0)) { context in
                        let elapsed = max(0, context.date.timeIntervalSince(epoch))
                        let speed = resolvePreset(.solving, .small).speed * 0.5
                        OrbCanvas(state: .solving, size: .small, dark: true,
                                  t: elapsed * speed, renderSize: size)
                    }
                }
            } else {
                Image(provider == .codex ? "AgentCodex" : "AgentClaude")
                    .renderingMode(.original)
                    .resizable()
                    .scaledToFit()
            }
        }
        .frame(width: size, height: size)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(provider.label)
        .help(provider.label)
    }
}

private struct AgentStatusIcon: View {
    let phase: AgentPhase
    var size: CGFloat = 12

    private var label: String {
        switch phase {
        case .running: return "Running"
        case .waiting: return "Waiting for input"
        case .completed: return "Done"
        }
    }

    var body: some View {
        Group {
            switch phase {
            case .running:
                AgentRunningRing(size: size)
            case .waiting:
                Image(systemName: "exclamationmark.circle")
                    .resizable()
                    .scaledToFit()
                    .foregroundStyle(.orange)
            case .completed:
                Image(systemName: "checkmark.circle.fill")
                    .resizable()
                    .scaledToFit()
                    .foregroundStyle(.green)
            }
        }
        .frame(width: size, height: size)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(label)
        .help(label)
    }
}

// A trimmed arc gives the running state visible motion without an extra timer.
private struct AgentRunningRing: View {
    let size: CGFloat
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var spinning = false

    var body: some View {
        ZStack {
            Circle()
                .strokeBorder(Color.blue.opacity(0.24), lineWidth: 1.5)
            Circle()
                .trim(from: 0, to: 0.72)
                .stroke(Color.blue, style: StrokeStyle(lineWidth: 1.5, lineCap: .round))
                .padding(0.75)
                .rotationEffect(.degrees(spinning ? 360 : 0))
                .animation(reduceMotion ? nil : .linear(duration: 0.9).repeatForever(autoreverses: false),
                           value: spinning)
        }
        .frame(width: size, height: size)
        .onAppear { spinning = !reduceMotion }
        .onChange(of: reduceMotion) { _, enabled in spinning = !enabled }
    }
}

struct AgentActivityCollapsedView: View {
    let session: AgentSession?
    let notchWidth: CGFloat
    let notchHeight: CGFloat

    static func iconSize(for height: CGFloat) -> CGFloat {
        max(0, min(13, height * 0.4))
    }

    static func wingWidth(for height: CGFloat) -> CGFloat {
        iconSize(for: height) + 4
    }

    // Include ContentView's existing outer shape padding in the hit area.
    static func totalWidth(notchWidth: CGFloat, notchHeight: CGFloat) -> CGFloat {
        max(0, notchWidth) + 2 * (wingWidth(for: notchHeight) + cornerRadiusInsets.closed.bottom)
    }

    var body: some View {
        let iconSize = Self.iconSize(for: notchHeight)
        let wingWidth = Self.wingWidth(for: notchHeight)
        // Keep the same layout identity from activity to idle so the width interpolates
        // instead of replacing the entire notch silhouette when the session disappears.
        let width = session == nil
            ? max(0, notchWidth - 20)
            : max(0, notchWidth) + 2 * wingWidth

        Color.clear
            .frame(width: width, height: notchHeight)
            .overlay {
                if let session {
                    HStack(spacing: 0) {
                        AgentActivityIcon(provider: session.provider, size: iconSize, animating: session.phase == .running)
                            .frame(width: wingWidth)
                        // Keep both indicators outside the physical camera cutout.
                        Color.clear.frame(width: max(0, notchWidth))
                        AgentStatusIcon(phase: session.phase, size: iconSize)
                            .frame(width: wingWidth)
                    }
                    .fixedSize(horizontal: true, vertical: false)
                    .frame(height: notchHeight)
                    .transition(.opacity)
                }
            }
            .clipped()
    }
}

@MainActor
struct AgentActivityView: View {
    let session: AgentSession?
    @ObservedObject private var connections = AgentConnections.shared
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let session {
                HStack(spacing: 6) {
                    AgentActivityIcon(provider: session.provider, animating: session.phase == .running)
                    Text(session.title ?? "Untitled session")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Spacer(minLength: 6)
                    AgentStatusIcon(phase: session.phase)
                }
                if !session.commands.isEmpty {
                    VStack(alignment: .leading, spacing: 5) {
                        ForEach(session.commands) { command in
                            HStack(spacing: 6) {
                                commandIcon(command.phase)
                                    .frame(width: 12)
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
                }
            } else {
                Text("No active session")
                    .font(.system(size: 13, weight: .semibold))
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
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .padding(.top, 4)
        .clipped()
    }

    private func connectionRow(_ provider: AgentProvider) -> some View {
        let connected = connections.connected.contains(provider)
        return HStack(spacing: 7) {
            AgentActivityIcon(provider: provider)
                .frame(width: 16)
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
        .padding(7)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 10))
    }

    private func commandIcon(_ phase: AgentCommandPhase) -> some View {
        Image(systemName: phase == .running ? "circle.fill" : phase == .waiting ? "exclamationmark.circle" : phase == .failed ? "xmark" : "checkmark")
            .font(.system(size: 10, weight: .semibold))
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
