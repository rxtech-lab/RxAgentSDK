#if os(macOS) || os(Linux)
import Foundation
import RxAgentProcess
import RxAgentCore

/// Translates Codex app-server notifications into ``AgentEvent``.
///
/// RxCode's equivalent re-encoded every Codex notification into a *fake Claude
/// wire frame* so it could reuse Claude's parser — `claudeTextDelta`,
/// `claudeToolStart`, `claudeInputDelta` and friends. Nothing here does that:
/// Codex's own vocabulary maps directly onto the typed event model, which is
/// the entire reason the model is typed.
actor CodexTurnDecoder {
    private let turnID: UUID
    private let continuation: AsyncStream<AgentEvent>.Continuation
    private let permissions: any PermissionResolving
    private var permissionMode: PermissionMode
    private let planMode: Bool
    private let agentThreadID: AgentThreadID?
    private let clientID: AgentClientID
    private let hostManaged: Bool

    private var threadID: String?
    /// Codex's own id for the running turn. `turn/steer` names it as a
    /// precondition, so a steer racing the turn's end is rejected rather than
    /// applied to whatever turn comes next.
    private var nativeTurnID: String?
    private var messageOpen = false
    private var textBlockOpen = false
    private var thinkingBlockOpen = false
    /// A file change can acquire its diff between item/started and item/completed.
    private var pendingEditInputs: [String: [String: JSONValue]] = [:]
    private var finalUsage: UsageInfo?
    private var didFail = false
    private var failureMessage: String?
    private let startedAt = Date()

    /// `turn/start` returns as soon as the turn is *accepted* (its result says
    /// `status: inProgress`), not when it finishes. The real completion signal
    /// is the `turn/completed` / `turn/failed` notification, so the client waits
    /// on this instead of on the request.
    private var turnEndWaiters: [CheckedContinuation<Void, Never>] = []
    private var turnHasEnded = false

    init(
        turnID: UUID,
        continuation: AsyncStream<AgentEvent>.Continuation,
        permissions: any PermissionResolving,
        permissionMode: PermissionMode,
        planMode: Bool = false,
        agentThreadID: AgentThreadID? = nil,
        clientID: AgentClientID,
        hostManaged: Bool = false
    ) {
        self.turnID = turnID
        self.continuation = continuation
        self.permissions = permissions
        self.permissionMode = hostManaged ? .default : permissionMode
        self.planMode = planMode
        self.agentThreadID = agentThreadID
        self.clientID = clientID
        self.hostManaged = hostManaged
    }

    func updatePermissionMode(_ mode: PermissionMode) {
        guard !hostManaged else { return }
        permissionMode = mode
    }

    func recordThreadID(_ id: String) { threadID = id }

    /// Records the turn id from `turn/start`'s result. The `turn/started`
    /// notification carries the same id and may arrive first.
    func recordNativeTurnID(_ id: String?) {
        guard let id, nativeTurnID == nil else { return }
        nativeTurnID = id
    }

    /// Where a steer should go, or `nil` once the turn has ended or before
    /// Codex has reported the turn's id.
    func steerTarget() -> (threadID: String, turnID: String)? {
        guard !turnHasEnded, let threadID, let nativeTurnID else { return nil }
        return (threadID, nativeTurnID)
    }

    static func nativeTurnID(from params: JSONValue) -> String? {
        params["turn"]?["id"]?.stringValue ?? params["turnId"]?.stringValue
    }

    // MARK: - Notifications

    func handleNotification(method: String, params: JSONValue) {
        switch method {
        case "turn/started":
            recordNativeTurnID(Self.nativeTurnID(from: params))

        case "item/agentMessage/delta", "item/agent_message/delta":
            guard let text = Self.firstString(params, ["delta", "text", "content"]) else { return }
            openTextBlock()
            continuation.yield(.textDelta(text))

        case "item/reasoning/textDelta",
             "item/reasoning/summaryTextDelta",
             "item/reasoning/summaryPartAdded":
            guard let text = Self.firstString(params, ["delta", "text", "content", "summary"]),
                  !text.isEmpty else { return }
            openThinkingBlock()
            continuation.yield(.thinkingDelta(text))

        case "item/started", "item/completed":
            guard let item = params["item"] ?? params["itemInfo"] else { return }
            emitTool(item, completed: method == "item/completed")

        case "turn/plan/updated":
            guard let object = params.objectValue,
                  let items = TodoExtractor.parse(codexPlanUpdate: object) else { return }
            continuation.yield(.todos(items))

        case "thread/tokenUsage/updated":
            if let usage = Self.usage(from: params) {
                finalUsage = usage
                continuation.yield(.usage(usage))
            }
            if let window = Self.contextWindow(from: params) {
                continuation.yield(.contextWindow(window))
            }

        case "account/rateLimits/updated":
            if let message = Self.rateLimitSummary(from: params) {
                continuation.yield(.rateLimit(RateLimitInfo(message: message)))
            }

        case "turn/completed":
            if let usage = Self.usage(from: params) { finalUsage = usage }
            let status = params["turn"]?["status"]?.stringValue
            if status != "completed", hostManaged || status != nil {
                didFail = true
                failureMessage = params["turn"]?["error"]?["message"]?.stringValue
            }
            signalTurnEnd()

        case "error" where params["willRetry"]?.boolValue == true:
            // Codex is still running this turn. Signaling completion would close its connection.
            return

        case "turn/failed", "error":
            didFail = true
            failureMessage = Self.firstString(params, ["message", "error"])
                ?? params["error"]?["message"]?.stringValue
                ?? params["turn"]?["error"]?["message"]?.stringValue
            signalTurnEnd()

        default:
            break
        }
    }

    // MARK: - Turn completion

    /// Suspends until `turn/completed` / `turn/failed` arrives, or until
    /// ``signalTurnEnd()`` is called because the child process died — or until
    /// the calling task is cancelled, so a stopped turn unwinds instead of
    /// waiting on a child that is still happily working.
    func waitForTurnEnd() async {
        if turnHasEnded || Task.isCancelled { return }
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if turnHasEnded || Task.isCancelled {
                    continuation.resume()
                } else {
                    turnEndWaiters.append(continuation)
                }
            }
        } onCancel: {
            Task { await self.signalTurnEnd() }
        }
    }

    func signalTurnEnd() {
        guard !turnHasEnded else { return }
        turnHasEnded = true
        for waiter in turnEndWaiters { waiter.resume() }
        turnEndWaiters.removeAll()
    }

    func disconnected() {
        guard !turnHasEnded else { return }
        didFail = true
        failureMessage = "Codex disconnected before completing the turn."
        signalTurnEnd()
    }

    // MARK: - Agent -> client requests

    func handleServerRequest(
        method: String,
        params: JSONValue
    ) async -> Result<JSONValue, JSONRPCConnection.JSONRPCError> {
        // The headless transport can approve a single command or file change.
        // It has no representation for grants, questions or MCP elicitations.
        if hostManaged, method != "item/commandExecution/requestApproval",
           method != "item/fileChange/requestApproval" {
            return .failure(.methodNotFound)
        }
        switch method {
        case "item/commandExecution/requestApproval",
             "item/fileChange/requestApproval",
             "request/approval",
             "execCommandApproval",
             "applyPatchApproval":
            // Belt-and-suspenders: even with approvalPolicy "never", older CLI
            // versions can still escalate. Auto-accept only for Bypass; Auto
            // routes through Codex's `auto_review` reviewer, so anything that
            // still reaches the client goes to the resolver.
            if !planMode && permissionMode == .bypassPermissions {
                return .success(.object(["decision": .string("accept")]))
            }
            let decision = await resolveApproval(method: method, params: params)
            return .success(.object([
                "decision": .string(decision.isAllowed ? "accept" : (hostManaged ? "decline" : "reject")),
            ]))

        case "item/permissions/requestApproval":
            if !planMode && permissionMode == .bypassPermissions {
                return .success(.object([
                    "permissions": params["permissions"] ?? .object([:]),
                    "scope": .string("turn"),
                ]))
            }
            let decision = await resolveApproval(method: method, params: params)
            return .success(.object([
                "permissions": decision.isAllowed ? (params["permissions"] ?? .object([:])) : .object([:]),
                "scope": .string("turn"),
            ]))

        case "mcpServer/elicitation/request":
            let decision = await resolveElicitation(params)
            return .success(.object([
                "action": .string(decision.isAllowed ? "accept" : "decline"),
                "content": decision.isAllowed ? .object([:]) : .null,
                "_meta": .null,
            ]))

        case "userInput/request":
            let request = PermissionRequest(
                id: Self.firstString(params, ["itemId", "callId", "id"]) ?? UUID().uuidString,
                toolName: "AskUserQuestion",
                toolInput: params.objectValue ?? [:],
                mode: permissionMode,
                threadID: agentThreadID,
                clientID: clientID
            )
            continuation.yield(.permissionRequested(request))
            let decision = await permissions.resolve(request)
            applyDecisionModeIfNeeded(decision)
            return .success(.object([
                "decision": .string(decision.isAllowed ? "accept" : "reject"),
            ]))

        case "item/tool/requestUserInput":
            let request = PermissionRequest(
                id: Self.firstString(params, ["itemId", "callId", "id"]) ?? UUID().uuidString,
                toolName: "AskUserQuestion",
                toolInput: params.objectValue ?? [:],
                mode: permissionMode,
                threadID: agentThreadID,
                clientID: clientID
            )
            continuation.yield(.permissionRequested(request))
            let decision = await permissions.resolve(request)
            applyDecisionModeIfNeeded(decision)
            switch decision {
            case .allowWithInput(let updated):
                if let answers = updated["answers"] {
                    return .success(.object(["answers": answers]))
                }
                return .success(updated)
            case .allow, .allowSessionTool, .allowAlwaysCommand, .allowAndSetMode:
                return .success(.object(["answers": .object([:])]))
            case .deny, .denyWithReason:
                return .failure(JSONRPCConnection.JSONRPCError(code: -32000, message: "User declined question."))
            }

        default:
            return .failure(.methodNotFound)
        }
    }

    private func applyDecisionModeIfNeeded(_ decision: PermissionDecision) {
        if case .allowAndSetMode(let newMode) = decision {
            updatePermissionMode(newMode)
        }
    }

    private func resolveApproval(method: String, params: JSONValue) async -> PermissionDecision {
        let command = Self.firstString(params, ["command", "cmd"])
        let toolName: String
        if command != nil || method == "item/commandExecution/requestApproval" || method == "execCommandApproval" {
            toolName = "Bash"
        } else {
            toolName = "Edit"
        }

        var input: [String: JSONValue] = params.objectValue ?? [:]
        if let command { input["command"] = .string(command) }

        let request = PermissionRequest(
            id: Self.firstString(params, ["itemId", "callId", "id"]) ?? UUID().uuidString,
            toolName: toolName,
            toolInput: input,
            mode: permissionMode,
            threadID: agentThreadID,
            clientID: clientID
        )
        continuation.yield(.permissionRequested(request))
        let decision = await permissions.resolve(request)
        applyDecisionModeIfNeeded(decision)
        return decision
    }

    private func resolveElicitation(_ params: JSONValue) async -> PermissionDecision {
        let serverName = Self.firstString(params, ["serverName", "server_name", "server"]) ?? "mcp"
        let requestObj = params["request"] ?? params
        let meta = requestObj["_meta"]
            ?? requestObj["meta"]
            ?? params["_meta"]
            ?? params["meta"]
            ?? .object([:])
        let toolTitle = Self.firstString(meta, ["tool_name", "tool_title", "toolTitle", "tool", "name"])
        let toolName = toolTitle.map { "mcp__\(serverName)__\($0)" } ?? "mcp__\(serverName)"

        var input: [String: JSONValue] = params.objectValue ?? [:]
        if let message = Self.firstString(requestObj, ["message"]) {
            input["message"] = .string(message)
        }
        if let toolParams = meta["tool_params"] ?? meta["toolParams"] {
            input["tool_params"] = toolParams
        }

        let request = PermissionRequest(
            id: Self.firstString(params, ["elicitationId", "elicitation_id", "itemId", "callId", "id"])
                ?? UUID().uuidString,
            toolName: toolName,
            toolInput: input,
            mode: permissionMode,
            threadID: agentThreadID,
            clientID: clientID
        )
        continuation.yield(.permissionRequested(request))
        let decision = await permissions.resolve(request)
        applyDecisionModeIfNeeded(decision)
        return decision
    }

    // MARK: - Turn end

    func finishTurn(threadID: String) {
        closeOpenBlocks()
        if messageOpen {
            continuation.yield(.messageEnded(id: nil, usage: finalUsage))
            messageOpen = false
        }
        if didFail {
            continuation.yield(.failed(.agentReported(failureMessage ?? "The Codex turn failed.")))
            return
        }
        continuation.yield(.turnEnded(TurnResult(
            isError: false,
            durationMS: Int(Date().timeIntervalSince(startedAt) * 1000),
            usage: finalUsage,
            nativeSessionID: threadID
        )))
    }

    // MARK: - Blocks

    private func openMessage() {
        guard !messageOpen else { return }
        messageOpen = true
        continuation.yield(.messageStarted(role: .assistant, id: nil))
    }

    private func openTextBlock() {
        openMessage()
        if thinkingBlockOpen {
            continuation.yield(.blockEnded(.thinking))
            thinkingBlockOpen = false
        }
        guard !textBlockOpen else { return }
        textBlockOpen = true
        continuation.yield(.blockStarted(.text))
    }

    private func openThinkingBlock() {
        openMessage()
        if textBlockOpen {
            continuation.yield(.blockEnded(.text))
            textBlockOpen = false
        }
        guard !thinkingBlockOpen else { return }
        thinkingBlockOpen = true
        continuation.yield(.blockStarted(.thinking))
    }

    private func closeOpenBlocks() {
        if textBlockOpen {
            continuation.yield(.blockEnded(.text))
            textBlockOpen = false
        }
        if thinkingBlockOpen {
            continuation.yield(.blockEnded(.thinking))
            thinkingBlockOpen = false
        }
    }

    // MARK: - Tool items

    private func emitTool(_ item: JSONValue, completed: Bool) {
        guard let name = Self.toolName(from: item), name != "message" else { return }
        let id = Self.firstString(item, ["id", "itemId", "callId"]) ?? UUID().uuidString
        let arguments = item["input"]?.objectValue ?? item["arguments"]?.objectValue
        let changes = item["changes"]?.arrayValue ?? arguments?["changes"]?.arrayValue

        // Some file changes arrive complete, with no preceding start. Open a
        // row in that case, otherwise refine the existing row's arguments.
        if completed, name == "Edit", var original = pendingEditInputs.removeValue(forKey: id) {
            if let changes, !changes.isEmpty, original["changes"] != .array(changes) {
                original["changes"] = .array(changes)
                continuation.yield(.toolCallInput(id: id, input: original))
            }
        } else if !completed || name == "Edit" {
            openMessage()
            closeOpenBlocks()
            var input = arguments
                ?? item.objectValue?.filter { !["output", "result", "aggregatedOutput", "stdout"].contains($0.key) }
                ?? [:]
            if name == "Edit", let changes, !changes.isEmpty { input["changes"] = .array(changes) }
            continuation.yield(.toolCallStarted(id: id, name: name))
            continuation.yield(.toolCallInput(id: id, input: input))
            if !completed, name == "Edit" { pendingEditInputs[id] = input }
        }

        guard completed else { return }
        let status = item["status"]?.stringValue?.lowercased()
        continuation.yield(.toolCallResult(
            id: id,
            content: Self.toolOutput(from: item),
            isError: status == "failed" || status == "declined" || status == "cancelled"
                || (item["exitCode"]?.intValue ?? 0) != 0
                || Self.indicatesError(item["failure"])
                || Self.indicatesError(item["error"]) || item["isError"]?.boolValue == true
        ))
    }

    // MARK: - Parsing

    /// Codex names items by *kind* rather than tool name. Normalizing to the
    /// Claude vocabulary keeps one set of typed renderers in the chat UI.
    static func toolName(from item: JSONValue) -> String? {
        if let mcpName = mcpToolName(from: item) { return mcpName }

        if let type = firstString(item, ["type", "kind"]) {
            let normalized = type.lowercased()
            if normalized.contains("command") { return "Bash" }
            if normalized.contains("file") || normalized.contains("patch") { return "Edit" }
            if normalized.contains("message") { return "message" }
            if normalized.contains("reasoning") { return nil }
            return type
        }
        guard let name = firstString(item, ["name", "toolName"]) else { return nil }
        return name.lowercased().contains("message") ? "message" : name
    }

    private static func mcpToolName(from item: JSONValue) -> String? {
        let type = firstString(item, ["type", "kind"])?.lowercased()
        let looksLikeMCP = type?.contains("mcp") == true
            || item["serverName"] != nil
            || item["server_name"] != nil
            || item["server"] != nil
        guard looksLikeMCP else { return nil }

        // App-server's McpToolCallThreadItem uses `tool`; retain older aliases.
        let tool = firstString(item, ["tool", "toolName", "tool_name", "name"]).flatMap { value -> String? in
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, trimmed.lowercased() != "mcptoolcall" else { return nil }
            return trimmed
        }
        guard let tool else { return nil }
        guard let server = firstString(item, ["serverName", "server_name", "server"]) else {
            return "mcp__\(tool)"
        }
        return "mcp__\(server)__\(tool)"
    }

    static func toolOutput(from item: JSONValue) -> String {
        for key in ["output", "aggregatedOutput", "stdout", "result", "summary", "message"] {
            guard let value = item[key], !value.isNull else { continue }
            return stringify(value)
        }
        for key in ["error", "failure"] {
            if let error = item[key], indicatesError(error) { return stringify(error) }
        }
        return ""
    }

    private static func stringify(_ value: JSONValue) -> String {
        if let text = value.stringValue { return text }
        if let array = value.arrayValue {
            return array.map { $0["text"]?.stringValue ?? stringify($0) }.joined(separator: "\n")
        }
        if let object = value.objectValue {
            for key in ["text", "output", "content", "message"] {
                if let text = object[key]?.stringValue { return text }
            }
        }
        return value.jsonString
    }

    static func indicatesError(_ value: JSONValue?) -> Bool {
        guard let value else { return false }
        switch value {
        case .null: return false
        case .bool(let flag): return flag
        case .string(let text):
            let normalized = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            return !normalized.isEmpty && !["false", "null", "none"].contains(normalized)
        case .number(let number): return number != 0
        case .array(let values): return !values.isEmpty
        case .object(let object): return !object.isEmpty
        }
    }

    static func firstString(_ value: JSONValue, _ keys: [String]) -> String? {
        guard let object = value.objectValue else { return nil }
        for key in keys {
            if let text = object[key]?.stringValue { return text }
        }
        return nil
    }

    /// Codex reports usage as `params.tokenUsage.total.{inputTokens, …}` — the
    /// `total` nesting is easy to miss and silently yields zeros without it.
    static func usage(from params: JSONValue) -> UsageInfo? {
        let container = params["tokenUsage"] ?? params["token_usage"] ?? params["usage"] ?? params
        let source = container["total"] ?? container
        guard let object = source.objectValue else { return nil }

        let input = object["inputTokens"]?.intValue ?? object["input_tokens"]?.intValue
        let output = object["outputTokens"]?.intValue ?? object["output_tokens"]?.intValue
        let cached = object["cachedInputTokens"]?.intValue ?? object["cached_input_tokens"]?.intValue

        guard input != nil || output != nil else { return nil }
        return UsageInfo(
            inputTokens: input ?? 0,
            outputTokens: output ?? 0,
            cacheReadTokens: cached ?? 0
        )
    }

    static func contextWindow(from params: JSONValue) -> ContextWindowInfo? {
        let container = params["tokenUsage"] ?? params["usage"] ?? params
        for candidate in [container, container["total"] ?? .null] {
            guard let object = candidate.objectValue else { continue }
            let used = object["tokensUsed"]?.intValue
                ?? object["totalTokens"]?.intValue
                ?? object["tokens_used"]?.intValue
            let budget = object["tokenBudget"]?.intValue
                ?? object["contextWindow"]?.intValue
                ?? object["token_budget"]?.intValue
            if let used, let budget, budget > 0 {
                return ContextWindowInfo(usedTokens: used, maxTokens: budget)
            }
        }
        return nil
    }

    static func rateLimitSummary(from params: JSONValue) -> String? {
        guard let limits = params["rateLimits"] else { return nil }
        guard let percent = limits["primary"]?["usedPercent"]?.numberValue else { return nil }
        return "Rate limit \(Int(percent))% used."
    }
}
#endif
