#if os(macOS) || os(Linux)
import Foundation
import RxAgentCore
import Testing
@testable import RxAgentClients

@Suite("Reasoning effort")
struct ReasoningEffortTests {

    private func request(effort: String?) -> AgentSendRequest {
        AgentSendRequest(
            threadID: AgentThreadID(),
            prompt: "x",
            workingDirectory: URL(filePath: "/tmp"),
            effort: effort,
            permissionMode: .bypassPermissions
        )
    }

    // MARK: Advertised levels

    @Test("Each CLI client advertises its own vocabulary")
    func vocabularies() async {
        let claude = await ClaudeCodeClient().availableReasoningLevels().map(\.id)
        let codex = await CodexClient().availableReasoningLevels().map(\.id)
        #expect(claude.contains("xhigh"))
        #expect(!claude.contains("minimal"))
        #expect(codex.contains("minimal"))
        #expect(!codex.contains("xhigh"))
    }

    @Test("An unavailable ACP agent uses any explicitly configured fallback levels")
    func acpDefaultsToNoLevels() async {
        let plain = ACPClient(command: "/nonexistent-acp-agent", displayName: "Fixture", id: .acp("fixture"))
        #expect(await plain.availableReasoningLevels().isEmpty)

        let configured = ACPClient(
            command: "gemini",
            displayName: "Gemini",
            id: .acp("gemini"),
            effortEnvVar: "GEMINI_THINKING_LEVEL",
            reasoningLevels: .levels("low", "high")
        )
        #expect(await configured.availableReasoningLevels().map(\.id) == ["low", "high"])
    }

    @Test("A host can narrow a client's levels to what its pinned model accepts")
    func narrowedLevels() async {
        let client = ClaudeCodeClient(reasoningLevels: .levels("low", "medium", "high"))
        #expect(await client.availableReasoningLevels().map(\.displayName)
            == ["Low", "Medium", "High"])
    }


    @Test("ACP discovers model-specific levels and changes them on pooled turns")
    func nativeACPThinkingLevels() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let script = root.appendingPathComponent("agent.py")
        let log = root.appendingPathComponent("prompts.txt")
        try """
        import json, sys
        model, effort = 'default', 'quick'
        def config():
            options = [{'value': 'quick', 'name': 'Quick'}]
            if model == 'expert':
                options.append({'value': 'deep', 'name': 'Deep', 'description': 'Thorough reasoning'})
            return [
                {'id': 'model', 'category': 'model', 'type': 'select', 'currentValue': model,
                 'options': [{'value': m, 'name': m} for m in ['default', 'expert']]},
                {'id': 'depth', 'category': 'thought_level', 'type': 'select', 'currentValue': effort,
                 'options': [{'group': 'levels', 'name': 'Levels', 'options': options}]},
            ]
        for line in sys.stdin:
            req = json.loads(line)
            if 'id' not in req: continue
            method, params = req['method'], req.get('params', {})
            result = {}
            if method == 'session/new':
                result = {'sessionId': 'native', 'configOptions': config()}
            elif method == 'session/set_config_option':
                if params['configId'] == 'model':
                    model, effort = params['value'], 'quick'
                elif params['configId'] == 'depth':
                    effort = params['value']
                result = {'configOptions': config()}
            elif method == 'session/prompt':
                with open(sys.argv[1], 'a') as output:
                    output.write(model + ':' + effort + '\\n')
                result = {'stopReason': 'end_turn'}
            print(json.dumps({'jsonrpc': '2.0', 'id': req['id'], 'result': result}), flush=True)
        """.write(to: script, atomically: true, encoding: .utf8)
        let client = ACPClient(command: "/usr/bin/python3", args: [script.path, log.path],
                               displayName: "Fixture", id: .acp("thinking"))
        let batch = await client.availableModels(workingDirectory: root)
        #expect(batch.map(\.id) == ["default", "expert"])
        #expect(batch.map { $0.reasoningLevels?.map(\.id) } == [["quick"], ["quick", "deep"]])
        let levels = await client.availableReasoningLevels(model: "expert", workingDirectory: root)
        #expect(levels.map(\.id) == ["quick", "deep"])
        #expect(levels.last?.levelDescription == "Thorough reasoning")
        #expect(await client.availableReasoningLevels(model: nil, workingDirectory: root).map(\.id) == ["quick"])
        let thread = AgentThreadID()
        for effort in ["deep", nil, "deep", "missing"] as [String?] {
            let request = AgentSendRequest(threadID: thread, prompt: "hello", workingDirectory: root,
                                           model: "expert", effort: effort, permissions: AllowAllPermissions())
            for await event in client.send(request) {
                if case .failed(let error) = event { Issue.record("\(error)") }
            }
        }
        await client.endSession(thread: thread)
        let prompts = try String(contentsOf: log, encoding: .utf8).split(separator: "\n")
        #expect(prompts == ["expert:deep", "expert:quick", "expert:deep", "expert:quick"])
    }

    // MARK: Claude

    @Test("Claude passes the level as --effort")
    func claudeArguments() throws {
        let client = ClaudeCodeClient()
        let chosen = request(effort: "xhigh")
        let files = try ClaudeTurnFiles(request: chosen, preapprovedTools: [])
        let arguments = client.buildArguments(request: chosen, files: files)

        let index = try #require(arguments.firstIndex(of: "--effort"))
        #expect(arguments[index + 1] == "xhigh")

        let unset = request(effort: nil)
        let bare = try ClaudeTurnFiles(request: unset, preapprovedTools: [])
        #expect(!client.buildArguments(request: unset, files: bare).contains("--effort"))
    }

    // MARK: Codex

    /// Codex has no per-turn reasoning field, so the level has to reach the
    /// child as a config override on the command line.
    @Test("Codex passes the level as a model_reasoning_effort override")
    func codexArguments() {
        #expect(CodexClient().launchArguments(effort: "high") == [
            "app-server", "--listen", "stdio://",
            "-c", "model_reasoning_effort=\"high\"",
        ])
        #expect(!CodexClient().launchArguments(effort: nil)
            .contains("model_reasoning_effort=\"high\""))
    }

    /// Two `-c` flags for one key leave the winner up to the CLI's merge order.
    @Test("A configuration that pins the key keeps it")
    func codexPinnedEffortWins() {
        let client = CodexClient(configOverrides: ["model_reasoning_effort=\"low\""])
        #expect(client.launchArguments(effort: "high") == [
            "app-server", "--listen", "stdio://",
            "-c", "model_reasoning_effort=\"low\"",
        ])
    }

    @Test("An unrelated override does not look like a pin")
    func codexUnrelatedOverride() {
        let client = CodexClient(configOverrides: ["model_reasoning_summary=\"detailed\""])
        #expect(client.launchArguments(effort: "low").contains("model_reasoning_effort=\"low\""))
    }
}
#endif
