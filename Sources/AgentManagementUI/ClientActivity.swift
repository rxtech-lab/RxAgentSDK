#if os(macOS)
import RxAgentClients
import SwiftUI

public struct ClientTransfer: Sendable, Equatable {
    public var title: String
    public var fraction: Double?
    public var bytes: Int64
    public var total: Int64?
    public var speed: Double?

    public init(title: String, fraction: Double? = nil, bytes: Int64 = 0, total: Int64? = nil, speed: Double? = nil) {
        self.title = title
        self.fraction = fraction
        self.bytes = bytes
        self.total = total
        self.speed = speed
    }

    public init(_ progress: AgentRuntimeInstaller.Progress) {
        title = switch progress.phase {
        case .resolving: "Finding release…"
        case .downloading: "Downloading…"
        case .verifying: "Verifying download…"
        case .finalizing: "Installing…"
        }
        fraction = progress.fraction
        bytes = progress.downloadedBytes
        total = progress.expectedBytes
        speed = progress.bytesPerSecond
    }

    public init(_ progress: ACPClientRegistry.Progress) {
        title = switch progress.phase {
        case .downloading: "Downloading…"
        case .extracting: "Extracting files…"
        case .preparing: "Preparing client…"
        }
        fraction = progress.fraction
        bytes = progress.downloadedBytes
        total = progress.expectedBytes
        speed = progress.bytesPerSecond
    }

    public init(_ progress: AntigravityProgress) {
        title = progress.message ?? "Downloading Antigravity…"
        fraction = progress.fraction
        bytes = progress.downloadedBytes
        total = progress.expectedBytes
        speed = progress.bytesPerSecond
    }

    public var details: String {
        func size(_ value: Int64) -> String { ByteCountFormatter.string(fromByteCount: value, countStyle: .file) }
        var parts: [String] = []
        if bytes > 0 { parts.append(size(bytes) + (total.map { " of " + size($0) } ?? "")) }
        if let speed, speed > 0, speed < Double(Int64.max) { parts.append(size(Int64(speed)) + "/s") }
        return parts.joined(separator: "  ·  ")
    }
}

/// Owns the active task and prevents late progress events from a cancelled
/// download being displayed by a subsequent operation.
@MainActor @Observable
final class ClientActivity {
    var task: Task<Void, Never>?
    var title = ""
    var failure: String?
    var message: String?
    var transfer: ClientTransfer?
    private var operationID = UUID()
    var busy: Bool { task != nil }

    func run(_ title: String, action: @escaping @MainActor () async throws -> Void) {
        guard !busy else { return }
        operationID = UUID()
        self.title = title
        failure = nil
        message = nil
        transfer = nil
        task = Task {
            defer { task = nil; transfer = nil }
            do { try await action() }
            catch { if !Task.isCancelled { failure = error.localizedDescription } }
        }
    }

    func reporter() -> @Sendable (ClientTransfer) -> Void {
        let id = operationID
        return { [weak self] transfer in
            Task { @MainActor in
                guard let self, self.busy, self.operationID == id else { return }
                self.transfer = transfer
            }
        }
    }
}

extension View {
    func clientActivity(_ activity: ClientActivity) -> some View {
        disabled(activity.busy)
            .overlay {
                if activity.busy {
                    ZStack {
                        Color.black.opacity(0.12).ignoresSafeArea()
                        VStack(alignment: .leading, spacing: 12) {
                            HStack {
                                Text(activity.transfer?.title ?? activity.title).font(.headline)
                                Spacer()
                                if let fraction = activity.transfer?.fraction {
                                    Text(fraction, format: .percent.precision(.fractionLength(0))).monospacedDigit()
                                }
                            }
                            ProgressView(value: activity.transfer?.fraction).progressViewStyle(.linear)
                            HStack {
                                Text(activity.transfer?.details ?? "").font(.caption).monospacedDigit()
                                Spacer()
                                Button("Cancel") { activity.task?.cancel() }.keyboardShortcut(.cancelAction)
                            }
                        }
                        .padding(20).frame(width: 360)
                        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
                        .shadow(color: .black.opacity(0.12), radius: 14, y: 5)
                    }
                }
            }
            .overlay(alignment: .bottom) {
                if let message = activity.message, !activity.busy {
                    HStack(spacing: 10) {
                        Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                        Text(message)
                        Button("Dismiss", systemImage: "xmark.circle.fill") { activity.message = nil }
                            .labelStyle(.iconOnly).buttonStyle(.plain).foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 16).padding(.vertical, 10)
                    .background(.regularMaterial, in: Capsule()).shadow(color: .black.opacity(0.1), radius: 8)
                    .padding(.bottom, 18)
                    .task(id: message) {
                        try? await Task.sleep(for: .seconds(4))
                        if !Task.isCancelled { activity.message = nil }
                    }
                }
            }
            .alert("Couldn’t complete the action", isPresented: Binding(
                get: { activity.failure != nil }, set: { if !$0 { activity.failure = nil } }
            )) { Button("OK") { activity.failure = nil } } message: { Text(activity.failure ?? "") }
            .interactiveDismissDisabled(activity.busy)
            .onDisappear { activity.task?.cancel() }
    }
}
#endif
