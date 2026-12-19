import Foundation
import FoundationModels
import Observation
import RxAgentSDK

// MARK: - A demo tool

@Generable
struct WordCountArgs {
    @Guide(description: "Absolute path of the file to count words in")
    var path: String
}

/// A plain FoundationModels tool. The SDK erases it, publishes its schema over
/// a local MCP server, and the CLI agent calls it like any other tool.
struct WordCountTool: FoundationModels.Tool {
    let name = "word_count"
    let description = "Count the words and lines in a file on disk."

    func call(arguments: WordCountArgs) async throws -> String {
        let contents = try String(contentsOfFile: arguments.path, encoding: .utf8)
        let words = contents.split(whereSeparator: \.isWhitespace).count
        let lines = contents.components(separatedBy: .newlines).count
        return "\(arguments.path): \(words) words, \(lines) lines"
    }
}

@Generable
struct NoteArgs {
    @Guide(description: "The note to record")
    var text: String
}

/// Shows a tool reaching back into app state.
struct RecordNoteTool: FoundationModels.Tool {
    let name = "record_note"
    let description = "Record a note in the host app's sidebar."

    let sink: NoteSink

    func call(arguments: NoteArgs) async throws -> String {
        await sink.append(arguments.text)
        return "Recorded."
    }
}

actor NoteSink {
    private(set) var notes: [String] = []
    private var onChange: (@Sendable ([String]) -> Void)?

    func setOnChange(_ handler: @escaping @Sendable ([String]) -> Void) {
        onChange = handler
    }

    func append(_ note: String) {
        notes.append(note)
        onChange?(notes)
    }
}

// MARK: - Testbed state

@MainActor @Observable
final class AgentTestbedModel {
    let agent: Agent
    let clientManager: AgentClientManager
    private(set) var clientSettingsFailed = false
    private var appliedClientRevision: Int?
    private(set) var discoveringClients = false
    var usesManagedClients: Bool {
        !Self.usesPreviewClient && !Self.usesShowcaseMode && !Self.usesQwenClient && !Self.usesQwenCodeClient
    }

    var usesShowcaseMode: Bool {
        Self.usesShowcaseMode
    }

    var showsClientSettingsButton: Bool {
        usesManagedClients || usesShowcaseMode
    }
    let permissions = InteractivePermissionCoordinator()
    let noteSink = NoteSink()

    /// Every event the active client emitted this session — invaluable when
    /// working on a decoder.
    private(set) var eventLog: [String] = []
    private(set) var pastSessions: [CLISessionSummary] = []
    private(set) var startupMessage: String?

    /// Runs against scripted events instead of a real CLI. Enabled by launching
    /// with `-RXAgentPreviewClient YES`, which is how the UI tests drive the app
    /// deterministically — and how you can try the SDK with nothing installed.
    static var usesPreviewClient: Bool {
        UserDefaults.standard.bool(forKey: "RXAgentPreviewClient")
    }

    /// Runs an offline multi-client showcase with isolated sample settings data
    /// for demos and documentation screenshots (`-RXAgentShowcase YES`).
    static var usesShowcaseMode: Bool {
        UserDefaults.standard.bool(forKey: "RXAgentShowcase")
    }

    /// Enables a real DashScope-backed Qwen client for smoke testing. The API
    /// key and endpoint are read from the process environment and never saved.
    static var usesQwenClient: Bool {
        UserDefaults.standard.bool(forKey: "RXAgentQwen")
    }

    static var usesQwenCodeClient: Bool {
        UserDefaults.standard.bool(forKey: "RXAgentQwenCode")
    }

    static var dashscopeAPIKey: String? {
        let value = ProcessInfo.processInfo.environment["DASHSCOPE_API_KEY"]?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return value?.isEmpty == false ? value : nil
    }

    static var dashscopeEndpoint: URL? {
        guard let value = ProcessInfo.processInfo.environment["DASHSCOPE_ENDPOINT"],
              !value.isEmpty else { return nil }
        return URL(string: value)
    }

    static var qwenModel: String {
        ProcessInfo.processInfo.environment["QWEN_MODEL"] ?? "qwen3-coder-plus"
    }

    static var qwenModels: [AgentModelOption] {
        let raw = ProcessInfo.processInfo.environment["QWEN_MODELS"]
            ?? "qwen3-coder-plus,qwen-plus,qwen-max"
        return raw.split(separator: ",").map { id in
            AgentModelOption(id: String(id), displayName: String(id))
        }
    }

    init() {
        let manager = Self.usesShowcaseMode ? AgentClientManager.preview() : AgentClientManager()
        clientManager = manager
        let previewDirectory = (Self.usesPreviewClient || Self.usesShowcaseMode)
            ? ProcessInfo.processInfo.environment["RXAGENT_PREVIEW_DIRECTORY"] : nil
        let workingDirectory = URL(filePath: previewDirectory ?? FileManager.default.currentDirectoryPath)
        let sink = noteSink

        let clients: [any AgentClient]
        if Self.usesShowcaseMode {
            let antigravityLevels: [AgentReasoningOption] = [
                AgentReasoningOption(id: "low", displayName: "Low", levelDescription: "Quick, lightweight responses."),
                AgentReasoningOption(id: "medium", displayName: "Medium", levelDescription: "Balanced speed and reasoning."),
                AgentReasoningOption(id: "high", displayName: "High", levelDescription: "Deep multi-step reasoning."),
                AgentReasoningOption(id: "xhigh", displayName: "Extra High", levelDescription: "Maximum reasoning depth."),
            ]
            clients = [
                PreviewAgentClient(
                    id: .claudeCode,
                    displayName: "Claude Code",
                    provider: .claudeCode,
                    script: .toolUse,
                    models: [
                        AgentModelOption(
                            id: "opus-4-6",
                            displayName: "Opus 4.6",
                            modelDescription: "Most capable model for complex coding tasks.",
                            reasoningLevels: .claudeCodeEfforts,
                            fastModeDefault: false
                        ),
                        AgentModelOption(
                            id: "sonnet-4-6",
                            displayName: "Sonnet 4.6",
                            modelDescription: "Balanced speed and intelligence for everyday work.",
                            reasoningLevels: .claudeCodeEfforts,
                            fastModeDefault: false
                        ),
                        AgentModelOption(
                            id: "haiku-4-5",
                            displayName: "Haiku 4.5",
                            modelDescription: "Fastest model for quick edits and lookups.",
                            reasoningLevels: .claudeCodeEfforts,
                            fastModeDefault: true
                        ),
                    ],
                    reasoningLevels: .claudeCodeEfforts
                ),
                PreviewAgentClient(
                    id: .codex,
                    displayName: "Codex",
                    provider: .codex,
                    script: .simpleAnswer,
                    models: [
                        AgentModelOption(
                            id: "gpt-5.4",
                            displayName: "GPT-5.4",
                            modelDescription: "Flagship Codex coding model.",
                            reasoningLevels: .codexEfforts,
                            fastModeDefault: false
                        ),
                        AgentModelOption(
                            id: "gpt-5.4-mini",
                            displayName: "GPT-5.4 Mini",
                            modelDescription: "Lightweight, low-latency Codex model.",
                            reasoningLevels: .codexEfforts,
                            fastModeDefault: true
                        ),
                    ],
                    reasoningLevels: .codexEfforts
                ),
                PreviewAgentClient(
                    id: .antigravity,
                    displayName: "Google Antigravity",
                    provider: .acp,
                    script: .simpleAnswer,
                    models: [
                        AgentModelOption(
                            id: "gemini-3.1-pro",
                            displayName: "Gemini 3.1 Pro",
                            modelDescription: "Advanced reasoning and coding via Antigravity.",
                            reasoningLevels: antigravityLevels
                        ),
                        AgentModelOption(
                            id: "gemini-3.1-flash",
                            displayName: "Gemini 3.1 Flash",
                            modelDescription: "Low-latency interactive coding.",
                            reasoningLevels: Array(antigravityLevels.prefix(3))
                        ),
                    ],
                    reasoningLevels: antigravityLevels
                ),
            ]
        } else if Self.usesQwenCodeClient {
            do {
                let qwenCode = try QwenCodeFactory().makeClient(
                    configuration: AgentClientConfiguration(clientID: .qwenCode)
                )
                clients = [qwenCode]
            } catch {
                startupMessage = "Qwen Code configuration failed: \(error.localizedDescription)"
                clients = [PreviewAgentClient(script: .failure)]
            }
        } else if Self.usesQwenClient {
            if let apiKey = Self.dashscopeAPIKey {
                do {
                    let qwen = try QwenModelFactory(modelOptions: Self.qwenModels).makeClient(
                        configuration: AgentClientConfiguration(
                            clientID: .qwen,
                            endpoint: Self.dashscopeEndpoint,
                            model: Self.qwenModel,
                            secret: apiKey
                        )
                    )
                    clients = [qwen]
                } catch {
                    startupMessage = "Qwen configuration failed: \(error.localizedDescription)"
                    clients = [PreviewAgentClient(script: .failure)]
                }
            } else {
                startupMessage = "Qwen smoke test is enabled, but DASHSCOPE_API_KEY is missing."
                clients = [PreviewAgentClient(script: .failure)]
            }
        } else if Self.usesPreviewClient {
            clients = [
                PreviewAgentClient(
                    id: "preview-answer",
                    displayName: "Preview",
                    script: .simpleAnswer,
                    models: [
                        AgentModelOption(
                            id: "preview-fast",
                            displayName: "Preview Fast",
                            modelDescription: "Quick answers for everyday questions.",
                            reasoningLevels: .claudeCodeEfforts,
                            fastModeDefault: true
                        ),
                        AgentModelOption(
                            id: "preview-deep",
                            displayName: "Preview Deep",
                            modelDescription: "Deeper reasoning for multi-step work.",
                            reasoningLevels: .claudeCodeEfforts,
                            fastModeDefault: false
                        ),
                    ]
                ),
                PreviewAgentClient(
                    id: "preview-tools",
                    displayName: "Preview (tools)",
                    script: .toolUse,
                    models: [
                        AgentModelOption(
                            id: "preview-tools-fast",
                            displayName: "Preview Fast",
                            modelDescription: "Fast tool-calling agent.",
                            reasoningLevels: .codexEfforts,
                            fastModeDefault: true
                        ),
                        AgentModelOption(
                            id: "preview-tools-deep",
                            displayName: "Preview Deep",
                            modelDescription: "Thorough tool-calling agent.",
                            reasoningLevels: .codexEfforts,
                            fastModeDefault: false
                        ),
                    ],
                    reasoningLevels: .codexEfforts
                ),
            ]
        } else {
            do {
                clients = try manager.configuredClients()
            } catch {
                clients = [PreviewAgentClient(script: .failure)]
                clientSettingsFailed = true
                startupMessage = "Could not load agent clients: \(error.localizedDescription)"
            }
        }

        agent = Agent(
            clients: clients,
            tools: [
                .tool(WordCountTool()),
                .tool(RecordNoteTool(sink: sink)),
            ],
            skills: [
                Skill(
                    name: "Careful edits",
                    description: "Use whenever modifying files in this workspace."
                ) {
                    "Prefer the smallest possible diff. Explain each change in one sentence."
                }
            ],
            mcpServers: [],
            context: AgentContext {
                "You are running inside the RxAgentSDK example app."
                "The `word_count` and `record_note` tools are provided by the host app."
            },
            workingDirectory: workingDirectory,
            permissions: ReadOnlyAutoApprovePermissions(fallback: permissions),
            permissionMode: Self.usesShowcaseMode ? .auto : .default,
            model: Self.usesShowcaseMode ? "opus-4-6" : nil
        )

        if Self.usesShowcaseMode {
            agent.effort = "high"
        }

        agent.onEvent = { [weak self] event in
            self?.log(event)
        }

        Task { await startToolServer() }
        Task { await refreshSessions() }
        if usesManagedClients {
            discoveringClients = true
            Task {
                await clientManager.refresh(checkUpdates: false)
                discoveringClients = false
                applyClientSettings()
            }
        }
    }

    /// Retry on idle if discovery finished while a turn was running.
    func applyClientSettings() {
        guard usesManagedClients, !discoveringClients, !agent.phase.isBusy, agent.queuedTurns.isEmpty,
              appliedClientRevision != clientManager.revision else { return }
        do {
            let previous = agent.thread.id
            let clients = try clientManager.configuredClients()
            if agent.replaceClients(clients) {
                clientSettingsFailed = false
                pastSessions = []
                if previous != agent.thread.id {
                    clearLog()
                    agent.toolServer = nil
                    Task { await startToolServer() }
                }
                Task { await refreshSessions() }
                appliedClientRevision = clientManager.revision
                startupMessage = nil
            }
        } catch {
            clientSettingsFailed = true
            startupMessage = "Could not load agent clients: \(error.localizedDescription)"
        }
    }

    // MARK: Working directory

    /// Git resolves linked worktrees and nested project directories. A detached
    /// HEAD or a non-repository folder has no branch to show.
    @concurrent
    static func currentBranch(in directory: URL) async -> String? {
        let git = Process()
        git.executableURL = URL(filePath: "/usr/bin/git")
        git.arguments = ["-C", directory.path, "symbolic-ref", "--quiet", "--short", "HEAD"]
        let output = Pipe()
        git.standardOutput = output
        git.standardError = FileHandle.nullDevice
        do {
            try git.run()
            let data = try output.fileHandleForReading.readToEnd() ?? Data()
            git.waitUntilExit()
            guard git.terminationStatus == 0 else { return nil }
            return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .newlines)
        } catch {
            return nil
        }
    }

    func setWorkingDirectory(_ url: URL) {
        agent.workingDirectory = url
        agent.newThread()
        Task {
            await startToolServer()
            await refreshSessions()
        }
    }

    // MARK: Tool server

    /// Publish the agent's Swift tools so the CLI can reach them over MCP.
    private func startToolServer() async {
        let tools = agent.effectiveTools
        let handle = try? await LocalToolServer.shared.publish(
            tools: tools,
            for: agent.thread.id,
            context: AgentToolContext(
                threadID: agent.thread.id,
                workingDirectory: agent.workingDirectory
            )
        )
        agent.toolServer = handle
    }

    // MARK: History

    func refreshSessions() async {
        let directory = clientManager.activeAccountDirectory(for: .claude)
        let store = directory.map { CLISessionStore(projectsDirectory: $0.appending(path: "projects")) } ?? .shared
        let cwd = agent.workingDirectory
        let sessions = await store.summaries(for: cwd)
        guard directory == clientManager.activeAccountDirectory(for: .claude), cwd == agent.workingDirectory else { return }
        pastSessions = sessions
    }

    func resume(_ summary: CLISessionSummary) async {
        let directory = clientManager.activeAccountDirectory(for: .claude)
        let messages = await CLISessionStore.shared.load(file: summary.fileURL)
        guard pastSessions.contains(summary), directory == clientManager.activeAccountDirectory(for: .claude) else { return }
        let thread = AgentThread()
        thread.load(messages: messages, nativeSessionIDs: [.claudeCode: summary.id],
                    sessionScopes: directory.map { [.claudeCode: $0.standardizedFileURL.path] } ?? [:])
        agent.resume(thread)
        await startToolServer()
    }

    // MARK: Event log

    func log(_ event: AgentEvent) {
        eventLog.append(Self.describe(event))
        if eventLog.count > 500 { eventLog.removeFirst(eventLog.count - 500) }
    }

    func clearLog() { eventLog.removeAll() }

    /// One compact line per event, so the log stays scannable while streaming.
    static func describe(_ event: AgentEvent) -> String {
        switch event {
        case .sessionStarted(let started): "sessionStarted \(started.nativeSessionID)"
        case .turnStarted: "turnStarted"
        case .messageStarted(let role, _): "messageStarted \(role.rawValue)"
        case .blockStarted(let ref): "blockStarted \(ref)"
        case .textDelta(let text): "textDelta \(text.count)ch"
        case .thinkingDelta(let text): "thinkingDelta \(text.count)ch"
        case .toolCallStarted(_, let name): "toolCallStarted \(name)"
        case .toolCallInput(_, let input): "toolCallInput \(input.keys.sorted().joined(separator: ","))"
        case .toolCallResult(_, let content, let isError):
            "toolCallResult \(isError ? "error " : "")\(content.count)ch"
        case .blockEnded(let ref): "blockEnded \(ref)"
        case .messageEnded: "messageEnded"
        case .todos(let items): "todos \(items.count)"
        case .usage(let usage): "usage in=\(usage.inputTokens) out=\(usage.outputTokens)"
        case .contextWindow(let window): "contextWindow \(Int(window.fractionUsed * 100))%"
        case .rateLimit(let info): "rateLimit \(info.message)"
        case .modelsDiscovered(let models): "modelsDiscovered \(models.count)"
        case .permissionRequested(let request): "permissionRequested \(request.toolName)"
        case .backgroundTask(let task): "backgroundTask \(task.taskID) \(task.status.rawValue)"
        case .userInputAccepted(let text): "userInputAccepted \(text.count)ch"
        case .turnEnded(let result): "turnEnded\(result.isError ? " (error)" : "")"
        case .failed(let error): "failed \(error.description)"
        case .diagnostic(let diagnostic): "diagnostic \(diagnostic.message)"
        }
    }
}
