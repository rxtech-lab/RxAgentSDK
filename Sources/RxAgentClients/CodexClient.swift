#if os(macOS) || os(Linux)
import Foundation
import RxAgentBridge
import RxAgentCore
import RxAgentProcess

// MARK: - Policy

public enum CodexApprovalPolicy: String, Sendable {
    case untrusted
    case onRequest = "on-request"
    case never
}

public enum CodexSandboxMode: String, Sendable {
    case readOnly = "read-only"
    case workspaceWrite = "workspace-write"
    case dangerFullAccess = "danger-full-access"
}

/// Drives `codex app-server --listen stdio://` over JSON-RPC.
public struct CodexClient: AgentClient {
    public let id: AgentClientID
    public let displayName: String
    public var provider: AgentProvider { .codex }
    public let capabilities: AgentCapabilities
    public var sessionScope: String? { accountDirectory?.standardizedFileURL.path }

    /// A host-managed job uses the supplied executable, environment, approval
    /// policy and sandbox. It cannot inherit login-shell settings or widen its
    /// permissions through the interactive mode picker.
    public var processLauncher: AgentProcessLauncher?

    let binaryPath: String?
    let accountDirectory: URL?
    let approvalPolicy: CodexApprovalPolicy
    let sandbox: CodexSandboxMode
    /// TOML `key=value` entries. Each is passed with its own `-c` flag.
    let configOverrides: [String]
    let environmentOverrides: [String: String]
    let reasoningLevels: [AgentReasoningOption]
    let mcpVerification: CodexMCPVerificationPolicy?

    private let runtime: CodexRuntime

    public init(
        id: AgentClientID = .codex,
        displayName: String = "Codex",
        binaryPath: String? = nil,
        accountDirectory: URL? = nil,
        approvalPolicy: CodexApprovalPolicy = .onRequest,
        sandbox: CodexSandboxMode = .workspaceWrite,
        configOverrides: [String] = [],
        environment: [String: String] = [:],
        reasoningLevels: [AgentReasoningOption] = .codexEfforts,
        capabilities: AgentCapabilities = .codexDefaults,
        mcpVerification: CodexMCPVerificationPolicy? = nil
    ) {
        self.id = id
        self.displayName = displayName
        self.binaryPath = binaryPath
        self.accountDirectory = accountDirectory
        self.approvalPolicy = approvalPolicy
        self.sandbox = sandbox
        self.configOverrides = configOverrides
        self.environmentOverrides = environment
        self.reasoningLevels = reasoningLevels
        self.capabilities = capabilities
        self.mcpVerification = mcpVerification
        self.runtime = CodexRuntime()
    }

    public func isAvailable() async -> Bool { await resolveBinary() != nil }

    func resolveBinary() async -> String? {
        if binaryPath != nil || processLauncher != nil { return binaryPath }
        return await NativeAgentRuntime(.codex).executablePath()
    }

    func launchEnvironment() async throws -> [String: String] {
        if processLauncher != nil { return environmentOverrides }
        return try await NativeAgentRuntime(.codex, accountDirectory: accountDirectory)
            .environment(overrides: environmentOverrides)
    }

    /// What the installed CLI reports for the user's account, or ``fallbackModels``
    /// if it isn't installed or can't answer. May launch the CLI, which can take seconds.
    public func availableModels() async -> [AgentModelOption] {
        // The standalone catalog probe does not use the host's launcher.
        guard processLauncher == nil else { return fallbackModels }
        guard let binary = await resolveBinary() else { return fallbackModels }
        guard let environment = try? await launchEnvironment() else { return fallbackModels }
        let arguments = launchArguments()
        let key = "codex|\(sessionScope ?? "")|\(binary)|\(arguments)|\(environmentOverrides.sorted { $0.key < $1.key })"
        return await CLIModelCatalog.models(key: key, fallback: fallbackModels) { [environment] in
            try await CodexModelList.discover(binary: binary, arguments: arguments, environment: environment)
        }
    }

    /// Models to offer when the CLI can't be asked. They may not suit the user's account.
    public var fallbackModels: [AgentModelOption] {
        [
            AgentModelOption(id: "gpt-5-codex", displayName: "GPT-5 Codex"),
            AgentModelOption(id: "gpt-5", displayName: "GPT-5"),
        ]
    }

    /// What `model_reasoning_effort` accepts.
    public func availableReasoningLevels() async -> [AgentReasoningOption] {
        reasoningLevels
    }

    public func availableReasoningLevels(model: String?, workingDirectory: URL) async -> [AgentReasoningOption] {
        guard let model, reasoningLevels == .codexEfforts else { return reasoningLevels }
        return await availableModels().first { $0.id == model }?.reasoningLevels ?? reasoningLevels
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

        guard let binary = await resolveBinary() else {
            continuation.yield(.failed(.binaryNotFound(name: "codex")))
            continuation.finish()
            return
        }
        // A stop that lands before the child exists has nothing to signal, so
        // every await up to registration has to check for it — otherwise the
        // turn launches anyway and runs unseen.
        guard !Task.isCancelled else { return finishCancelled(continuation) }

        let mcp = MCPConfigRenderer.codexConfiguration(
            servers: request.mcpServers,
            toolServer: request.toolServer
        )

        let arguments = launchArguments(mcpOverrides: mcp.overrides, effort: request.effort)

        let process: ManagedProcess
        do {
            var environment = try await launchEnvironment()
            // Include bearer tokens named by the MCP bearer_token_env_var overrides.
            environment.merge(mcp.environment) { _, new in new }
            if processLauncher == nil { Self.bypassProxyForLoopback(&environment) }
            guard !Task.isCancelled else { return finishCancelled(continuation) }
            process = try (processLauncher ?? .standard).launch(
                executable: binary,
                arguments: arguments,
                environment: environment,
                workingDirectory: request.workingDirectory.path
            )
        } catch {
            continuation.yield(.failed(.protocolViolation(String(describing: error))))
            continuation.finish()
            return
        }

        let isPlan = Self.isPlanMode(request)
        let decoder = CodexTurnDecoder(
            turnID: request.turnID,
            continuation: continuation,
            permissions: request.permissions,
            permissionMode: request.permissionMode,
            planMode: isPlan,
            agentThreadID: request.threadID,
            clientID: id,
            hostManaged: processLauncher != nil
        )
        let connection = JSONRPCConnection(process: process)

        guard await runtime.register(turnID: request.turnID, process: process,
                                     connection: connection, decoder: decoder),
              !Task.isCancelled
        else {
            await process.terminate()
            _ = await process.waitForExit()
            return finishCancelled(continuation)
        }
        defer { Task { await runtime.remove(turnID: request.turnID) } }

        await connection.start(
            onRequest: { method, params in
                await decoder.handleServerRequest(method: method, params: params)
            },
            onNotification: { method, params in
                await decoder.handleNotification(method: method, params: params)
            },
            onDisconnect: {
                await decoder.disconnected()
            }
        )

        do {
            _ = try await connection.request("initialize", params: .object([
                "clientInfo": .object([
                    "name": .string("RxAgentSDK"),
                    "title": .string("RxAgentSDK"),
                    "version": .string("1.0.0"),
                ]),
                "capabilities": .object(["experimentalApi": .bool(true)]),
            ]))
            try await connection.notify("initialized", params: .object([:]))

            // When MCP verification is enabled, read the effective configuration
            // and apply isolated thread overrides before opening the thread, then
            // verify every page of mcpServerStatus/list before submitting turn/start.
            var threadConfigOverride: [String: JSONValue]?
            if let policy = mcpVerification {
                let configResult = try await connection.request("config/read", params: .object([
                    "cwd": .string(request.workingDirectory.path),
                ]))
                let pluginOverrides = try await CodexMCPInventoryVerifier.discoverPluginMCPOverrides(
                    connection: connection,
                    cwd: request.workingDirectory.path,
                    config: configResult["config"],
                    policy: policy
                )
                guard let isolated = CodexMCPInventoryVerifier.isolatedThreadConfig(
                    from: configResult["config"],
                    requiredBridgeName: policy.requiredBridgeName,
                    allowsComputerUsePlugin: policy.allowsComputerUsePlugin,
                    computerUsePluginOnly: policy.computerUsePluginOnly,
                    pluginMCPOverrides: pluginOverrides
                ) else {
                    throw CodexMCPInventoryVerifier.VerificationError(
                        "Codex did not return a valid MCP configuration for isolation."
                    )
                }
                threadConfigOverride = isolated
            }

            // Resume the thread this client created earlier, or start a new one.
            let threadID: String
            if let resumeID = request.resumeSessionID {
                let result = try await connection.request(
                    "thread/resume",
                    params: resumeParams(request, threadID: resumeID, configOverride: threadConfigOverride)
                )
                threadID = try resolvedThreadID(from: result, resuming: resumeID)
                // Codex accepts resume developerInstructions but can omit them from
                // the next model request (openai/codex#19045). Update both the native
                // baseline above and the model-visible developer context below.
                _ = try await connection.request("thread/inject_items", params: contextUpdateParams(request, threadID: threadID))
            } else {
                let result = try await connection.request(
                    "thread/start",
                    params: startParams(request, configOverride: threadConfigOverride)
                )
                threadID = try resolvedThreadID(from: result, resuming: nil)
            }

            if let policy = mcpVerification {
                try await CodexMCPInventoryVerifier.verify(
                    connection: connection,
                    threadID: threadID,
                    policy: policy
                )
            }
            guard !Task.isCancelled else { throw CancellationError() }

            await decoder.recordThreadID(threadID)
            continuation.yield(.sessionStarted(SessionStarted(
                nativeSessionID: threadID,
                model: request.model
            )))

            // `turn/start` returns as soon as the turn is *accepted* — its
            // result carries `status: inProgress`. The turn's content and its
            // completion both arrive later as notifications.
            let started = try await connection.request("turn/start", params: turnParams(request, threadID: threadID))
            await decoder.recordNativeTurnID(CodexTurnDecoder.nativeTurnID(from: started))

            // The disconnect callback runs after all buffered notifications,
            // even when a short-lived app-server exits just after its reply.
            await decoder.waitForTurnEnd()

            if Task.isCancelled {
                continuation.yield(.failed(.cancelled))
            } else {
                await decoder.finishTurn(threadID: threadID)
            }
        } catch {
            if Task.isCancelled {
                continuation.yield(.failed(.cancelled))
            } else {
                let stderr = await process.collectedStderr()
                continuation.yield(.failed(
                    stderr.isEmpty
                        ? .protocolViolation(String(describing: error))
                        : .processExited(code: -1, stderr: stderr)
                ))
            }
        }

        await connection.close()
        process.closeStdin()
        await process.terminate()
        // terminate only sends a signal. Do not let the next turn resume while
        // this process still owns the native thread's persistence writer.
        _ = await process.waitForExit()
        continuation.finish()
    }

    /// Keeps the local tool server's `127.0.0.1` URL off any HTTP proxy.
    ///
    /// Codex's MCP client (reqwest) honours the macOS *system* proxy but not its
    /// exception list, so with Surge/ClashX enabled the loopback request goes to
    /// the proxy, which answers `503 Connection Closed` and the tool server never
    /// connects. `NO_PROXY` is the one knob reqwest checks for system proxies too.
    /// Existing entries are kept; both spellings are set because tools disagree
    /// on which one they read.
    static func bypassProxyForLoopback(_ environment: inout [String: String]) {
        let loopback = ["127.0.0.1", "localhost", "::1"]
        let existing = (environment["NO_PROXY"] ?? environment["no_proxy"] ?? "")
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        let merged = (existing + loopback.filter { !existing.contains($0) })
            .joined(separator: ",")
        environment["NO_PROXY"] = merged
        environment["no_proxy"] = merged
    }

    private func finishCancelled(_ continuation: AsyncStream<AgentEvent>.Continuation) {
        continuation.yield(.failed(.cancelled))
        continuation.finish()
    }

    // MARK: - Params

    /// Codex has no per-turn reasoning field: effort is a config key, and the
    /// child process is spawned per turn, so the turn's choice rides in on `-c`.
    ///
    /// A `configOverrides` entry that already pins `model_reasoning_effort`
    /// wins — a deployment that hard-codes the key meant it, and appending a
    /// second `-c` for the same key would leave which one applies up to the
    /// CLI's merge order.
    func launchArguments(mcpOverrides: [String] = [], effort: String? = nil) -> [String] {
        var arguments = ["app-server", "--listen", "stdio://"]
            + mcpOverrides
            + configOverrides.flatMap { ["-c", $0] }
        if mcpVerification?.disableRemoteFeatures == true {
            arguments += ["-c", "features.apps=false", "-c", "features.remote_plugin=false"]
        }
        if let effort, !effort.isEmpty, !pinsReasoningEffort {
            arguments += ["-c", "model_reasoning_effort=\"\(effort)\""]
        }
        return arguments
    }

    private var pinsReasoningEffort: Bool {
        configOverrides.contains { override in
            override.split(separator: "=", maxSplits: 1).first?
                .trimmingCharacters(in: .whitespaces) == "model_reasoning_effort"
        }
    }

    func startParams(_ request: AgentSendRequest, configOverride: [String: JSONValue]? = nil) -> JSONValue {
        var params: [String: JSONValue] = [
            "cwd": .string(request.workingDirectory.path),
            "approvalPolicy": .string(effectiveApprovalPolicy(request).rawValue),
            "sandbox": .string(effectiveSandbox(request).rawValue),
            "approvalsReviewer": .string(effectiveApprovalsReviewer(request)),
        ]
        if let configOverride {
            params["config"] = .object(configOverride)
        }
        // Codex has no `--append-system-prompt`; context rides on the thread as
        // developer instructions instead.
        var instructions: [String] = []
        if !request.contextText.isEmpty { instructions.append(request.contextText) }
        if Self.isPlanMode(request) { instructions.append(Self.planModeInstructions) }
        if !instructions.isEmpty {
            params["developerInstructions"] = .string(instructions.joined(separator: "\n\n"))
        }
        return .object(params)
    }

    /// Resume must refresh developer instructions at the same priority as thread/start.
    /// Repeating context in the user prompt cannot override an older developer rule
    /// (for example, a host that previously prohibited web research).
    func resumeParams(_ request: AgentSendRequest, threadID: String, configOverride: [String: JSONValue]? = nil) -> JSONValue {
        var params = startParams(request, configOverride: configOverride).objectValue ?? [:]
        params["threadId"] = .string(threadID)
        // An empty context explicitly clears a previous host instruction.
        if params["developerInstructions"] == nil {
            params["developerInstructions"] = .string("")
        }
        return .object(params)
    }

    func contextUpdateParams(_ request: AgentSendRequest, threadID: String) -> JSONValue {
        let context = resumeParams(request, threadID: threadID)["developerInstructions"]?.stringValue ?? ""
        let text = "Current RxAgentSDK host context, replacing earlier RxAgentSDK host context for this conversation:\n\n"
            + (context.isEmpty ? "The host has no additional instructions for this turn." : context)
        return .object([
            "threadId": .string(threadID),
            "items": .array([.object([
                "type": .string("message"),
                "role": .string("developer"),
                "content": .array([.object(["type": .string("input_text"), "text": .string(text)])]),
            ])]),
        ])
    }

    func turnParams(_ request: AgentSendRequest, threadID: String) -> JSONValue {
        var params: [String: JSONValue] = [
            "threadId": .string(threadID),
            "cwd": .string(request.workingDirectory.path),
            "input": Self.turnInput(prompt: request.prompt, attachments: request.attachments),
            "approvalPolicy": .string(effectiveApprovalPolicy(request).rawValue),
            "sandboxPolicy": sandboxPolicy(request),
            "approvalsReviewer": .string(effectiveApprovalsReviewer(request)),
        ]
        if let model = request.model { params["model"] = .string(model) }
        if let fast = request.fastMode { params["serviceTierForTurn"] = .string(fast ? "priority" : "default") }
        return .object(params)
    }

    private static func isPlanMode(_ request: AgentSendRequest) -> Bool {
        request.planMode || request.permissionMode == .plan
    }

    /// User input in the shape `turn/start` and `turn/steer` both take.
    static func turnInput(prompt: String, attachments: [AgentAttachment]) -> JSONValue {
        .array([.object([
            "type": .string("text"),
            "text": .string(prompt),
        ])] + attachments.map { attachment in
            switch attachment.kind {
            case .image(let data, let mimeType):
                .object(["type": .string("image"),
                         "url": .string("data:\(mimeType);base64,\(data.base64EncodedString())")])
            case .file(let url):
                .object(["type": .string("text"), "text": .string("Attached file: \(url.path)")])
            case .text(let text):
                .object(["type": .string("text"), "text": .string(text)])
            }
        })
    }

    private func effectiveApprovalPolicy(_ request: AgentSendRequest) -> CodexApprovalPolicy {
        if processLauncher != nil { return approvalPolicy }
        if Self.isPlanMode(request) { return .onRequest }
        return switch request.permissionMode {
        case .default, .plan: .untrusted
        case .acceptEdits, .auto: .onRequest
        case .bypassPermissions: .never
        }
    }

    /// Auto hands approval requests to Codex's own `auto_review` reviewer, which
    /// judges each escalation by risk instead of approving everything. Every
    /// other mode keeps approvals with the user. Sent on every thread and turn
    /// so switching away from Auto takes the reviewer back out.
    private func effectiveApprovalsReviewer(_ request: AgentSendRequest) -> String {
        !Self.isPlanMode(request) && request.permissionMode == .auto ? "auto_review" : "user"
    }

    private func effectiveSandbox(_ request: AgentSendRequest) -> CodexSandboxMode {
        if Self.isPlanMode(request) { return .readOnly }
        if processLauncher != nil { return sandbox }
        return request.permissionMode == .bypassPermissions ? .dangerFullAccess : sandbox
    }

    private func sandboxPolicy(_ request: AgentSendRequest) -> JSONValue {
        switch effectiveSandbox(request) {
        case .readOnly:
            .object(["type": .string("readOnly"), "networkAccess": .bool(false)])
        case .dangerFullAccess:
            .object(["type": .string("dangerFullAccess")])
        case .workspaceWrite:
            .object(["type": .string("workspaceWrite")])
        }
    }

    static let planModeInstructions = """
    Plan mode is enabled. Produce a clear, step-by-step plan using the update_plan tool. \
    Do not modify files; do not run commands that mutate state. Read-only inspection is \
    allowed. End with a concise summary of the proposed plan and wait for the user to \
    disable plan mode before making changes.
    """

    func resolvedThreadID(from result: JSONValue, resuming expected: String?) throws -> String {
        if processLauncher != nil {
            // Only the provider's native thread identity belongs in a job
            // journal. A top-level response ID is not a resumable session.
            guard let id = result["thread"]?["id"]?.stringValue,
                  !id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  expected == nil || id == expected else {
                throw AgentError.protocolViolation("Codex did not return the expected thread identity.")
            }
            return id
        }
        return Self.threadID(from: result) ?? expected ?? UUID().uuidString
    }

    static func threadID(from value: JSONValue) -> String? {
        if let object = value.objectValue {
            for key in ["threadId", "thread_id", "id"] {
                if let id = object[key]?.stringValue { return id }
            }
            if let nested = object["thread"]?.objectValue {
                for key in ["threadId", "thread_id", "id"] {
                    if let id = nested[key]?.stringValue { return id }
                }
            }
        }
        return value.stringValue
    }

    // MARK: - Lifecycle

    public func cancel(turn: UUID) async {
        await runtime.cancel(turnID: turn)
    }

    public func updatePermissionMode(turn: UUID, mode: PermissionMode) async {
        await runtime.updatePermissionMode(turnID: turn, mode: mode)
    }

    /// Delivers extra input to the running turn with the app server's
    /// `turn/steer`.
    ///
    /// The thread keeps its context and the agent folds the instruction into
    /// the work in flight. `expectedTurnId` is a server-checked precondition,
    /// so a steer that races the end of the turn is rejected rather than
    /// misapplied. Returns `true` only once the server confirms the same turn
    /// took it.
    public func steer(turn: UUID, prompt: String, attachments: [AgentAttachment]) async -> Bool {
        guard let live = await runtime.live(turnID: turn),
              let target = await live.decoder.steerTarget()
        else { return false }
        let params: JSONValue = .object([
            "threadId": .string(target.threadID),
            "expectedTurnId": .string(target.turnID),
            "input": Self.turnInput(prompt: prompt, attachments: attachments),
        ])
        guard let result = try? await live.connection.request("turn/steer", params: params) else {
            return false
        }
        let accepted = result["turnId"]?.stringValue ?? CodexTurnDecoder.nativeTurnID(from: result)
        return accepted == nil || accepted == target.turnID
    }

    public func endSession(thread: AgentThreadID) async {}
}

actor CodexRuntime {
    /// What a steer needs to reach a running turn.
    struct LiveTurn: Sendable {
        let connection: JSONRPCConnection
        let decoder: CodexTurnDecoder
    }

    private var processes: [UUID: ManagedProcess] = [:]
    private var decoders: [UUID: CodexTurnDecoder] = [:]
    private var liveTurns: [UUID: LiveTurn] = [:]
    /// Turns stopped before their child registered. Without these a cancel
    /// that arrives during launch finds nothing to signal and is simply lost.
    private var cancelled: Set<UUID> = []

    func updatePermissionMode(turnID: UUID, mode: PermissionMode) async {
        guard let decoder = decoders[turnID] else { return }
        await decoder.updatePermissionMode(mode)
    }

    /// Returns false when the turn was already cancelled; the caller must then
    /// tear the process down itself.
    func register(
        turnID: UUID, process: ManagedProcess,
        connection: JSONRPCConnection? = nil, decoder: CodexTurnDecoder? = nil
    ) -> Bool {
        if cancelled.remove(turnID) != nil { return false }
        processes[turnID] = process
        if let decoder { decoders[turnID] = decoder }
        if let connection, let decoder {
            liveTurns[turnID] = LiveTurn(connection: connection, decoder: decoder)
        }
        return true
    }

    func live(turnID: UUID) -> LiveTurn? {
        processes[turnID] == nil ? nil : liveTurns[turnID]
    }

    func remove(turnID: UUID) {
        processes.removeValue(forKey: turnID)
        decoders.removeValue(forKey: turnID)
        liveTurns.removeValue(forKey: turnID)
        cancelled.remove(turnID)
    }

    /// Interrupts the turn's child and waits for it to actually exit, so the
    /// caller knows the next turn can safely resume the same native thread.
    func cancel(turnID: UUID) async {
        decoders.removeValue(forKey: turnID)
        guard let process = processes.removeValue(forKey: turnID) else {
            cancelled.insert(turnID)
            return
        }
        await process.interrupt()
        _ = await process.waitForExit()
    }
}
#endif
