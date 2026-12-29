#if os(macOS) || os(Linux)
import Foundation
import RxAgentCore
import RxAgentProcess

/// Translates ACP `session/update` notifications into ``AgentEvent`` and serves
/// the agent's callbacks into the client (filesystem access, permission prompts).
///
/// Long-lived: it outlives a single turn because the pooled ACP process does,
/// so ``begin(turnID:continuation:permissions:permissionMode:)`` re-points it at
/// each new turn's stream.
actor ACPUpdateDecoder {
    private let clientID: AgentClientID
    private let singleJob: Bool

    private var continuation: AsyncStream<AgentEvent>.Continuation?
    private(set) var pendingPermissions = 0
    private var permissions: (any PermissionResolving)?
    private var permissionMode: PermissionMode = .default
    private var threadID: AgentThreadID?
    private var onModeChanged: (@Sendable (PermissionMode) async -> Void)?
    private var startedAt = Date()
    private var configUpdate: JSONValue?
    private var modeUpdate: String?

    func takeConfigUpdate() -> JSONValue? {
        defer { configUpdate = nil }
        return configUpdate
    }

    func takeModeUpdate() -> String? {
        defer { modeUpdate = nil }
        return modeUpdate
    }

    func updatePermissionMode(_ mode: PermissionMode) {
        guard !singleJob else { return }
        permissionMode = mode
    }

    private var messageOpen = false
    private var textBlockOpen = false
    private var thinkingBlockOpen = false
    /// Tool calls seen this turn, so an update for an unseen id can open one.
    private var liveToolCalls: Set<String> = []

    init(clientID: AgentClientID, singleJob: Bool = false) {
        self.clientID = clientID
        self.singleJob = singleJob
    }

    /// Point the decoder at a new turn's stream.
    func begin(
        turnID: UUID,
        continuation: AsyncStream<AgentEvent>.Continuation,
        permissions: any PermissionResolving,
        permissionMode: PermissionMode,
        threadID: AgentThreadID? = nil,
        onModeChanged: (@Sendable (PermissionMode) async -> Void)? = nil
    ) {
        self.continuation = continuation
        self.permissions = permissions
        self.permissionMode = singleJob ? .default : permissionMode
        self.threadID = threadID
        self.onModeChanged = onModeChanged
        self.startedAt = Date()
        messageOpen = false
        textBlockOpen = false
        thinkingBlockOpen = false
        liveToolCalls.removeAll()
    }

    // MARK: - Notifications

    func handleNotification(method: String, params: JSONValue) {
        guard method == "session/update" else { return }
        guard let update = params["update"]?.objectValue,
              let kind = update["sessionUpdate"]?.stringValue
        else { return }

        if kind == "config_option_update" {
            configUpdate = .object(update)
            return
        }
        if kind == "current_mode_update" {
            if let modeID = update["currentModeId"]?.stringValue ?? update["modeId"]?.stringValue {
                modeUpdate = modeID
            }
            return
        }
        // Ignore historical replay updates emitted during `session/load` before a turn starts.
        guard continuation != nil else { return }

        switch kind {
        case "config_option_update":
            break

        case "agent_message_chunk":
            let text = ACPToolNormalizer.text(from: update["content"])
            guard !text.isEmpty else { return }
            openTextBlock()
            continuation?.yield(.textDelta(text))

        case "agent_thought_chunk":
            let text = ACPToolNormalizer.text(from: update["content"])
            guard !text.isEmpty else { return }
            openThinkingBlock()
            continuation?.yield(.thinkingDelta(text))

        case "plan":
            if let items = TodoExtractor.parse(acpPlan: update) {
                continuation?.yield(.todos(items))
            }

        case "tool_call":
            emitToolCall(update)

        case "tool_call_update":
            emitToolCallUpdate(update)

        default:
            break
        }
    }

    // MARK: - Tool calls

    private func emitToolCall(_ update: [String: JSONValue]) {
        guard let toolCallID = update["toolCallId"]?.stringValue else { return }
        openMessage()
        closeOpenBlocks()

        let normalized = ACPToolNormalizer.normalize(
            kind: update["kind"]?.stringValue,
            title: update["title"]?.stringValue ?? "",
            update: update,
            rawInput: update["rawInput"]?.objectValue ?? [:]
        )

        liveToolCalls.insert(toolCallID)
        continuation?.yield(.toolCallStarted(id: toolCallID, name: normalized.name))
        continuation?.yield(.toolCallInput(id: toolCallID, input: normalized.input))
        emitResultIfFinished(toolCallID, update: update)
    }

    private func emitToolCallUpdate(_ update: [String: JSONValue]) {
        guard let toolCallID = update["toolCallId"]?.stringValue else { return }

        // Diffs often arrive on the update. Replace the input while keeping
        // an existing row's identity and position in the transcript.
        let diffs = ACPToolNormalizer.diffEntries(in: update)
        if !diffs.isEmpty {
            let normalized = ACPToolNormalizer.normalize(
                kind: update["kind"]?.stringValue,
                title: update["title"]?.stringValue ?? "",
                update: update,
                rawInput: update["rawInput"]?.objectValue ?? [:]
            )
            if liveToolCalls.insert(toolCallID).inserted {
                openMessage()
                closeOpenBlocks()
                continuation?.yield(.toolCallStarted(id: toolCallID, name: normalized.name))
            }
            continuation?.yield(.toolCallInput(id: toolCallID, input: normalized.input))
        }

        emitResultIfFinished(toolCallID, update: update)
    }

    private func emitResultIfFinished(_ toolCallID: String, update: [String: JSONValue]) {
        let status = update["status"]?.stringValue ?? ""
        guard status == "completed" || status == "failed" else { return }

        // The content array may contain only a diff, with the tool's
        // explanation or failure in rawOutput.
        let content = ACPToolNormalizer.text(from: update["content"])
        continuation?.yield(.toolCallResult(
            id: toolCallID,
            content: content.isEmpty ? ACPToolNormalizer.text(from: update["rawOutput"]) : content,
            isError: status == "failed"
        ))
    }

    // MARK: - Agent -> client requests

    func handleServerRequest(
        method: String,
        params: JSONValue
    ) async -> Result<JSONValue, JSONRPCConnection.JSONRPCError> {
        // A container must not read or write host paths through a callback,
        // even if it ignores the capabilities advertised in initialize.
        if singleJob, method != "session/request_permission" { return .failure(.methodNotFound) }
        switch method {
        case "fs/read_text_file":
            return readTextFile(params)
        case "fs/write_text_file":
            return writeTextFile(params)
        case "session/request_permission":
            pendingPermissions += 1
            defer { pendingPermissions -= 1 }
            return await requestPermission(params)
        default:
            return .failure(.methodNotFound)
        }
    }

    private func readTextFile(
        _ params: JSONValue
    ) -> Result<JSONValue, JSONRPCConnection.JSONRPCError> {
        guard let path = params["path"]?.stringValue else {
            return .failure(.init(code: -32602, message: "missing path"))
        }
        do {
            var content = try String(contentsOfFile: path, encoding: .utf8)
            // Optional line window.
            if let line = params["line"]?.intValue {
                let lines = content.components(separatedBy: "\n")
                let start = max(0, line - 1)
                let limit = params["limit"]?.intValue ?? (lines.count - start)
                let end = min(lines.count, start + max(0, limit))
                content = start < end ? lines[start..<end].joined(separator: "\n") : ""
            }
            return .success(.object(["content": .string(content)]))
        } catch {
            return .failure(.init(code: -32603, message: "could not read \(path): \(error)"))
        }
    }

    private func writeTextFile(
        _ params: JSONValue
    ) -> Result<JSONValue, JSONRPCConnection.JSONRPCError> {
        if permissionMode == .plan {
            return .failure(.init(code: -32000, message: "Plan mode is active: writing files is not permitted."))
        }
        guard let path = params["path"]?.stringValue,
              let content = params["content"]?.stringValue
        else {
            return .failure(.init(code: -32602, message: "missing path or content"))
        }
        do {
            let url = URL(filePath: path)
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try content.write(to: url, atomically: true, encoding: .utf8)
            return .success(.object([:]))
        } catch {
            return .failure(.init(code: -32603, message: "could not write \(path): \(error)"))
        }
    }

    /// ACP lets the agent define its own option list, so the SDK's allow/deny
    /// decision has to be mapped back onto whichever option ids it offered.
    private func requestPermission(
        _ params: JSONValue
    ) async -> Result<JSONValue, JSONRPCConnection.JSONRPCError> {
        let toolCall = params["toolCall"] ?? .object([:])
        let toolCallObject = toolCall.objectValue ?? [:]
        let rawInput = toolCall["rawInput"]?.objectValue ?? [:]
        let rawTitle = toolCall["title"]?.stringValue ?? ""
        let rawKind = toolCall["kind"]?.stringValue
        var options = params["options"]?.arrayValue ?? []

        let isQuestion = Self.isAskUserPermission(params)
        if singleJob {
            // A boolean job approval cannot answer a question or grant
            // permission beyond this call. Reject ambiguous option IDs.
            guard !isQuestion, rawKind?.lowercased() != "question", pendingPermissions == 1,
                  continuation != nil, let once = options.first(where: { $0["kind"]?.stringValue == "allow_once" }),
                  let id = once["optionId"]?.stringValue, !id.isEmpty,
                  options.filter({ $0["optionId"]?.stringValue == id }).count == 1
            else { return Self.permissionOutcome(for: .deny, in: []) }
            options = [once]
        }
        let toolName: String
        let toolInput: [String: JSONValue]
        if Self.isMCPToolCall(toolCallObject, rawInput: rawInput, title: rawTitle) {
            // Preserve MCP wrapper titles and rawInput intact so host resolvers
            // can inspect server/tool metadata without normalization clobbering it.
            toolName = rawTitle.isEmpty ? (rawKind ?? "Tool") : rawTitle
            toolInput = rawInput
        } else {
            let normalized = ACPToolNormalizer.normalize(
                kind: rawKind,
                title: rawTitle,
                update: toolCallObject,
                rawInput: rawInput
            )
            toolName = normalized.name
            toolInput = normalized.input
        }

        if !isQuestion, permissionMode == .bypassPermissions {
            return Self.permissionOutcome(for: .allow, in: options)
        }
        if !isQuestion, permissionMode == .acceptEdits, Self.isFileEdit(kind: rawKind, toolName: toolName) {
            return Self.permissionOutcome(for: .allow, in: options)
        }

        let request = PermissionRequest(
            id: toolCall["toolCallId"]?.stringValue ?? UUID().uuidString,
            toolName: toolName,
            toolInput: toolInput,
            mode: permissionMode,
            threadID: threadID,
            clientID: clientID
        )
        continuation?.yield(.permissionRequested(request))

        let decision = await permissions?.resolve(request) ?? .deny
        if !singleJob, case .allowAndSetMode(let newMode) = decision {
            permissionMode = newMode
            if let onModeChanged {
                await onModeChanged(newMode)
            }
        }
        return Self.permissionOutcome(for: decision, in: options)
    }

    static func permissionOutcome(
        for decision: PermissionDecision,
        in options: [JSONValue]
    ) -> Result<JSONValue, JSONRPCConnection.JSONRPCError> {
        let optionID = selectOptionID(for: decision, in: options)
        guard let optionID else {
            return .success(.object(["outcome": .object(["outcome": .string("cancelled")])]))
        }
        return .success(.object([
            "outcome": .object([
                "outcome": .string("selected"),
                "optionId": .string(optionID),
            ]),
        ]))
    }

    static func selectOptionID(for decision: PermissionDecision, in options: [JSONValue]) -> String? {
        func option(matching kind: String) -> String? {
            options.first { $0["kind"]?.stringValue == kind }?["optionId"]?.stringValue
        }
        func option(withPrefix prefix: String) -> String? {
            options.first { $0["kind"]?.stringValue?.hasPrefix(prefix) == true }?["optionId"]?.stringValue
        }

        switch decision {
        case .allowSessionTool, .allowAlwaysCommand:
            return option(matching: "allow_always")
                ?? option(matching: "allow_once")
                ?? option(withPrefix: "allow")
        case .allow, .allowAndSetMode, .allowWithInput:
            return option(matching: "allow_once")
                ?? option(matching: "allow_always")
                ?? option(withPrefix: "allow")
        case .deny, .denyWithReason:
            // Never fall back to `options.first` on deny — that is typically an
            // allow option and would approve a rejected call.
            return option(matching: "reject_once")
                ?? option(matching: "reject_always")
                ?? option(withPrefix: "reject")
        }
    }

    static func isFileEdit(kind: String?, toolName: String) -> Bool {
        if kind?.lowercased() == "edit" { return true }
        switch toolName.lowercased() {
        case "edit", "write", "multiedit", "multi_edit":
            return true
        default:
            return false
        }
    }

    static func isMCPToolCall(
        _ toolCall: [String: JSONValue],
        rawInput: [String: JSONValue],
        title: String
    ) -> Bool {
        if toolCall["serverName"]?.stringValue != nil { return true }
        let hasRawServer = rawInput["ServerName"]?.stringValue != nil
            || rawInput["serverName"]?.stringValue != nil
            || rawInput["server_name"]?.stringValue != nil
        let hasRawTool = rawInput["ToolName"]?.stringValue != nil
            || rawInput["toolName"]?.stringValue != nil
            || rawInput["tool_name"]?.stringValue != nil
        if hasRawServer && hasRawTool { return true }

        let lowered = title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return lowered.hasPrefix("mcp__")
            || lowered.hasPrefix("mcp tool ")
            || lowered.hasPrefix("mcp tool:")
            || lowered.hasPrefix("tool: ")
            || lowered == "call_mcp_tool"
    }

    static func isAskUserPermission(_ params: JSONValue) -> Bool {
        let toolCall = params["toolCall"]?.objectValue ?? [:]
        let labels = [toolCall["title"]?.stringValue, toolCall["kind"]?.stringValue]
            + (params["options"]?.arrayValue ?? []).map { $0["name"]?.stringValue }
        if labels.contains(where: { $0 == "AskUserQuestion" || $0?.contains("ide__ask_user") == true }) {
            return true
        }
        let rawInput = toolCall["rawInput"]?.objectValue
        let rawTool = rawInput?["ToolName"]?.stringValue
            ?? rawInput?["toolName"]?.stringValue
            ?? rawInput?["tool_name"]?.stringValue
        if rawTool == "ide__ask_user" || rawTool == "AskUserQuestion" { return true }
        let input = rawInput?["Arguments"]?.objectValue ?? rawInput
        return input?["question"]?.stringValue != nil && input?["options"]?.arrayValue != nil
    }

    // MARK: - Turn end

    func finishTurn(sessionID: String, stopReason: String?) {
        closeOpenBlocks()
        if messageOpen {
            continuation?.yield(.messageEnded(id: nil, usage: nil))
            messageOpen = false
        }
        continuation?.yield(.turnEnded(TurnResult(
            isError: singleJob ? stopReason != "end_turn" : stopReason == "refusal",
            durationMS: Int(Date().timeIntervalSince(startedAt) * 1000),
            usage: nil,
            nativeSessionID: sessionID
        )))
        continuation = nil
    }

    // MARK: - Blocks

    private func openMessage() {
        guard !messageOpen else { return }
        messageOpen = true
        continuation?.yield(.messageStarted(role: .assistant, id: nil))
    }

    private func openTextBlock() {
        openMessage()
        if thinkingBlockOpen {
            continuation?.yield(.blockEnded(.thinking))
            thinkingBlockOpen = false
        }
        guard !textBlockOpen else { return }
        textBlockOpen = true
        continuation?.yield(.blockStarted(.text))
    }

    private func openThinkingBlock() {
        openMessage()
        if textBlockOpen {
            continuation?.yield(.blockEnded(.text))
            textBlockOpen = false
        }
        guard !thinkingBlockOpen else { return }
        thinkingBlockOpen = true
        continuation?.yield(.blockStarted(.thinking))
    }

    private func closeOpenBlocks() {
        if textBlockOpen {
            continuation?.yield(.blockEnded(.text))
            textBlockOpen = false
        }
        if thinkingBlockOpen {
            continuation?.yield(.blockEnded(.thinking))
            thinkingBlockOpen = false
        }
    }
}
#endif
