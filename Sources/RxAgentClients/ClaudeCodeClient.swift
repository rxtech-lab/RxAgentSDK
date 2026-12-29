#if os(macOS) || os(Linux)
import Foundation
import RxAgentBridge
import RxAgentCore
import RxAgentProcess

/// Drives the `claude` CLI in streaming stream-json mode.
public struct ClaudeCodeClient: AgentClient {
    public let id: AgentClientID
    public let displayName: String
    public var provider: AgentProvider { .claudeCode }
    public let capabilities: AgentCapabilities
    public var sessionScope: String? { accountDirectory?.standardizedFileURL.path }

    /// Send approvals over the CLI pipes when the child cannot reach a host HTTP hook.
    public var usesStdioPermissions = false
    /// A host launcher receives exactly the environment supplied to this client.
    public var processLauncher: AgentProcessLauncher?

    /// Tools pre-approved via `--allowedTools`, so internal agent mechanics
    /// (Read/Grep/Task) don't each cost an approval round trip.
    @available(*, deprecated, message: "Use [String].claudeReadOnlyTools() or .claudeDefaultTools()")
    public static let defaultSafeTools = [
        "Read", "Glob", "Grep", "LS",
        "TodoRead", "TodoWrite",
        "Agent", "Task", "TaskOutput",
        "Notebook", "NotebookEdit",
        "WebSearch", "WebFetch",
    ]

    let binaryPath: String?
    let accountDirectory: URL?
    let extraArguments: [String]
    let environmentOverrides: [String: String]
    let preapprovedTools: [String]
    let reasoningLevels: [AgentReasoningOption]

    private let runtime: ClaudeRuntime

    public init(
        id: AgentClientID = .claudeCode,
        displayName: String = "Claude Code",
        binaryPath: String? = nil,
        accountDirectory: URL? = nil,
        extraArguments: [String] = [],
        environment: [String: String] = [:],
        preapprovedTools: [String] = .claudeDefaultTools(),
        reasoningLevels: [AgentReasoningOption] = .claudeCodeEfforts,
        capabilities: AgentCapabilities = .claudeCodeDefaults
    ) {
        self.id = id
        self.displayName = displayName
        self.binaryPath = binaryPath
        self.accountDirectory = accountDirectory
        self.extraArguments = extraArguments
        self.environmentOverrides = environment
        self.preapprovedTools = preapprovedTools
        self.reasoningLevels = reasoningLevels
        self.capabilities = capabilities
        self.runtime = ClaudeRuntime()
    }

    // MARK: - Availability

    public func isAvailable() async -> Bool {
        await resolveBinary() != nil
    }

    func resolveBinary() async -> String? {
        if let binaryPath { return binaryPath }
        return await NativeAgentRuntime(.claude).executablePath()
    }

    func launchEnvironment() async throws -> [String: String] {
        try await NativeAgentRuntime(.claude, accountDirectory: accountDirectory)
            .environment(overrides: environmentOverrides)
    }

    /// What the installed CLI reports for the user's account, or ``fallbackModels``
    /// if it isn't installed or can't answer. May launch the CLI, which can take seconds.
    public func availableModels() async -> [AgentModelOption] {
        guard let binary = await resolveBinary() else { return fallbackModels }
        guard let environment = try? await launchEnvironment() else { return fallbackModels }
        let extraArguments = extraArguments
        let key = "claude|\(sessionScope ?? "")|\(binary)|\(extraArguments)|\(environmentOverrides.sorted { $0.key < $1.key })"
        return await CLIModelCatalog.models(key: key, fallback: fallbackModels) {
            try await ClaudeModelList.discover(binary: binary, extraArguments: extraArguments, environment: environment)
        }
    }

    /// Recent models, for when the CLI can't be asked. They may not suit the user's
    /// account. Kept current by `.github/scripts/update_claude_models.py`.
    public var fallbackModels: [AgentModelOption] {
        [
            AgentModelOption(id: "claude-fable-5-1", displayName: "Fable 5.1"),
            AgentModelOption(id: "claude-opus-5-5[1m]", displayName: "Opus 5.5 (1M)"),
            AgentModelOption(id: "claude-sonnet-5-5", displayName: "Sonnet 5.5"),
            AgentModelOption(id: "claude-haiku-5-5", displayName: "Haiku 5.5"),
        ]
    }

    /// What `--effort` accepts. Narrow this at `init` when the deployment pins a
    /// model that supports fewer levels — an older Opus takes `low`/`medium`/
    /// `high` only, and the CLI rejects a level its model does not know.
    public func availableReasoningLevels() async -> [AgentReasoningOption] {
        reasoningLevels
    }

    public func availableReasoningLevels(model: String?, workingDirectory: URL) async -> [AgentReasoningOption] {
        guard let model, reasoningLevels == .claudeCodeEfforts else { return reasoningLevels }
        return await availableModels().first { $0.id == model }?.reasoningLevels ?? reasoningLevels
    }

    /// Warm the PATH cache so the first turn doesn't pay a login-shell round trip.
    public func prewarm() async {
        await ShellEnvironment.shared.prewarm()
    }

    // MARK: - Send

    public func send(_ request: AgentSendRequest) -> AsyncStream<AgentEvent> {
        AsyncStream { continuation in
            let task = Task {
                await run(request, continuation: continuation)
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    private func run(
        _ request: AgentSendRequest,
        continuation: AsyncStream<AgentEvent>.Continuation
    ) async {
        continuation.yield(.turnStarted(turnID: request.turnID))

        guard let binary = await resolveBinary() else {
            continuation.yield(.failed(.binaryNotFound(name: "claude")))
            continuation.finish()
            return
        }

        // Approval hooks and MCP servers both need files on disk for this turn.
        let session: ClaudeTurnFiles
        do {
            session = try ClaudeTurnFiles(
                request: request, preapprovedTools: preapprovedTools, usesStdioPermissions: usesStdioPermissions
            )
            try await session.stageHooks(request: request)
        } catch {
            continuation.yield(.failed(.protocolViolation("could not stage turn config: \(error)")))
            continuation.finish()
            return
        }
        defer { session.cleanUp() }

        let arguments = buildArguments(request: request, files: session) + extraArguments

        let process: ManagedProcess
        do {
            let environment = processLauncher == nil ? try await launchEnvironment() : environmentOverrides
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

        // A stop that landed while the child was launching found nothing to
        // signal; honour it here, before the prompt is ever written.
        guard await runtime.register(turnID: request.turnID, process: process,
                                     runToken: usesStdioPermissions ? "" : session.runToken),
              !Task.isCancelled
        else {
            await runtime.remove(turnID: request.turnID)
            await process.terminate()
            continuation.yield(.failed(.cancelled))
            continuation.finish()
            return
        }

        // The prompt is *not* an argument. With `--input-format stream-json` it
        // goes over stdin as a JSON user message, so stdin has to stay open.
        do {
            try await runtime.write(
                turnID: request.turnID,
                userMessage: Self.userFrame(content: userMessageContent(request))
            )
        } catch {
            continuation.yield(.failed(.processExited(
                code: -1,
                stderr: await process.collectedStderr()
            )))
            await runtime.remove(turnID: request.turnID)
            await process.terminate()
            continuation.finish()
            return
        }

        var decoder = ClaudeWireDecoder()
        var sawResult = false
        var protocolFailure: AgentError?

        for await line in process.stdoutLines() {
            if Task.isCancelled { break }
            guard let frame = JSONValue(jsonString: line) else { continue }
            if usesStdioPermissions {
                let type = frame["type"]?.stringValue
                if type == "control_request" || type == "control_cancel_request" {
                    do {
                        try await runtime.handleControl(frame, request: request, clientID: id, continuation: continuation)
                    } catch {
                        protocolFailure = .protocolViolation("Invalid Claude permission exchange")
                        break
                    }
                    continue
                }
                if type == "result", frame["is_error"]?.boolValue == nil {
                    protocolFailure = .protocolViolation("Missing Claude result status")
                    break
                }
            }
            for event in decoder.decode(frame) {
                if !usesStdioPermissions, case .sessionStarted(let started) = event {
                    await ApprovalServer.shared.recordReportedMode(
                        runToken: session.runToken,
                        mode: started.permissionMode
                    )
                }
                if case .turnEnded(let result) = event, !result.isBackgroundFollowUp {
                    sawResult = true
                    // Closing stdin lets the CLI flush and exit cleanly — unless
                    // a steer is still waiting to be read. The CLI runs that one
                    // as a follow-up turn after this result, so stdin stays open
                    // until the follow-up's own result arrives.
                    await runtime.closeStdinIfIdle(
                        turnID: request.turnID,
                        replayedUserMessages: decoder.replayedUserMessages
                    )
                }
                continuation.yield(event)
            }
        }

        for event in decoder.finish() { continuation.yield(event) }

        if Task.isCancelled {
            continuation.yield(.failed(.cancelled))
        } else if let protocolFailure {
            continuation.yield(.failed(protocolFailure))
        } else if !sawResult {
            // A wrapper may close stdout but keep waiting for input. A
            // supervised turn can no longer complete once that pipe closes.
            if usesStdioPermissions { await process.terminate() }
            let stderr = await process.collectedStderr()
            let code = await process.waitForExit()
            continuation.yield(.failed(.processExited(code: code, stderr: stderr)))
        }

        await runtime.remove(turnID: request.turnID)
        await process.terminate()
        continuation.finish()
    }

    // MARK: - Prompt & arguments

    /// Claude takes context through `--append-system-prompt`, so the prompt
    /// itself stays clean.
    private static func composePrompt(_ prompt: String, attachments: [AgentAttachment]) -> String {
        var prompt = prompt
        let files = attachments.compactMap { attachment -> String? in
            guard case .file(let url) = attachment.kind else { return nil }
            return url.path
        }
        if !files.isEmpty {
            prompt += "\n\nAttached files:\n" + files.map { "- \($0)" }.joined(separator: "\n")
        }
        return prompt
    }

    func userMessageContent(_ request: AgentSendRequest) -> [[String: Any]] {
        Self.userMessageContent(prompt: request.prompt, attachments: request.attachments)
    }

    static func userMessageContent(prompt: String, attachments: [AgentAttachment]) -> [[String: Any]] {
        var content: [[String: Any]] = [["type": "text", "text": composePrompt(prompt, attachments: attachments)]]
        for attachment in attachments {
            switch attachment.kind {
            case .image(let data, let mimeType):
                content.append(["type": "image", "source": [
                    "type": "base64", "media_type": mimeType,
                    "data": data.base64EncodedString(),
                ]])
            case .text(let text):
                content.append(["type": "text", "text": text])
            case .file:
                break // File paths are already included by composePrompt.
            }
        }
        return content
    }

    /// One NDJSON `user` frame, the shape both the prompt and every steer use.
    static func userFrame(content: [[String: Any]]) -> [String: Any] {
        ["type": "user", "message": ["role": "user", "content": content]]
    }

    func buildArguments(request: AgentSendRequest, files: ClaudeTurnFiles) -> [String] {
        var arguments = [
            "-p",
            "--input-format", "stream-json",
            "--output-format", "stream-json",
            "--verbose",
            "--include-partial-messages",
            // Echoes each stdin user frame once the CLI takes it, which is how
            // the client knows a steer was read (``AgentEvent/userInputAccepted``).
            "--replay-user-messages",
        ]

        let effectiveMode: PermissionMode = request.planMode ? .plan : request.permissionMode
        if effectiveMode != .default {
            arguments += ["--permission-mode", effectiveMode.rawValue]
        }

        if usesStdioPermissions {
            arguments += ["--permission-prompt-tool", "stdio"]
        } else if !effectiveMode.skipsHookPipeline {
            let allowed = Self.allowedToolArgument(for: request, preapproved: preapprovedTools)
            if !allowed.isEmpty {
                arguments += ["--allowedTools", allowed.joined(separator: ",")]
            }
        }

        let disallowed = Self.disallowedToolArgument(for: request)
        if !disallowed.isEmpty {
            arguments += ["--disallowedTools", disallowed.joined(separator: ",")]
        }

        if let hookSettingsPath = files.hookSettingsPath {
            arguments += ["--settings", hookSettingsPath]
        } else if let fast = request.fastMode {
            arguments += ["--settings", JSONValue.object(["fastMode": .bool(fast)]).jsonString]
        }

        if let mcpConfigPath = files.mcpConfigPath {
            arguments += ["--strict-mcp-config", "--mcp-config", mcpConfigPath]
        }

        // The CLI honours exactly one `--append-system-prompt`, so every section
        // has to be joined into a single value.
        if !request.contextText.isEmpty {
            arguments += ["--append-system-prompt", request.contextText]
        }

        if let resumeSessionID = request.resumeSessionID {
            arguments += ["--resume", resumeSessionID]
        }
        if let model = request.model {
            arguments += ["--model", model]
        }
        if let effort = request.effort {
            arguments += ["--effort", effort]
        }

        return arguments
    }

    /// What `--allowedTools` should say this turn.
    ///
    /// Without a turn allowlist this is just the client's pre-approved set —
    /// internal mechanics that shouldn't each cost an approval round trip.
    ///
    /// **With** one, the pre-approved set is dropped. An allowlist means the
    /// host has enumerated the entire surface it wants reachable; silently
    /// re-adding `Read`, `Bash` and friends underneath it would defeat the
    /// point for an app whose agent has no business touching the filesystem.
    /// Each name is expanded into the namespaced spellings the CLI will
    /// actually see (see ``MCPToolName``), since the host declares bare names.
    public static func allowedToolArgument(
        for request: AgentSendRequest,
        preapproved: [String]
    ) -> [String] {
        guard let allowed = request.allowedTools else { return preapproved }

        let servers = request.mcpServerNames
        var result: [String] = []
        for name in allowed where !request.disallowedTools.contains(name) {
            for spelling in MCPToolName.spellings(of: name, servers: servers)
            where !result.contains(spelling) {
                result.append(spelling)
            }
        }
        return result
    }

    public static func disallowedToolArgument(for request: AgentSendRequest) -> [String] {
        let servers = request.mcpServerNames
        var result: [String] = []
        for name in request.disallowedTools {
            for spelling in MCPToolName.spellings(of: name, servers: servers)
            where !result.contains(spelling) {
                result.append(spelling)
            }
        }
        return result
    }

    // MARK: - Lifecycle

    public func cancel(turn: UUID) async {
        await runtime.cancel(turnID: turn)
    }

    public func updatePermissionMode(turn: UUID, mode: PermissionMode) async {
        guard let runToken = await runtime.runToken(for: turn) else { return }
        await ApprovalServer.shared.updateMode(runToken: runToken, mode: mode)
    }

    /// Writes another `user` frame to the running turn's stdin.
    ///
    /// `--input-format stream-json` keeps stdin open for exactly this: the CLI
    /// folds the message in at its next agent-loop boundary, or — when it
    /// arrives after the last tool call — runs it as a follow-up turn right
    /// after the current `result`. Returns `false` once stdin is closed, which
    /// is how a turn that already finished is told apart from a running one.
    public func steer(turn: UUID, prompt: String, attachments: [AgentAttachment]) async -> Bool {
        let content = Self.userMessageContent(prompt: prompt, attachments: attachments)
        return await runtime.steer(turnID: turn, userMessage: Self.userFrame(content: content))
    }

    public func endSession(thread: AgentThreadID) async {
        // Claude holds no cross-turn process; each turn is its own child.
    }
}

/// Per-client mutable state. Kept off the `Sendable` struct so `AgentClient`
/// conformers stay value types.
actor ClaudeRuntime {
    private var processes: [UUID: ManagedProcess] = [:]
    private var runTokens: [UUID: String] = [:]
    private var pendingPermissions: [UUID: (id: String, task: Task<Void, Never>)] = [:]
    /// User frames written to each turn's stdin: the prompt plus every steer.
    private var writtenUserMessages: [UUID: Int] = [:]
    /// Turns whose stdin is closed; a steer to one of these is declined.
    private var closedStdin: Set<UUID> = []
    /// Turns stopped before their child registered. Without these a cancel
    /// that arrives during launch finds nothing to signal and is simply lost.
    private var cancelled: Set<UUID> = []

    /// Returns false when the turn was already cancelled; the caller must then
    /// tear the process down itself.
    func register(turnID: UUID, process: ManagedProcess, runToken: String = "") -> Bool {
        if cancelled.remove(turnID) != nil { return false }
        processes[turnID] = process
        if !runToken.isEmpty { runTokens[turnID] = runToken }
        return true
    }

    func runToken(for turnID: UUID) -> String? {
        runTokens[turnID]
    }

    func remove(turnID: UUID) {
        pendingPermissions.removeValue(forKey: turnID)?.task.cancel()
        processes.removeValue(forKey: turnID)
        runTokens.removeValue(forKey: turnID)
        cancelled.remove(turnID)
        writtenUserMessages.removeValue(forKey: turnID)
        closedStdin.remove(turnID)
    }

    /// Resolve outside the reader so a cancelled request or child exit can
    /// still be observed while the user decides. Only one approval can be live
    /// per turn. A second request never inherits the first one's decision.
    func handleControl(
        _ frame: JSONValue, request: AgentSendRequest, clientID: AgentClientID,
        continuation: AsyncStream<AgentEvent>.Continuation
    ) throws {
        let turnID = request.turnID
        guard let id = frame["request_id"]?.stringValue, !id.isEmpty else {
            throw AgentError.protocolViolation("Missing Claude control request ID")
        }
        if frame["type"]?.stringValue == "control_cancel_request" {
            if pendingPermissions[turnID]?.id == id {
                pendingPermissions.removeValue(forKey: turnID)?.task.cancel()
            }
            return
        }
        guard let control = frame["request"]?.objectValue else {
            throw AgentError.protocolViolation("Missing Claude control request")
        }
        guard pendingPermissions[turnID] == nil,
              control["subtype"]?.stringValue == "can_use_tool",
              let name = control["tool_name"]?.stringValue, !name.isEmpty,
              name != "AskUserQuestion", request.permitsTool(named: name),
              let input = control["input"]?.objectValue else {
            try reply(turnID: turnID, id: id, decision: .deny, input: [:])
            return
        }
        let permission = PermissionRequest(
            id: id, toolName: name, toolInput: input,
            mode: request.planMode ? .plan : request.permissionMode,
            threadID: request.threadID, clientID: clientID
        )
        continuation.yield(.permissionRequested(permission))
        let task = Task {
            let decision = await request.permissions.resolve(permission)
            guard !Task.isCancelled else { return }
            pendingPermissions.removeValue(forKey: turnID)
            do {
                try reply(turnID: turnID, id: id, decision: decision, input: input)
            } catch {
                // A broken pipe cannot complete the approval exchange.
                await processes[turnID]?.terminate()
            }
        }
        pendingPermissions[turnID] = (id, task)
    }

    private func reply(turnID: UUID, id: String, decision: PermissionDecision, input: [String: JSONValue]) throws {
        guard let process = processes[turnID], !closedStdin.contains(turnID) else {
            throw AgentError.protocolViolation("stdin is closed")
        }
        let result: JSONValue
        if case .allowWithInput(let updated) = decision {
            result = ["behavior": "allow", "updatedInput": updated]
        } else if decision.isAllowed {
            result = ["behavior": "allow", "updatedInput": .object(input)]
        } else {
            result = ["behavior": "deny", "message": .string(decision.reason ?? "Declined")]
        }
        let response: JSONValue = [
            "type": "control_response",
            "response": ["subtype": "success", "request_id": .string(id), "response": result],
        ]
        try process.write(line: response.jsonString)
    }

    /// Writes the turn's prompt. Throws when the CLI already died.
    func write(turnID: UUID, userMessage: [String: Any]) throws {
        guard let process = processes[turnID], !closedStdin.contains(turnID) else {
            throw AgentError.protocolViolation("stdin is closed")
        }
        try process.write(jsonLine: userMessage)
        writtenUserMessages[turnID, default: 0] += 1
    }

    /// Writes a steer if the turn is still reading stdin.
    ///
    /// Actor isolation is what makes this safe against the turn ending: the
    /// close in ``closeStdinIfIdle(turnID:replayedUserMessages:)`` and this
    /// write can't interleave, so a steer either lands before stdin closes
    /// (and is answered) or is declined.
    func steer(turnID: UUID, userMessage: [String: Any]) -> Bool {
        guard (writtenUserMessages[turnID] ?? 0) > 0 else { return false }
        do {
            try write(turnID: turnID, userMessage: userMessage)
            return true
        } catch {
            return false
        }
    }

    /// Closes stdin at the end of a foreground turn unless a steer is still
    /// unread.
    ///
    /// A CLI that never echoes input (no `--replay-user-messages` support)
    /// reports zero replays; it is treated as caught up so the turn can't hang
    /// waiting for an echo that will never come.
    func closeStdinIfIdle(turnID: UUID, replayedUserMessages: Int) {
        guard let process = processes[turnID], !closedStdin.contains(turnID) else { return }
        let written = writtenUserMessages[turnID] ?? 0
        if replayedUserMessages > 0, replayedUserMessages < written { return }
        pendingPermissions.removeValue(forKey: turnID)?.task.cancel()
        closedStdin.insert(turnID)
        process.closeStdin()
    }

    /// Interrupts the turn's child and waits for it to actually exit, so a
    /// following `--resume` never shares the session with a dying process.
    func cancel(turnID: UUID) async {
        pendingPermissions.removeValue(forKey: turnID)?.task.cancel()
        runTokens.removeValue(forKey: turnID)
        guard let process = processes.removeValue(forKey: turnID) else {
            cancelled.insert(turnID)
            return
        }
        await process.interrupt()
        _ = await process.waitForExit()
    }
}
#endif
