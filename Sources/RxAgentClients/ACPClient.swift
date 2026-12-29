#if os(macOS) || os(Linux)
import Foundation
import RxAgentBridge
import RxAgentCore
import RxAgentProcess

/// Drives any agent speaking the Agent Client Protocol.
///
/// Unlike the other two clients, ACP keeps its child process **alive across
/// turns**. `session/prompt` carries no history, so the conversation lives
/// inside the agent process; killing it between turns would silently reset the
/// conversation. (`session/load` exists but replays the whole history as
/// updates, which would duplicate every message in the transcript.)
public struct ACPClient: AgentClient {
    public enum SessionPolicy: Sendable {
        /// Keep a process alive while the desktop thread is open.
        case pooled
        /// The host owns the job environment and supplies MCP definitions in
        /// ACP format. Restore the requested session or fail, never access host
        /// files on behalf of the child, and tear down after the turn.
        case singleJob(mcpServers: [JSONValue])

        var isSingleJob: Bool {
            if case .singleJob = self { return true }
            return false
        }
    }

    public var sessionPolicy: SessionPolicy = .pooled
    public var processLauncher: AgentProcessLauncher?

    public enum Launch: Sendable, Hashable, Codable {
        case binary(path: String, args: [String])
        case npx(package: String, args: [String])
        case uvx(package: String, args: [String])
        case custom(command: String, args: [String])
    }

    public let id: AgentClientID
    public let displayName: String
    public internal(set) var sessionScope: String? = nil
    public var provider: AgentProvider { .acp }
    public let capabilities: AgentCapabilities

    let launch: Launch
    let environmentOverrides: [String: String]
    /// Some agents select their model through an env var rather than a protocol
    /// field (e.g. `ANTHROPIC_MODEL`).
    let modelEnvVar: String?
    /// Optional launch-time fallback for agents with a vendor-specific effort
    /// environment variable. Native ACP selectors can change on pooled turns.
    let effortEnvVar: String?
    let reasoningLevels: [AgentReasoningOption]

    public let readTextFileCapability: Bool
    public let writeTextFileCapability: Bool
    /// An advertised agent-driven login to replay when a fresh ACP session requests it.
    public var authenticationMethodID: String? = nil

    let runtime: ACPRuntime

    // MARK: - Init

    public init(
        binaryFile: URL,
        args: [String] = [],
        env: [String: String] = [:],
        id: AgentClientID? = nil,
        displayName: String? = nil,
        modelEnvVar: String? = nil,
        effortEnvVar: String? = nil,
        reasoningLevels: [AgentReasoningOption] = [],
        capabilities: AgentCapabilities = .acpDefaults,
        readTextFileCapability: Bool = true,
        writeTextFileCapability: Bool = true
    ) {
        let name = displayName ?? binaryFile.deletingPathExtension().lastPathComponent
        self.id = id ?? .acp(binaryFile.lastPathComponent)
        self.displayName = name
        self.launch = .binary(path: binaryFile.path, args: args)
        self.environmentOverrides = env
        self.modelEnvVar = modelEnvVar
        self.effortEnvVar = effortEnvVar
        self.reasoningLevels = reasoningLevels
        self.capabilities = capabilities
        self.readTextFileCapability = readTextFileCapability
        self.writeTextFileCapability = writeTextFileCapability
        self.runtime = ACPRuntime()
    }

    public init(
        npx package: String,
        args: [String] = [],
        env: [String: String] = [:],
        displayName: String,
        id: AgentClientID? = nil,
        modelEnvVar: String? = nil,
        effortEnvVar: String? = nil,
        reasoningLevels: [AgentReasoningOption] = [],
        capabilities: AgentCapabilities = .acpDefaults,
        readTextFileCapability: Bool = true,
        writeTextFileCapability: Bool = true
    ) {
        self.id = id ?? .acp(package)
        self.displayName = displayName
        self.launch = .npx(package: package, args: args)
        self.environmentOverrides = env
        self.modelEnvVar = modelEnvVar
        self.effortEnvVar = effortEnvVar
        self.reasoningLevels = reasoningLevels
        self.capabilities = capabilities
        self.readTextFileCapability = readTextFileCapability
        self.writeTextFileCapability = writeTextFileCapability
        self.runtime = ACPRuntime()
    }

    public init(
        uvx package: String,
        args: [String] = [],
        env: [String: String] = [:],
        displayName: String,
        id: AgentClientID? = nil,
        modelEnvVar: String? = nil,
        effortEnvVar: String? = nil,
        reasoningLevels: [AgentReasoningOption] = [],
        capabilities: AgentCapabilities = .acpDefaults,
        readTextFileCapability: Bool = true,
        writeTextFileCapability: Bool = true
    ) {
        self.id = id ?? .acp(package)
        self.displayName = displayName
        self.launch = .uvx(package: package, args: args)
        self.environmentOverrides = env
        self.modelEnvVar = modelEnvVar
        self.effortEnvVar = effortEnvVar
        self.reasoningLevels = reasoningLevels
        self.capabilities = capabilities
        self.readTextFileCapability = readTextFileCapability
        self.writeTextFileCapability = writeTextFileCapability
        self.runtime = ACPRuntime()
    }

    public init(
        command: String,
        args: [String] = [],
        env: [String: String] = [:],
        displayName: String,
        id: AgentClientID,
        modelEnvVar: String? = nil,
        effortEnvVar: String? = nil,
        reasoningLevels: [AgentReasoningOption] = [],
        capabilities: AgentCapabilities = .acpDefaults,
        readTextFileCapability: Bool = true,
        writeTextFileCapability: Bool = true
    ) {
        self.id = id
        self.displayName = displayName
        self.launch = .custom(command: command, args: args)
        self.environmentOverrides = env
        self.modelEnvVar = modelEnvVar
        self.effortEnvVar = effortEnvVar
        self.reasoningLevels = reasoningLevels
        self.capabilities = capabilities
        self.readTextFileCapability = readTextFileCapability
        self.writeTextFileCapability = writeTextFileCapability
        self.runtime = ACPRuntime()
    }

    // MARK: - Availability

    public func availableModels() async -> [AgentModelOption] {
        await availableModels(workingDirectory: URL(filePath: FileManager.default.currentDirectoryPath))
    }

    public func availableModels(workingDirectory: URL) async -> [AgentModelOption] {
        guard await isAvailable() else { return [] }
        let request = AgentSendRequest(threadID: AgentThreadID(), prompt: "", workingDirectory: workingDirectory,
                                       permissions: DenyAllPermissions())
        return await withTaskGroup(of: [AgentModelOption].self) { group in
            group.addTask { await runtime.probeModels(for: request, client: self) }
            group.addTask {
                try? await Task.sleep(for: .seconds(30))
                return []
            }
            defer { group.cancelAll() }
            return await group.next() ?? []
        }
    }

    public func availableReasoningLevels() async -> [AgentReasoningOption] {
        await availableReasoningLevels(
            model: nil, workingDirectory: URL(filePath: FileManager.default.currentDirectoryPath)
        )
    }

    public func availableReasoningLevels(model: String?, workingDirectory: URL) async -> [AgentReasoningOption] {
        // Explicit host configuration keeps working for agents with a private
        // launch-time control.
        guard reasoningLevels.isEmpty, await isAvailable() else { return reasoningLevels }
        let request = AgentSendRequest(
            threadID: AgentThreadID(), prompt: "", workingDirectory: workingDirectory,
            model: model, permissions: DenyAllPermissions()
        )
        return await withTaskGroup(of: [AgentReasoningOption].self) { group in
            group.addTask { await runtime.probeReasoning(for: request, client: self) }
            group.addTask {
                try? await Task.sleep(for: .seconds(15))
                return []
            }
            let levels = await group.next() ?? []
            group.cancelAll()
            return levels
        }
    }

    public func isAvailable() async -> Bool {
        switch launch {
        case .binary(let path, _):
            return FileManager.default.isExecutableFile(atPath: path)
        case .npx:
            return await ShellEnvironment.shared.findBinary(named: "npx") != nil
        case .uvx:
            return await ShellEnvironment.shared.findBinary(named: "uvx") != nil
        case .custom(let command, _):
            if command.hasPrefix("/") {
                return FileManager.default.isExecutableFile(atPath: command)
            }
            return await ShellEnvironment.shared.findBinary(named: command) != nil
        }
    }

    /// Authentication, terminal commands and chat use the same account home.
    /// Named accounts inherit the host's executable search path and locale
    /// without inheriting its provider tokens or configuration directories.
    func launchEnvironment(extra: [String: String] = [:]) async -> [String: String] {
        if processLauncher != nil || sessionPolicy.isSingleJob {
            return environmentOverrides.merging(extra) { _, supplied in supplied }
        }
        var environment = await ShellEnvironment.shared.environment()
        if sessionScope != nil {
            let keep: Set<String> = [
                "PATH", "LANG", "SHELL", "USER", "LOGNAME", "TMPDIR", "TERM", "TZ",
                "HTTP_PROXY", "HTTPS_PROXY", "NO_PROXY", "SSL_CERT_FILE", "SSL_CERT_DIR"
            ]
            environment = environment.filter { keep.contains($0.key) || $0.key.hasPrefix("LC_") }
        }
        environment.merge(environmentOverrides) { _, configured in configured }
        environment.merge(extra) { _, supplied in supplied }
        if sessionScope != nil {
            for key in ["HOME", "XDG_CONFIG_HOME", "XDG_DATA_HOME", "XDG_CACHE_HOME", "XDG_STATE_HOME"] {
                environment[key] = environmentOverrides[key]
            }
        }
        return environment
    }

    func resolvedLaunch() -> (executable: String, arguments: [String]) {
        switch launch {
        case .binary(let path, let args):
            (path, args)
        case .npx(let package, let args):
            ("/usr/bin/env", ["npx", "-y", package] + args)
        case .uvx(let package, let args):
            ("/usr/bin/env", ["uvx", package] + args)
        case .custom(let command, let args):
            command.hasPrefix("/") ? (command, args) : ("/usr/bin/env", [command] + args)
        }
    }

    // MARK: - Send

    public func send(_ request: AgentSendRequest) -> AsyncStream<AgentEvent> {
        AsyncStream { continuation in
            let task = Task { await run(request, continuation: continuation) }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    private func run(
        _ request: AgentSendRequest,
        continuation: AsyncStream<AgentEvent>.Continuation
    ) async {
        continuation.yield(.turnStarted(turnID: request.turnID))

        if sessionPolicy.isSingleJob, !(await runtime.beginJob(threadID: request.threadID)) {
            continuation.yield(.failed(.protocolViolation("An ACP job is already active on this thread.")))
            continuation.finish()
            return
        }
        do {
            let session = try await runtime.session(
                for: request,
                client: self,
                continuation: continuation
            )

            let effectiveMode: PermissionMode = request.planMode ? .plan : request.permissionMode
            let runtime = self.runtime
            let threadID = request.threadID
            await session.decoder.begin(
                turnID: request.turnID,
                continuation: continuation,
                permissions: request.permissions,
                permissionMode: effectiveMode,
                threadID: threadID,
                onModeChanged: { newMode in
                    await runtime.updatePermissionMode(threadID: threadID, mode: newMode)
                }
            )

            continuation.yield(.sessionStarted(SessionStarted(
                nativeSessionID: session.agentSessionID,
                model: request.model
            )))

            let result = try await runtime.prompt(request, session: session,
                text: composePrompt(request, isNewSession: session.isNew))

            await session.decoder.finishTurn(
                sessionID: session.agentSessionID,
                stopReason: result["stopReason"]?.stringValue
            )
        } catch {
            if Task.isCancelled {
                continuation.yield(.failed(.cancelled))
            } else if let agentError = error as? AgentError {
                continuation.yield(.failed(agentError))
            } else {
                continuation.yield(.failed(.protocolViolation(String(describing: error))))
            }
        }

        if sessionPolicy.isSingleJob {
            await runtime.finishJob(threadID: request.threadID, turnID: request.turnID)
        }
        continuation.finish()
    }

    /// ACP has no system-prompt channel, so context rides in the prompt. On a
    /// pooled session the agent already saw it, so only a fresh session pays
    /// the cost.
    private func composePrompt(_ request: AgentSendRequest, isNewSession: Bool) -> String {
        if sessionPolicy.isSingleJob, !request.contextText.isEmpty {
            return "\(request.contextText)\n\n\(request.prompt)"
        }
        guard isNewSession, !request.contextText.isEmpty else { return request.prompt }
        return "\(request.contextText)\n\n---\n\n\(request.prompt)"
    }

    // MARK: - Lifecycle

    public func canSteer(turn: UUID) async -> Bool { await runtime.canSteer(turn) }

    public func steerOutcome(turn: UUID, prompt: String, attachments: [AgentAttachment] = []) async -> ACPSteeringOutcome {
        await runtime.steer(turn, text: prompt, attachments: attachments)
    }

    public func steer(turn: UUID, prompt: String, attachments: [AgentAttachment]) async -> Bool {
        // Only a definite refusal is safe for the queue to retry.
        await steerOutcome(turn: turn, prompt: prompt, attachments: attachments) != .declined
    }

    public func cancel(turn: UUID) async {
        await runtime.cancel(turnID: turn)
    }

    public func updatePermissionMode(turn: UUID, mode: PermissionMode) async {
        await runtime.updatePermissionMode(turnID: turn, mode: mode)
    }

    /// Tears down the pooled process. Without this an `Agent` that is simply
    /// released leaves a child running.
    public func endSession(thread: AgentThreadID) async {
        await runtime.end(threadID: thread)
    }
}
#endif
