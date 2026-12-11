#if os(macOS)
import Foundation
import RxAgentBridge
import RxAgentCore
import RxAgentProcess

/// A live ACP agent process plus the session established on it.
struct ACPSession: Sendable {
    let process: ManagedProcess
    let connection: JSONRPCConnection
    let decoder: ACPUpdateDecoder
    let agentSessionID: String
    /// True when this turn created the session, so context still needs sending.
    let isNew: Bool
    /// The permission mode confirmed live by the agent (if the agent advertises modes).
    let confirmedPermissionMode: PermissionMode?
}

/// Pools one agent process per thread.
///
/// ACP conversations live *inside* the agent process — `session/prompt` sends
/// no history — so the process must outlive a single turn. When a process is
/// no longer alive and a `resumeSessionID` is provided, the runtime prefers
/// `session/resume` (no replay) and falls back to replay-suppressed `session/load`.
actor ACPRuntime {
    private struct Entry {
        let process: ManagedProcess
        let connection: JSONRPCConnection
        let decoder: ACPUpdateDecoder
        let agentSessionID: String
        var supportsHTTPMCP: Bool
        var modelSelection: ACPModelSelection?
        let defaultModel: String?
        var activeModel: String?
        var reasoningSelection: ACPReasoningSelection?
        let defaultReasoning: String?
        var activeReasoning: String?
        var modeSelection: ACPModeSelection?
        var confirmedMode: PermissionMode?
        var needsModeReapply: Bool = false
    }

    private var entries: [AgentThreadID: Entry] = [:]
    private var turnThreads: [UUID: AgentThreadID] = [:]
    private var lastDiscoveredReasoningLevels: [AgentReasoningOption] = []

    func discoveredReasoningLevels() -> [AgentReasoningOption] {
        lastDiscoveredReasoningLevels
    }

    // MARK: - Session acquisition

    func session(
        for request: AgentSendRequest,
        client: ACPClient,
        continuation: AsyncStream<AgentEvent>.Continuation
    ) async throws -> ACPSession {
        turnThreads[request.turnID] = request.threadID

        // Reuse the pooled process when it's still alive.
        if var existing = entries[request.threadID], await existing.process.isRunning {
            try await applyModel(request.model, to: &existing)
            try await applyReasoning(request.effort, to: &existing)
            try await applyPermissionMode(
                request.permissionMode,
                planMode: request.planMode,
                forceReapply: existing.needsModeReapply,
                to: &existing
            )
            existing.needsModeReapply = false
            entries[request.threadID] = existing
            return ACPSession(
                process: existing.process,
                connection: existing.connection,
                decoder: existing.decoder,
                agentSessionID: existing.agentSessionID,
                isNew: false,
                confirmedPermissionMode: existing.confirmedMode
            )
        }
        entries.removeValue(forKey: request.threadID)

        let (executable, baseArguments) = client.resolvedLaunch()
        var overrides = client.environmentOverrides
        if let variable = client.modelEnvVar, let model = request.model {
            overrides[variable] = model
        }
        if let variable = client.effortEnvVar, let effort = request.effort {
            overrides[variable] = effort
        }
        let environment = await ShellEnvironment.shared.environment(overrides: overrides)

        let process = try ManagedProcess.launch(
            executable: executable,
            arguments: baseArguments,
            environment: environment,
            workingDirectory: request.workingDirectory.path
        )

        let decoder = ACPUpdateDecoder(clientID: client.id)
        let connection = JSONRPCConnection(process: process)
        await connection.start(
            onRequest: { method, params in
                await decoder.handleServerRequest(method: method, params: params)
            },
            onNotification: { method, params in
                await decoder.handleNotification(method: method, params: params)
            }
        )

        // 1. initialize — only advertise filesystem callbacks when enabled for this client.
        let initResult: JSONValue
        do {
            initResult = try await connection.request("initialize", params: .object([
                "protocolVersion": .number(1),
                "clientCapabilities": .object([
                    "fs": .object([
                        "readTextFile": .bool(client.readTextFileCapability),
                        "writeTextFile": .bool(client.writeTextFileCapability),
                    ]),
                ]),
            ]))
        } catch {
            let stderr = await process.collectedStderr()
            await connection.close()
            await process.terminate()
            throw stderr.isEmpty
                ? AgentError.protocolViolation("initialize failed: \(error)")
                : AgentError.processExited(code: -1, stderr: stderr)
        }

        let supportsHTTP = Self.supports(transport: "http", in: initResult)
        let supportsSSE = Self.supports(transport: "sse", in: initResult)
        let supportsResume = Self.supportsSessionResume(in: initResult)
        let supportsLoad = Self.supportsSessionLoad(in: initResult)

        do {
            let mcpServers = MCPConfigRenderer.acpServers(
                servers: request.mcpServers,
                toolServer: request.toolServer,
                supportsHTTP: supportsHTTP,
                supportsSSE: supportsSSE
            )

            let sessionResult: JSONValue
            let agentSessionID: String
            let isNewSession: Bool

            if let resumeID = request.resumeSessionID, !resumeID.isEmpty {
                if supportsResume {
                    sessionResult = try await connection.request("session/resume", params: .object([
                        "sessionId": .string(resumeID),
                        "cwd": .string(request.workingDirectory.path),
                        "mcpServers": .array(mcpServers),
                    ]))
                    agentSessionID = sessionResult["sessionId"]?.stringValue ?? resumeID
                    isNewSession = false
                } else if supportsLoad {
                    // Suppress historical update replay during session/load so restored turns never duplicate.
                    await decoder.setAcceptingUpdates(false)
                    defer {
                        Task { await decoder.setAcceptingUpdates(true) }
                    }
                    sessionResult = try await connection.request("session/load", params: .object([
                        "sessionId": .string(resumeID),
                        "cwd": .string(request.workingDirectory.path),
                        "mcpServers": .array(mcpServers),
                    ]))
                    await decoder.setAcceptingUpdates(true)
                    agentSessionID = sessionResult["sessionId"]?.stringValue ?? resumeID
                    isNewSession = false
                } else {
                    throw AgentError.protocolViolation(
                        "Cannot restore session '\(resumeID)': the ACP client does not advertise session/resume or session/load."
                    )
                }
            } else {
                sessionResult = try await connection.request("session/new", params: .object([
                    "cwd": .string(request.workingDirectory.path),
                    "mcpServers": .array(mcpServers),
                ]))
                guard let createdID = sessionResult["sessionId"]?.stringValue else {
                    throw AgentError.protocolViolation("session/new returned no sessionId")
                }
                agentSessionID = createdID
                isNewSession = true
            }

            if let models = Self.modelOptions(from: sessionResult), !models.isEmpty {
                continuation.yield(.modelsDiscovered(models))
            }

            let modelSelection = ACPModelSelection.parse(sessionResult)
            let reasoningSelection = ACPReasoningSelection.parse(sessionResult)
            if let options = reasoningSelection?.options, !options.isEmpty {
                lastDiscoveredReasoningLevels = options
            }
            let modeSelection = ACPModeSelection.parse(sessionResult)

            var entry = Entry(
                process: process,
                connection: connection,
                decoder: decoder,
                agentSessionID: agentSessionID,
                supportsHTTPMCP: supportsHTTP,
                modelSelection: modelSelection,
                defaultModel: modelSelection?.currentModel,
                activeModel: modelSelection?.currentModel ?? (client.modelEnvVar == nil ? nil : request.model),
                reasoningSelection: reasoningSelection,
                defaultReasoning: reasoningSelection?.currentValue,
                activeReasoning: reasoningSelection?.currentValue ?? (client.effortEnvVar == nil ? nil : request.effort),
                modeSelection: modeSelection,
                confirmedMode: modeSelection?.currentPermissionMode,
                needsModeReapply: false
            )

            try await applyModel(request.model, to: &entry)
            try await applyReasoning(request.effort, to: &entry)
            // Always verify and reapply permission policy after session creation or restore
            // (official Antigravity CLI resets mode back to `default` on `session/resume`).
            try await applyPermissionMode(
                request.permissionMode,
                planMode: request.planMode,
                forceReapply: !isNewSession,
                to: &entry
            )

            entries[request.threadID] = entry

            return ACPSession(
                process: process,
                connection: connection,
                decoder: decoder,
                agentSessionID: agentSessionID,
                isNew: isNewSession,
                confirmedPermissionMode: entry.confirmedMode
            )
        } catch {
            await connection.close()
            await process.terminate()
            throw error
        }
    }

    private func applyModel(_ requested: String?, to entry: inout Entry) async throws {
        let explicit = requested.flatMap { $0.isEmpty ? nil : $0 }
        let target = explicit ?? entry.defaultModel
        guard target != entry.activeModel else { return }
        guard let target, let selection = entry.modelSelection else {
            throw AgentError.protocolViolation("This ACP client did not advertise support for changing models.")
        }
        guard selection.options.contains(where: { $0.id == target }) else {
            throw AgentError.protocolViolation("The ACP client does not offer model '\(target)'. Refresh its model list.")
        }
        var params: [String: JSONValue] = ["sessionId": .string(entry.agentSessionID)]
        let method: String
        if let configID = selection.configID {
            method = "session/set_config_option"
            params["configId"] = .string(configID)
            params["value"] = .string(target)
        } else {
            method = "session/set_model"
            params["modelId"] = .string(target)
        }
        let result = try await entry.connection.request(method, params: .object(params))
        if let updated = ACPModelSelection.parse(result) {
            guard updated.currentModel == nil || updated.currentModel == target else {
                throw AgentError.protocolViolation("The ACP client did not accept model '\(target)'.")
            }
            entry.modelSelection = updated
        }
        entry.activeModel = target
    }

    private func applyReasoning(_ requested: String?, to entry: inout Entry) async throws {
        guard let selection = entry.reasoningSelection else { return }
        let explicit = requested.flatMap { $0.isEmpty ? nil : $0 }
        let target = explicit ?? entry.defaultReasoning
        guard let target, target != entry.activeReasoning else { return }
        guard selection.options.contains(where: { $0.id == target }) else {
            throw AgentError.protocolViolation("The ACP client does not offer reasoning level '\(target)'.")
        }
        let result = try await entry.connection.request("session/set_config_option", params: .object([
            "sessionId": .string(entry.agentSessionID),
            "configId": .string(selection.configID),
            "value": .string(target),
        ]))
        if let updated = ACPReasoningSelection.parse(result) {
            guard updated.currentValue == nil || updated.currentValue == target else {
                throw AgentError.protocolViolation("The ACP client did not accept reasoning level '\(target)'.")
            }
            entry.reasoningSelection = updated
            lastDiscoveredReasoningLevels = updated.options
        }
        entry.activeReasoning = target
    }

    private func applyPermissionMode(
        _ requested: PermissionMode,
        planMode: Bool,
        forceReapply: Bool,
        to entry: inout Entry
    ) async throws {
        guard let selection = entry.modeSelection else { return }
        let effectiveTarget: PermissionMode = planMode ? .plan : requested
        guard let targetModeID = selection.modeID(for: effectiveTarget) else {
            // If Manual (.default) is required and cannot be mapped, fail closed.
            if effectiveTarget == .default {
                throw AgentError.protocolViolation("The ACP client does not expose a manual approval mode.")
            }
            return
        }
        if !forceReapply, selection.currentModeID == targetModeID {
            entry.confirmedMode = effectiveTarget
            return
        }

        let method: String
        var params: [String: JSONValue] = ["sessionId": .string(entry.agentSessionID)]
        if let configID = selection.configID {
            method = "session/set_config_option"
            params["configId"] = .string(configID)
            params["value"] = .string(targetModeID)
        } else {
            method = "session/set_mode"
            params["modeId"] = .string(targetModeID)
        }

        do {
            let result = try await entry.connection.request(method, params: .object(params))
            if let updated = ACPModeSelection.parse(result) {
                guard updated.currentModeID == nil || updated.currentModeID == targetModeID else {
                    throw AgentError.protocolViolation(
                        "The ACP client did not confirm mode '\(targetModeID)' (remains '\(updated.currentModeID ?? "unknown")')."
                    )
                }
                entry.modeSelection = updated
            } else {
                entry.modeSelection = selection.withCurrentModeID(targetModeID)
            }
            entry.confirmedMode = effectiveTarget
        } catch {
            if effectiveTarget == .default {
                throw AgentError.protocolViolation(
                    "Could not confirm Manual approval mode before sending: \(error.localizedDescription)"
                )
            }
            throw error
        }
    }

    // MARK: - Lifecycle

    func cancel(turnID: UUID) async {
        guard let threadID = turnThreads.removeValue(forKey: turnID),
              var entry = entries[threadID]
        else { return }
        // Require mode re-verification before the next turn after Stop.
        entry.needsModeReapply = true
        entries[threadID] = entry
        // Cancel the turn but keep the process — the conversation lives in it.
        try? await entry.connection.notify("session/cancel", params: .object([
            "sessionId": .string(entry.agentSessionID),
        ]))
    }

    func end(threadID: AgentThreadID) async {
        guard let entry = entries.removeValue(forKey: threadID) else { return }
        await entry.connection.close()
        await entry.process.terminate()
    }

    func endAll() async {
        for threadID in entries.keys { await end(threadID: threadID) }
    }

    // MARK: - Capability parsing

    /// Only offer a transport the agent said it supports; stdio is universal
    /// and always allowed.
    static func supports(transport: String, in initResult: JSONValue) -> Bool {
        let caps = initResult["agentCapabilities"]
        return caps?["mcpCapabilities"]?[transport]?.boolValue
            ?? caps?["mcp_capabilities"]?[transport]?.boolValue
            ?? false
    }

    static func supportsSessionResume(in initResult: JSONValue) -> Bool {
        let caps = initResult["agentCapabilities"]
        if caps?["sessionCapabilities"]?["resume"] != nil { return true }
        if caps?["session_capabilities"]?["resume"] != nil { return true }
        return false
    }

    static func supportsSessionLoad(in initResult: JSONValue) -> Bool {
        let caps = initResult["agentCapabilities"]
        if caps?["loadSession"]?.boolValue == true { return true }
        if caps?["load_session"]?.boolValue == true { return true }
        if caps?["sessionCapabilities"]?["load"] != nil { return true }
        if caps?["session_capabilities"]?["load"] != nil { return true }
        return false
    }

    static func modelOptions(from result: JSONValue) -> [AgentModelOption]? {
        ACPModelSelection.parse(result)?.options
    }
}

/// ACP's current config-option selector and the older models selector.
struct ACPModelSelection: Sendable {
    let configID: String?
    let currentModel: String?
    let options: [AgentModelOption]

    static func parse(_ result: JSONValue) -> Self? {
        for config in result["configOptions"]?.arrayValue ?? [] {
            guard config["category"]?.stringValue == "model",
                  config["type"]?.stringValue == "select",
                  let id = config["id"]?.stringValue else { continue }
            let options = (config["options"]?.arrayValue ?? []).flatMap { entry in
                (entry["options"]?.arrayValue ?? [entry]).compactMap { value -> AgentModelOption? in
                    guard let id = value["value"]?.stringValue, !id.isEmpty else { return nil }
                    return AgentModelOption(id: id, displayName: value["name"]?.stringValue ?? id,
                        modelDescription: value["description"]?.stringValue)
                }
            }
            return Self(configID: id, currentModel: config["currentValue"]?.stringValue, options: unique(options))
        }
        guard let models = result["models"], let available = models["availableModels"]?.arrayValue else { return nil }
        let options = available.compactMap { value -> AgentModelOption? in
            guard let id = value["modelId"]?.stringValue, !id.isEmpty else { return nil }
            return AgentModelOption(id: id, displayName: value["name"]?.stringValue ?? id,
                modelDescription: value["description"]?.stringValue)
        }
        return Self(configID: nil, currentModel: models["currentModelId"]?.stringValue, options: unique(options))
    }

    private static func unique(_ options: [AgentModelOption]) -> [AgentModelOption] {
        var seen = Set<String>()
        return options.filter { seen.insert($0.id).inserted }
    }
}

/// ACP config-option selector for thinking/reasoning level (`thought_level`, etc.).
struct ACPReasoningSelection: Sendable {
    let configID: String
    let currentValue: String?
    let options: [AgentReasoningOption]

    private static let supportedCategories: Set<String> = [
        "thought_level", "thinking_level", "reasoning_effort", "reasoning", "effort",
    ]

    static func parse(_ result: JSONValue) -> Self? {
        for config in result["configOptions"]?.arrayValue ?? [] {
            guard config["type"]?.stringValue == "select",
                  let id = config["id"]?.stringValue else { continue }
            let category = config["category"]?.stringValue?.lowercased() ?? ""
            let lowerID = id.lowercased()
            guard supportedCategories.contains(category) || supportedCategories.contains(lowerID) else { continue }
            let options = (config["options"]?.arrayValue ?? []).flatMap { entry in
                (entry["options"]?.arrayValue ?? [entry]).compactMap { value -> AgentReasoningOption? in
                    guard let optionID = value["value"]?.stringValue, !optionID.isEmpty else { return nil }
                    return AgentReasoningOption(
                        id: optionID,
                        displayName: value["name"]?.stringValue ?? optionID.capitalized
                    )
                }
            }
            guard !options.isEmpty else { continue }
            var seen = Set<String>()
            let uniqueOptions = options.filter { seen.insert($0.id).inserted }
            return Self(configID: id, currentValue: config["currentValue"]?.stringValue, options: uniqueOptions)
        }
        return nil
    }
}

/// ACP mode selector from `configOptions` (category == "mode") or legacy `modes`.
struct ACPModeSelection: Sendable, Equatable {
    struct Option: Sendable, Equatable {
        let id: String
        let name: String
        let description: String?
    }

    let configID: String?
    let currentModeID: String?
    let options: [Option]

    static func parse(_ result: JSONValue) -> Self? {
        for config in result["configOptions"]?.arrayValue ?? [] {
            guard config["category"]?.stringValue == "mode" || config["id"]?.stringValue == "mode",
                  config["type"]?.stringValue == "select",
                  let id = config["id"]?.stringValue else { continue }
            let options = (config["options"]?.arrayValue ?? []).flatMap { entry in
                (entry["options"]?.arrayValue ?? [entry]).compactMap { value -> Option? in
                    guard let optID = value["value"]?.stringValue, !optID.isEmpty else { return nil }
                    return Option(
                        id: optID,
                        name: value["name"]?.stringValue ?? optID,
                        description: value["description"]?.stringValue
                    )
                }
            }
            guard !options.isEmpty else { continue }
            return Self(configID: id, currentModeID: config["currentValue"]?.stringValue, options: options)
        }

        if let modes = result["modes"], let available = modes["availableModes"]?.arrayValue {
            let options = available.compactMap { value -> Option? in
                guard let optID = value["id"]?.stringValue, !optID.isEmpty else { return nil }
                return Option(
                    id: optID,
                    name: value["name"]?.stringValue ?? optID,
                    description: value["description"]?.stringValue
                )
            }
            guard !options.isEmpty else { return nil }
            return Self(configID: nil, currentModeID: modes["currentModeId"]?.stringValue, options: options)
        }

        return nil
    }

    func withCurrentModeID(_ id: String) -> Self {
        Self(configID: configID, currentModeID: id, options: options)
    }

    var currentPermissionMode: PermissionMode? {
        guard let currentModeID else { return nil }
        return Self.permissionMode(for: currentModeID)
    }

    func modeID(for permissionMode: PermissionMode) -> String? {
        switch permissionMode {
        case .default:
            return matchFirst(["default", "ask", "manual", "code", "agent"])
        case .acceptEdits:
            return matchFirst(["accept-edits", "accept_edits", "auto_edit", "auto-edit", "acceptedits"])
        case .plan:
            return matchFirst(["plan", "architect", "readonly", "read-only"])
        case .auto:
            return matchFirst(["auto"])
        case .bypassPermissions:
            return matchFirst(["yolo", "bypasspermissions", "bypass", "bypass-permissions", "bypass_permissions", "dontask", "dont-ask", "auto-approve", "auto_approve", "full-access", "full_access", "allow-all", "allow_all"])
        }
    }

    static func permissionMode(for modeID: String) -> PermissionMode? {
        let lower = modeID.lowercased()
        switch lower {
        case "default", "ask", "manual", "code", "agent":
            return .default
        case "accept-edits", "accept_edits", "auto_edit", "auto-edit", "acceptedits":
            return .acceptEdits
        case "plan", "architect", "readonly", "read-only":
            return .plan
        case "auto":
            return .auto
        case "yolo", "bypasspermissions", "bypass", "bypass-permissions", "bypass_permissions", "dontask", "dont-ask", "auto-approve", "auto_approve", "full-access", "full_access", "allow-all", "allow_all":
            return .bypassPermissions
        default:
            return nil
        }
    }

    private func matchFirst(_ candidates: [String]) -> String? {
        let byLower = Dictionary(uniqueKeysWithValues: options.map { ($0.id.lowercased(), $0.id) })
        for candidate in candidates {
            if let exact = byLower[candidate] {
                return exact
            }
        }
        return nil
    }
}
#endif
