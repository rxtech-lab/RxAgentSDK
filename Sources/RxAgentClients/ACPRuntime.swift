#if os(macOS) || os(Linux)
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
}

/// Pools one agent process per thread.
///
/// ACP conversations live *inside* the agent process — `session/prompt` sends
/// no history — so the process must outlive a single turn. Everything else in
/// this SDK spawns per turn; this is the deliberate exception.
actor ACPRuntime {
    private struct ContextKey: Equatable {
        let clientID: AgentClientID
        let sessionScope: String?
        let workingDirectory: String
        let launch: ACPClient.Launch
        let authMethodID: String?
        let environment: [String: String]
    }

    private struct Entry {
        let process: ManagedProcess
        let connection: JSONRPCConnection
        let decoder: ACPUpdateDecoder
        let agentSessionID: String
        let context: ContextKey
        let steering: ACPSteering?
        var supportsHTTPMCP: Bool
        var modelSelection: ACPModelSelection?
        let defaultModel: String?
        var activeModel: String?
        var modeSelection: ACPModeSelection?
        var reasoning: ACPReasoningSelection?
        var reasoningDefaults: [String: String] = [:]
        let clientDisplayName: String
    }

    private var entries: [AgentThreadID: Entry] = [:]
    private var turnThreads: [UUID: AgentThreadID] = [:]
    /// Turns cancelled before their session finished starting. Prevents delayed
    /// `session/prompt` submission after startup cancellation.
    private var prompting = Set<UUID>()
    private var pendingSteers: [UUID: Task<JSONValue?, Never>] = [:]
    private var cancelledTurns: Set<UUID> = []
    private var jobs: Set<AgentThreadID> = []

    func beginJob(threadID: AgentThreadID) -> Bool {
        guard entries[threadID] == nil, !turnThreads.values.contains(threadID) else { return false }
        return jobs.insert(threadID).inserted
    }

    func finishJob(threadID: AgentThreadID, turnID: UUID) async {
        await end(threadID: threadID)
        turnThreads.removeValue(forKey: turnID)
        cancelledTurns.remove(turnID)
        jobs.remove(threadID)
    }

    // MARK: - Session acquisition

    func session(
        for request: AgentSendRequest,
        client: ACPClient,
        continuation: AsyncStream<AgentEvent>.Continuation,
        applyMode: Bool = true
    ) async throws -> ACPSession {
        let singleJob = client.sessionPolicy.isSingleJob
        if !singleJob, jobs.contains(request.threadID) {
            throw AgentError.protocolViolation("An ACP job is already active on this thread.")
        }
        if cancelledTurns.remove(request.turnID) != nil || Task.isCancelled {
            throw CancellationError()
        }
        turnThreads[request.turnID] = request.threadID
        let context = ContextKey(
            clientID: client.id,
            sessionScope: client.sessionScope,
            workingDirectory: request.workingDirectory.standardizedFileURL.path,
            launch: client.launch,
            authMethodID: client.authenticationMethodID,
            environment: client.environmentOverrides
        )
        // A managed job may request the provider's own Auto review. Escalations
        // still require a decision from the host, including on resumed sessions.
        let requested: PermissionMode = request.planMode ? .plan : request.permissionMode
        let effectiveMode: PermissionMode = singleJob && requested != .auto ? .default : requested

        // Reuse the pooled process only when it's still alive AND belongs to
        // the same account scope, client configuration, and working directory.
        if var existing = entries[request.threadID] {
            let matchesContext = existing.context == context
            let matchesResume = request.resumeSessionID == nil || existing.agentSessionID == request.resumeSessionID
            if matchesContext, matchesResume, await existing.process.isRunning {
                if let update = await existing.decoder.takeConfigUpdate() {
                    existing.reasoning = ACPReasoningSelection.parse(update)
                    if let updatedMode = ACPModeSelection.parse(update) {
                        existing.modeSelection = updatedMode
                    }
                }
                if let modeID = await existing.decoder.takeModeUpdate() {
                    existing.modeSelection?.currentModeId = modeID
                }
                try await applyModel(request.model, to: &existing)
                if applyMode {
                    try await applyPermissionMode(effectiveMode, to: &existing, forceReapply: false)
                }
                await applyReasoning(request.effort, to: &existing)
                if cancelledTurns.remove(request.turnID) != nil || Task.isCancelled {
                    throw CancellationError()
                }
                entries[request.threadID] = existing
                return ACPSession(
                    process: existing.process,
                    connection: existing.connection,
                    decoder: existing.decoder,
                    agentSessionID: existing.agentSessionID,
                    isNew: false
                )
            }
            await end(threadID: request.threadID)
        }

        let (executable, baseArguments) = client.resolvedLaunch()
        var overrides = [String: String]()
        if let variable = client.modelEnvVar, let model = request.model {
            overrides[variable] = model
        }
        if let variable = client.effortEnvVar, let effort = request.effort {
            overrides[variable] = effort
        }
        let environment = await client.launchEnvironment(extra: overrides)

        try Task.checkCancellation()
        let process = try (client.processLauncher ?? .standard).launch(
            executable: executable,
            arguments: baseArguments,
            environment: environment,
            workingDirectory: request.workingDirectory.path
        )

        let decoder = ACPUpdateDecoder(clientID: client.id, singleJob: singleJob)
        let connection = JSONRPCConnection(process: process)
        await connection.start(
            onRequest: { method, params in
                await decoder.handleServerRequest(method: method, params: params)
            },
            onNotification: { method, params in
                await decoder.handleNotification(method: method, params: params)
            }
        )

        // 1. initialize — advertise the filesystem capability so the agent can
        //    ask us to read and write files on its behalf.
        let initResult: JSONValue
        do {
            let clientCapabilities: JSONValue = singleJob ? .object([:]) : .object([
                "fs": .object([
                    "readTextFile": .bool(client.readTextFileCapability),
                    "writeTextFile": .bool(client.writeTextFileCapability),
                ]),
            ])
            initResult = try await connection.request("initialize", params: .object([
                "protocolVersion": .number(1),
                "clientCapabilities": clientCapabilities,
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
        let capabilities = initResult["agentCapabilities"]
        let restoreMethod: String? = if singleJob {
            "session/load"
        } else if capabilities?["sessionCapabilities"]?["resume"]?.objectValue != nil {
            "session/resume"
        } else if capabilities?["loadSession"]?.boolValue == true {
            "session/load"
        } else {
            nil
        }

        do {
            // Restore an existing session when supported, or create a new session.
            let mcpServers: [JSONValue]
            switch client.sessionPolicy {
            case .pooled:
                mcpServers = MCPConfigRenderer.acpServers(
                    servers: request.mcpServers,
                    toolServer: request.toolServer,
                    supportsHTTP: supportsHTTP,
                    supportsSSE: supportsSSE
                )
            case .singleJob(let servers):
                for server in servers {
                    guard let type = server["type"]?.stringValue, type != "stdio",
                          !Self.supports(transport: type, in: initResult) else { continue }
                    let name = server["name"]?.stringValue ?? "this server"
                    throw AgentError.protocolViolation(
                        "\(client.displayName) does not support \(type.uppercased()) MCP. Disable \(name) or choose a compatible client."
                    )
                }
                mcpServers = servers
                if let method = client.authenticationMethodID {
                    try await connection.request("authenticate", params: .object(["methodId": .string(method)]))
                }
                if request.resumeSessionID?.isEmpty == true {
                    throw AgentError.protocolViolation("Cannot load an empty ACP session ID.")
                }
            }
            var loadedExisting = false
            let newResult: JSONValue
            let agentSessionID: String

            if let resumeID = request.resumeSessionID, !resumeID.isEmpty, let restoreMethod {
                let restoreParams = JSONValue.object([
                    "sessionId": .string(resumeID),
                    "cwd": .string(request.workingDirectory.path),
                    "mcpServers": .array(mcpServers),
                ])
                do {
                    do {
                        newResult = try await connection.request(restoreMethod, params: restoreParams)
                    } catch let error as JSONRPCConnection.JSONRPCError where !singleJob && error.code == -32000 {
                        guard let method = client.authenticationMethodID,
                              ACPAuthMethod.parse(initializeResult: initResult).contains(where: {
                                  $0.id == method && $0.kind == .agent
                              })
                        else { throw AgentError.agentReported("Sign in to \(client.displayName) before starting a chat.") }
                        try await connection.request("authenticate", params: .object(["methodId": .string(method)]))
                        newResult = try await connection.request(restoreMethod, params: restoreParams)
                    }
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    throw AgentError.acpSessionRestoreFailed(sessionID: resumeID, message: String(describing: error))
                }
                agentSessionID = newResult["sessionId"]?.stringValue ?? resumeID
                guard !singleJob || agentSessionID == resumeID else {
                    throw AgentError.acpSessionRestoreFailed(
                        sessionID: resumeID, message: "The ACP client restored a different session."
                    )
                }
                loadedExisting = true
            } else {
                let params = JSONValue.object([
                    "cwd": .string(request.workingDirectory.path),
                    "mcpServers": .array(mcpServers),
                ])
                do {
                    newResult = try await connection.request("session/new", params: params)
                } catch let error as JSONRPCConnection.JSONRPCError where !singleJob && error.code == -32000 {
                    // Some agents require authentication on each new process.
                    // Retry once, only for an explicitly chosen, still-advertised
                    // agent flow. Terminal and environment methods stay interactive.
                    guard let method = client.authenticationMethodID,
                          ACPAuthMethod.parse(initializeResult: initResult).contains(where: {
                              $0.id == method && $0.kind == .agent
                          })
                    else { throw AgentError.agentReported("Sign in to \(client.displayName) before starting a chat.") }
                    try await connection.request("authenticate", params: .object(["methodId": .string(method)]))
                    newResult = try await connection.request("session/new", params: params)
                }
                guard let id = newResult["sessionId"]?.stringValue, !id.isEmpty else {
                    await connection.close()
                    await process.terminate()
                    throw AgentError.protocolViolation("session/new returned no sessionId")
                }
                agentSessionID = id
            }

            if let models = Self.modelOptions(from: newResult), !models.isEmpty {
                continuation.yield(.modelsDiscovered(models))
            }

            let selection = ACPModelSelection.parse(newResult, singleJob: singleJob)
            var entry = Entry(
                process: process,
                connection: connection,
                decoder: decoder,
                agentSessionID: agentSessionID,
                context: context,
                steering: ACPSteering(initResult, client: client.id),
                supportsHTTPMCP: supportsHTTP,
                modelSelection: selection,
                defaultModel: selection?.currentModel,
                activeModel: selection?.currentModel ?? (client.modelEnvVar == nil ? nil : request.model),
                modeSelection: ACPModeSelection.parse(newResult),
                reasoning: ACPReasoningSelection.parse(newResult),
                clientDisplayName: client.displayName
            )
            try await applyModel(request.model, to: &entry, singleJob: singleJob)
            if applyMode {
                try await applyPermissionMode(effectiveMode, to: &entry, forceReapply: loadedExisting)
                // An ACP session may start in a permissive mode without offering Ask.
                // Never start a managed prompt under a mode the host did not authorize.
                if singleJob, let modes = entry.modeSelection, let active = modes.currentModeId,
                   active == modes.bypassModeId || active == modes.acceptEditsModeId
                    || (active == modes.autoModeId && effectiveMode != .auto) {
                    throw AgentError.acpManualModeSwitchFailed(
                        previousModeID: active,
                        message: "Cannot confirm the requested approval mode on \(entry.clientDisplayName)."
                    )
                }
            }
            await applyReasoning(request.effort, to: &entry)
            if cancelledTurns.remove(request.turnID) != nil || Task.isCancelled {
                throw CancellationError()
            }
            entries[request.threadID] = entry

            return ACPSession(
                process: process,
                connection: connection,
                decoder: decoder,
                agentSessionID: agentSessionID,
                isNew: !loadedExisting
            )
        } catch {
            await connection.close()
            await process.terminate()
            throw error
        }
    }

    private func applyModel(_ requested: String?, to entry: inout Entry, singleJob: Bool = false) async throws {
        let explicit = requested.flatMap { $0.isEmpty ? nil : $0 }
        let target = singleJob ? explicit : explicit ?? entry.defaultModel
        guard singleJob ? target != nil : target != entry.activeModel else { return }
        let selection = entry.modelSelection
        guard let target, singleJob || selection != nil else {
            throw AgentError.protocolViolation("This ACP client did not advertise support for changing models.")
        }
        let advertised = selection?.options.contains(where: { $0.id == target }) == true
        guard singleJob || advertised else {
            throw AgentError.protocolViolation("The ACP client does not offer model '\(target)'. Refresh its model list.")
        }
        var params: [String: JSONValue] = ["sessionId": .string(entry.agentSessionID)]
        let method: String
        // Antigravity exposes effort variants in its native list but only base
        // model IDs in the config selector. Variants use the legacy method.
        if let configID = selection?.configID, entry.context.clientID != .antigravity || advertised {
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
        let update = await entry.decoder.takeConfigUpdate()
        if result["configOptions"]?.arrayValue != nil {
            entry.reasoning = ACPReasoningSelection.parse(result)
            if let updatedMode = ACPModeSelection.parse(result) {
                entry.modeSelection = updatedMode
            }
        } else if let update {
            entry.reasoning = ACPReasoningSelection.parse(update)
            if let updatedMode = ACPModeSelection.parse(update) {
                entry.modeSelection = updatedMode
            }
        }
    }

    private func applyPermissionMode(
        _ requested: PermissionMode,
        to entry: inout Entry,
        forceReapply: Bool
    ) async throws {
        guard let selector = entry.modeSelection,
              let target = selector.targetModeId(for: requested)
        else { return }

        if !forceReapply, selector.currentModeId == target { return }

        let previousModeId = selector.currentModeId
        let method: String
        var params: [String: JSONValue] = ["sessionId": .string(entry.agentSessionID)]
        switch selector.transport {
        case .sessionMode:
            method = "session/set_mode"
            params["modeId"] = .string(target)
        case .configOption(let configID):
            method = "session/set_config_option"
            params["configId"] = .string(configID)
            params["value"] = .string(target)
        }

        do {
            let result = try await entry.connection.request(method, params: .object(params))
            if result["configOptions"]?.arrayValue != nil {
                entry.reasoning = ACPReasoningSelection.parse(result)
            }
            let updatedSelector = ACPModeSelection.parse(result)
            let reportedId = updatedSelector?.currentModeId
                ?? result["currentModeId"]?.stringValue
                ?? result["modeId"]?.stringValue
            if let reportedId, reportedId != target {
                if let updatedSelector {
                    entry.modeSelection = updatedSelector
                } else {
                    entry.modeSelection?.currentModeId = reportedId
                }
                if requested == .default {
                    throw AgentError.acpManualModeSwitchFailed(
                        previousModeID: reportedId,
                        message: "\(entry.clientDisplayName) remained in \(reportedId) mode instead of switching to \(target)."
                    )
                }
                return
            }
            if var updatedSelector {
                if updatedSelector.currentModeId == nil { updatedSelector.currentModeId = target }
                entry.modeSelection = updatedSelector
            } else {
                entry.modeSelection?.currentModeId = reportedId ?? target
            }
        } catch let error as AgentError {
            throw error
        } catch {
            entry.modeSelection?.currentModeId = previousModeId
            // Never silently run in a more permissive mode when the user asked
            // for manual approval and the agent wasn't already on baseline.
            if requested == .default, previousModeId != target {
                throw AgentError.acpManualModeSwitchFailed(
                    previousModeID: previousModeId,
                    message: "Could not confirm manual approval mode on \(entry.clientDisplayName): \(error)"
                )
            }
        }
    }

    func updatePermissionMode(turnID: UUID, mode: PermissionMode) async {
        guard let threadID = turnThreads[turnID] else { return }
        await updatePermissionMode(threadID: threadID, mode: mode)
    }

    func updatePermissionMode(threadID: AgentThreadID, mode: PermissionMode) async {
        guard !jobs.contains(threadID), var entry = entries[threadID] else { return }
        await entry.decoder.updatePermissionMode(mode)
        try? await applyPermissionMode(mode, to: &entry, forceReapply: false)
        entries[threadID] = entry
    }

    func probeModels(for request: AgentSendRequest, client: ACPClient) async -> [AgentModelOption] {
        let (_, continuation) = AsyncStream<AgentEvent>.makeStream()
        defer {
            continuation.finish()
            turnThreads.removeValue(forKey: request.turnID)
        }
        do {
            _ = try await session(for: request, client: client, continuation: continuation, applyMode: false)
        } catch { return [] }
        var models = [AgentModelOption]()
        if var entry = entries[request.threadID], let selection = entry.modelSelection {
            for model in selection.options {
                guard !Task.isCancelled else { break }
                do {
                    try await applyModel(model.id, to: &entry)
                    models.append(AgentModelOption(id: model.id, displayName: model.displayName,
                        modelDescription: model.modelDescription, reasoningLevels: entry.reasoning?.options ?? []))
                } catch { models.append(model) }
            }
        }
        await end(threadID: request.threadID)
        return models
    }

    func probeReasoning(for request: AgentSendRequest, client: ACPClient) async -> [AgentReasoningOption] {
        let (_, continuation) = AsyncStream<AgentEvent>.makeStream()
        defer {
            continuation.finish()
            turnThreads.removeValue(forKey: request.turnID)
        }
        do {
            _ = try await session(for: request, client: client, continuation: continuation, applyMode: false)
            let options = entries[request.threadID]?.reasoning?.options ?? []
            await end(threadID: request.threadID)
            return options
        } catch {
            return []
        }
    }

    private func applyReasoning(_ requested: String?, to entry: inout Entry) async {
        guard let selector = entry.reasoning else { return }
        let key = "\(entry.activeModel ?? "")::\(selector.id)"
        let explicit = selector.options.first { $0.id == requested }?.id
        guard let target = explicit ?? entry.reasoningDefaults[key],
              selector.options.contains(where: { $0.id == target })
        else { return }

        if selector.currentValue != target {
            guard let result = try? await entry.connection.request("session/set_config_option", params: .object([
                "sessionId": .string(entry.agentSessionID),
                "configId": .string(selector.id),
                "value": .string(target),
            ])) else { return }
            if result["configOptions"]?.arrayValue != nil {
                entry.reasoning = ACPReasoningSelection.parse(result)
                guard entry.reasoning?.currentValue == target else { return }
            } else {
                entry.reasoning?.currentValue = target
            }
            if explicit != nil, entry.reasoningDefaults[key] == nil {
                entry.reasoningDefaults[key] = selector.currentValue
            }
        }
        if explicit == nil { entry.reasoningDefaults.removeValue(forKey: key) }
    }

    // MARK: - Lifecycle

    func prompt(_ request: AgentSendRequest, session: ACPSession, text: String) async throws -> JSONValue {
        let id = request.turnID
        guard turnThreads[id] == request.threadID else { throw CancellationError() }
        prompting.insert(id)
        defer {
            prompting.remove(id)
            pendingSteers.removeValue(forKey: id)?.cancel()
            turnThreads.removeValue(forKey: id)
        }
        let result = try await session.connection.request("session/prompt", params: .object([
            "sessionId": .string(session.agentSessionID),
            "prompt": ACPSteering.blocks(text, request.attachments),
        ]))
        prompting.remove(id)
        // Overlapping prompts share one decoder. Keep it alive until both finish.
        return await pendingSteers[id]?.value ?? result
    }

    func canSteer(_ id: UUID) async -> Bool {
        guard let thread = turnThreads[id], let entry = entries[thread], let mode = entry.steering else { return false }
        if mode == .overlap, await entry.decoder.pendingPermissions > 0 { return false }
        return prompting.contains(id) && turnThreads[id] == thread && pendingSteers[id] == nil
    }

    func steer(_ id: UUID, text: String, attachments: [AgentAttachment]) async -> ACPSteeringOutcome {
        guard await canSteer(id), !Task.isCancelled, pendingSteers[id] == nil, prompting.contains(id),
              let thread = turnThreads[id], let entry = entries[thread], let mode = entry.steering
        else { return .declined }
        let (stream, reply) = AsyncStream<ACPSteeringOutcome>.makeStream()
        let params = mode.params(session: entry.agentSessionID, text: text, attachments: attachments)
        let operation = Task<JSONValue?, Never> {
            defer {
                pendingSteers[id] = nil
                reply.finish()
            }
            do {
                let result = try await entry.connection.request(mode.method, params: params)
                if mode == .overlap {
                    reply.yield(.injected)
                    return result
                }
                switch result["outcome"]?.stringValue {
                case "injected": reply.yield(.injected)
                case "promptRequired": reply.yield(.declined)
                default: reply.yield(.unconfirmed)
                }
            } catch let error as JSONRPCConnection.JSONRPCError {
                reply.yield(mode == .overlap || [-32600, -32601, -32602].contains(error.code) ? .declined : .unconfirmed)
            } catch {
                reply.yield(.unconfirmed)
            }
            return nil
        }
        pendingSteers[id] = operation
        let timer = Task {
            try? await Task.sleep(for: mode == .overlap ? .milliseconds(200) : .seconds(5))
            guard !Task.isCancelled else { return }
            if mode == .overlap {
                reply.yield(.injected)
            } else {
                reply.yield(.unconfirmed)
                operation.cancel()
            }
        }
        defer { timer.cancel() }
        for await outcome in stream { return outcome }
        return .unconfirmed
    }

    func cancel(turnID: UUID) async {
        pendingSteers[turnID]?.cancel()
        guard let threadID = turnThreads.removeValue(forKey: turnID),
              let entry = entries[threadID]
        else {
            cancelledTurns.insert(turnID)
            return
        }
        if jobs.contains(threadID) {
            await end(threadID: threadID)
            return
        }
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
        initResult["agentCapabilities"]?["mcpCapabilities"]?[transport]?.boolValue ?? false
    }

    static func modelOptions(from result: JSONValue) -> [AgentModelOption]? {
        ACPModelSelection.parse(result)?.options
    }
}

/// The session's advertised thinking-level selector and its current value.
struct ACPReasoningSelection: Sendable {
    let id: String
    var currentValue: String?
    let options: [AgentReasoningOption]

    static func parse(_ result: JSONValue) -> Self? {
        for config in result["configOptions"]?.arrayValue ?? [] {
            guard config["category"]?.stringValue == "thought_level",
                  config["type"]?.stringValue == "select",
                  let id = config["id"]?.stringValue, !id.isEmpty else { continue }
            var seen = Set<String>()
            let options = (config["options"]?.arrayValue ?? []).flatMap { entry in
                (entry["options"]?.arrayValue ?? [entry]).compactMap { option -> AgentReasoningOption? in
                    guard let value = option["value"]?.stringValue, !value.isEmpty,
                          seen.insert(value).inserted else { return nil }
                    return AgentReasoningOption(
                        id: value, displayName: option["name"]?.stringValue ?? value,
                        levelDescription: option["description"]?.stringValue
                    )
                }
            }
            if !options.isEmpty {
                return Self(id: id, currentValue: config["currentValue"]?.stringValue, options: options)
            }
        }
        return nil
    }
}

/// ACP's current config-option selector and the older models selector.
struct ACPModelSelection: Sendable {
    let configID: String?
    let currentModel: String?
    let options: [AgentModelOption]

    static func parse(_ result: JSONValue, singleJob: Bool = false) -> Self? {
        for config in result["configOptions"]?.arrayValue ?? [] {
            let category = config["category"]?.stringValue ?? (singleJob ? config["id"]?.stringValue : nil)
            guard category == "model",
                  config["type"]?.stringValue == "select",
                  let id = config["id"]?.stringValue else { continue }
            let options = (config["options"]?.arrayValue ?? []).flatMap { entry in
                (entry["options"]?.arrayValue ?? [entry]).compactMap { value -> AgentModelOption? in
                    guard let id = value["value"]?.stringValue, !id.isEmpty else { return nil }
                    return AgentModelOption(id: id, displayName: value["name"]?.stringValue ?? id,
                        modelDescription: value["description"]?.stringValue)
                }
            }
            if singleJob, options.isEmpty, result["models"]?["availableModels"]?.arrayValue?.isEmpty == false {
                break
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

/// How an ACP agent exposes its native permission/session mode, discovered from
/// `session/new` or `session/load`.
///
/// Newer ACP agents publish a `configOptions` entry with `category: "mode"`;
/// older agents publish `modes: { currentModeId, availableModes }`.
struct ACPModeSelection: Sendable, Equatable {
    enum Transport: Sendable, Equatable {
        /// `session/set_mode` with `modeId`.
        case sessionMode
        /// `session/set_config_option` with this `configId`.
        case configOption(id: String)
    }

    let transport: Transport
    /// The agent's own native auto mode, when advertised (e.g. Antigravity's
    /// Auto, Claude-ACP's auto, Codex-ACP's auto).
    let autoModeId: String?
    let acceptEditsModeId: String?
    let planModeId: String?
    let bypassModeId: String?
    /// The mode restored when approvals are handled interactively.
    let baselineModeId: String?
    var currentModeId: String?

    var isAutoActive: Bool {
        autoModeId != nil && currentModeId == autoModeId
    }

    func targetModeId(for mode: PermissionMode) -> String? {
        switch mode {
        case .auto:
            autoModeId ?? baselineModeId
        case .acceptEdits:
            acceptEditsModeId ?? baselineModeId
        case .plan:
            planModeId ?? baselineModeId
        case .bypassPermissions:
            bypassModeId ?? baselineModeId
        case .default:
            baselineModeId
        }
    }

    static func parse(_ result: JSONValue) -> Self? {
        guard let object = result.objectValue else { return nil }
        if let configOptions = object["configOptions"]?.arrayValue {
            for option in configOptions {
                guard let obj = option.objectValue,
                      obj["category"]?.stringValue == "mode",
                      obj["type"]?.stringValue == "select",
                      let configID = obj["id"]?.stringValue,
                      let values = obj["options"]?.arrayValue
                else { continue }
                let flattened = values.flatMap { entry -> [[String: JSONValue]] in
                    guard let entryObj = entry.objectValue else { return [] }
                    if let group = entryObj["options"]?.arrayValue {
                        return group.compactMap(\.objectValue)
                    }
                    return [entryObj]
                }
                return makeSelector(
                    transport: .configOption(id: configID),
                    modes: flattened,
                    idKey: "value",
                    current: obj["currentValue"]?.stringValue
                )
            }
        }
        if let modes = object["modes"]?.objectValue,
           let available = modes["availableModes"]?.arrayValue {
            return makeSelector(
                transport: .sessionMode,
                modes: available.compactMap(\.objectValue),
                idKey: "id",
                current: modes["currentModeId"]?.stringValue
            )
        }
        return nil
    }

    private static func makeSelector(
        transport: Transport,
        modes: [[String: JSONValue]],
        idKey: String,
        current: String?
    ) -> Self {
        func findMode(_ names: Set<String>) -> String? {
            modes.first { mode in
                [mode[idKey]?.stringValue, mode["name"]?.stringValue]
                    .compactMap { $0?.lowercased() }
                    .contains(where: names.contains)
            }?[idKey]?.stringValue
        }

        let auto = findMode(["auto"])
        let acceptEdits = findMode(["accept-edits", "acceptedits", "auto_edit", "auto-edit", "accept edits"])
        let plan = findMode(["plan", "plan mode"])
        let bypass = findMode(["bypasspermissions", "bypass", "full-access", "full access", "yolo"])
        let ask = findMode(["default", "ask", "manual", "normal", "confirm"])
        let baseline = ask ?? (
            current == auto || current == bypass || current == acceptEdits || current == plan
                ? findMode(["read-only", "read only"])
                : current
        )

        return Self(
            transport: transport,
            autoModeId: auto,
            acceptEditsModeId: acceptEdits,
            planModeId: plan,
            bypassModeId: bypass,
            baselineModeId: baseline,
            currentModeId: current
        )
    }
}
#endif
