#if os(macOS)
import Foundation
import RxAgentCore
import Testing
@testable import RxAgentClients

@Suite("Codex MCP verification")
struct CodexMCPVerificationTests {
    @Test func healthyBridgeReadyImmediately() throws {
        var verifier = CodexMCPInventoryVerifier(requiredBridgeName: "rxcode-ide")
        let step = try verifier.advance(after: .object([
            "data": .array([
                .object(["name": .string("rxcode-ide"), "runtimeStatus": .string("connected")]),
                .object(["name": .string("other"), "runtimeStatus": .string("disabled")]),
            ]),
        ]))
        #expect(step == .ready)
    }

    @Test func bridgeBecomesReadyAfterPolling() throws {
        var verifier = CodexMCPInventoryVerifier(requiredBridgeName: "rxcode-ide", maxRetries: 2)
        let first = try verifier.advance(after: .object([
            "data": .array([
                .object(["name": .string("rxcode-ide"), "runtimeStatus": .string("starting")]),
            ]),
        ]))
        #expect(first == .retry)
        let second = try verifier.advance(after: .object([
            "data": .array([
                .object(["name": .string("rxcode-ide"), "runtimeStatus": .string("connected")]),
            ]),
        ]))
        #expect(second == .ready)
    }

    @Test func missingOrTimedOutBridgeFails() throws {
        var missing = CodexMCPInventoryVerifier(requiredBridgeName: "rxcode-ide", maxRetries: 1)
        #expect(throws: CodexMCPInventoryVerifier.VerificationError.self) {
            _ = try missing.advance(after: .object(["data": .array([])]))
        }

        var timeout = CodexMCPInventoryVerifier(requiredBridgeName: "rxcode-ide", maxRetries: 0)
        #expect(throws: CodexMCPInventoryVerifier.VerificationError.self) {
            _ = try timeout.advance(after: .object([
                "data": .array([
                    .object(["name": .string("rxcode-ide"), "runtimeStatus": .string("starting")]),
                ]),
            ]))
        }
    }

    @Test func unexpectedServerOnLaterPageAndBadCursorsFail() throws {
        var verifier = CodexMCPInventoryVerifier(requiredBridgeName: "rxcode-ide")
        let page1 = try verifier.advance(after: .object([
            "data": .array([
                .object(["name": .string("rxcode-ide"), "runtimeStatus": .string("connected")]),
            ]),
            "nextCursor": .string("page-2"),
        ]))
        #expect(page1 == .nextPage("page-2"))
        #expect(throws: CodexMCPInventoryVerifier.VerificationError.self) {
            _ = try verifier.advance(after: .object([
                "data": .array([
                    .object(["name": .string("rogue"), "runtimeStatus": .string("connected")]),
                ]),
            ]))
        }

        var cycle = CodexMCPInventoryVerifier(requiredBridgeName: "rxcode-ide")
        _ = try cycle.advance(after: .object(["data": .array([]), "nextCursor": .string("c1")]))
        #expect(throws: CodexMCPInventoryVerifier.VerificationError.self) {
            _ = try cycle.advance(after: .object(["data": .array([]), "nextCursor": .string("c1")]))
        }

        var empty = CodexMCPInventoryVerifier(requiredBridgeName: "rxcode-ide")
        #expect(throws: CodexMCPInventoryVerifier.VerificationError.self) {
            _ = try empty.advance(after: .object(["data": .array([]), "nextCursor": .string("")]))
        }
    }

    @Test func computerUsePluginExceptionAndDisallowedPlugin() throws {
        let cuaEntry: JSONValue = .object([
            "name": .string(CodexMCPVerificationPolicy.computerUseServerName),
            "pluginId": .string(CodexMCPVerificationPolicy.computerUsePluginID),
            "runtimeStatus": .string("connected"),
        ])
        let bridgeEntry: JSONValue = .object([
            "name": .string("rxcode-ide"),
            "runtimeStatus": .string("connected"),
        ])

        var allowed = CodexMCPInventoryVerifier(requiredBridgeName: "rxcode-ide", allowsComputerUsePlugin: true)
        #expect(try allowed.advance(after: .object(["data": .array([bridgeEntry, cuaEntry])])) == .ready)

        var disallowed = CodexMCPInventoryVerifier(requiredBridgeName: "rxcode-ide", allowsComputerUsePlugin: false)
        #expect(throws: CodexMCPInventoryVerifier.VerificationError.self) {
            _ = try disallowed.advance(after: .object(["data": .array([bridgeEntry, cuaEntry])]))
        }
    }

    @Test func codexClientSubmitsZeroPromptsWhenVerificationFailsAndOneWhenHealthy() async throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: "codex-mcp-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        func runFixture(mode: String) async throws -> (turns: Int, failed: Bool) {
            let scriptURL = dir.appending(path: "fake-codex-\(mode).py")
            let turnsFile = dir.appending(path: "turns-\(mode).txt")
            let script = """
            #!/usr/bin/python3
            import json, sys
            mode = \(String(reflecting: mode))
            turns_file = \(String(reflecting: turnsFile.path))
            polls = 0
            for line in sys.stdin:
                req = json.loads(line)
                if 'id' not in req:
                    continue
                m = req['method']
                res = {}
                if m == 'config/read':
                    res = {'config': {'mcp_servers': {'rxcode-ide': {'command': '/usr/bin/true', 'enabled': True}}}}
                elif m == 'thread/start':
                    res = {'thread': {'id': 'thread-1'}}
                elif m == 'mcpServerStatus/list':
                    polls += 1
                    params = req.get('params') or {}
                    if params.get('threadId') != 'thread-1' or params.get('detail') != 'toolsAndAuthOnly':
                        res = {'data': [{'name': 'rxcode-ide', 'runtimeStatus': None}]}
                    elif mode == 'healthy':
                        res = {'data': [{'name': 'rxcode-ide', 'runtimeStatus': 'connected'}]}
                    elif mode == 'poll':
                        status = 'starting' if polls == 1 else 'connected'
                        res = {'data': [{'name': 'rxcode-ide', 'runtimeStatus': status}]}
                    elif mode == 'rogue':
                        res = {'data': [{'name': 'rxcode-ide', 'runtimeStatus': 'connected'}, {'name': 'bad', 'runtimeStatus': 'connected'}]}
                elif m == 'turn/start':
                    with open(turns_file, 'a') as f:
                        f.write('1\\n')
                    print(json.dumps({'id': req['id'], 'result': {'status': 'inProgress'}}), flush=True)
                    print(json.dumps({'method': 'turn/completed', 'params': {'turn': {'status': 'completed'}}}), flush=True)
                    continue
                print(json.dumps({'id': req['id'], 'result': res}), flush=True)
            """
            try script.write(to: scriptURL, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: scriptURL.path)

            let client = CodexClient(
                binaryPath: scriptURL.path,
                mcpVerification: CodexMCPVerificationPolicy(
                    requiredBridgeName: "rxcode-ide",
                    retryDelay: .milliseconds(10),
                    maxRetries: 3
                )
            )
            let req = AgentSendRequest(
                threadID: AgentThreadID(),
                prompt: "hello",
                workingDirectory: dir,
                permissions: DenyAllPermissions()
            )
            var failed = false
            for await event in client.send(req) {
                if case .failed = event { failed = true }
            }
            let count = (try? String(contentsOf: turnsFile, encoding: .utf8))?
                .split(separator: "\n").count ?? 0
            return (count, failed)
        }

        let healthy = try await runFixture(mode: "healthy")
        #expect(healthy.turns == 1 && !healthy.failed)

        let polled = try await runFixture(mode: "poll")
        #expect(polled.turns == 1 && !polled.failed)

        let rogue = try await runFixture(mode: "rogue")
        #expect(rogue.turns == 0 && rogue.failed)
    }

    @Test func codexClientIsolatesPluginMCPServersViaPluginInstalledAndRead() async throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: "codex-plugin-mcp-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        func runPluginFixture(allowsCUA: Bool, cuaOnly: Bool, loadError: Bool = false) async throws -> (turns: Int, failed: Bool, threadConfig: [String: Any]?) {
            let scriptURL = dir.appending(path: "fake-codex-plugins-\(allowsCUA)-\(cuaOnly)-\(loadError).py")
            let turnsFile = dir.appending(path: "turns-\(allowsCUA)-\(cuaOnly)-\(loadError).txt")
            let configFile = dir.appending(path: "config-\(allowsCUA)-\(cuaOnly)-\(loadError).json")
            let script = """
            #!/usr/bin/python3
            import json, sys
            turns_file = \(String(reflecting: turnsFile.path))
            config_file = \(String(reflecting: configFile.path))
            load_error = \(loadError ? "True" : "False")
            thread_config = {}
            for line in sys.stdin:
                req = json.loads(line)
                if 'id' not in req:
                    continue
                m = req['method']
                params = req.get('params') or {}
                res = {}
                if m == 'config/read':
                    res = {'config': {
                        'mcp_servers': {
                            'rxcode-ide': {'command': '/usr/bin/true', 'enabled': True},
                            'user-server': {'command': '/usr/bin/true', 'enabled': True},
                        },
                        'plugins': {
                            'postman@postman': {'enabled': True},
                            'unified-computer-use@openai-bundled': {'enabled': True},
                        },
                    }}
                elif m == 'plugin/installed':
                    if load_error:
                        res = {'marketplaces': [], 'marketplaceLoadErrors': ['broken']}
                    else:
                        res = {'marketplaces': [{
                            'name': 'local',
                            'path': '/tmp/marketplace.json',
                            'plugins': [
                                {'id': 'postman@postman', 'name': 'postman', 'enabled': True},
                                {'id': 'unified-computer-use@openai-bundled', 'name': 'unified-computer-use', 'enabled': True},
                            ],
                        }], 'marketplaceLoadErrors': []}
                elif m == 'plugin/read':
                    pname = params.get('pluginName')
                    if pname == 'postman':
                        res = {'plugin': {'mcpServers': ['postman-mcp']}}
                    elif pname == 'unified-computer-use':
                        res = {'plugin': {'mcpServers': ['cua_repl']}}
                    else:
                        res = {'plugin': {'mcpServers': []}}
                elif m == 'thread/start':
                    thread_config = params.get('config') or {}
                    with open(config_file, 'w') as f:
                        json.dump(thread_config, f)
                    res = {'thread': {'id': 'thread-plugins'}}
                elif m == 'mcpServerStatus/list':
                    if params.get('threadId') != 'thread-plugins' or params.get('detail') != 'toolsAndAuthOnly':
                        res = {'data': [{'name': 'rxcode-ide', 'runtimeStatus': None}]}
                    else:
                        plugins = thread_config.get('plugins') or {}
                        postman = plugins.get('postman@postman') or {}
                        postman_disabled = postman.get('enabled') is False or ((postman.get('mcp_servers') or {}).get('postman-mcp') or {}).get('enabled') is False
                        cua = plugins.get('unified-computer-use@openai-bundled') or {}
                        cua_disabled = ((cua.get('mcp_servers') or {}).get('cua_repl') or {}).get('enabled') is False
                        res = {'data': [
                            {'name': 'rxcode-ide', 'runtimeStatus': 'connected'},
                            {'name': 'user-server', 'runtimeStatus': 'disabled'},
                            {'name': 'postman-mcp', 'pluginId': 'postman@postman', 'runtimeStatus': 'disabled' if postman_disabled else 'authenticationRequired'},
                            {'name': 'cua_repl', 'pluginId': 'unified-computer-use@openai-bundled', 'runtimeStatus': 'disabled' if cua_disabled else 'connected'},
                        ]}
                elif m == 'turn/start':
                    with open(turns_file, 'a') as f:
                        f.write('1\\n')
                    print(json.dumps({'id': req['id'], 'result': {'status': 'inProgress'}}), flush=True)
                    print(json.dumps({'method': 'turn/completed', 'params': {'turn': {'status': 'completed'}}}), flush=True)
                    continue
                print(json.dumps({'id': req['id'], 'result': res}), flush=True)
            """
            try script.write(to: scriptURL, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: scriptURL.path)

            let client = CodexClient(
                binaryPath: scriptURL.path,
                mcpVerification: CodexMCPVerificationPolicy(
                    requiredBridgeName: "rxcode-ide",
                    allowsComputerUsePlugin: allowsCUA,
                    computerUsePluginOnly: cuaOnly,
                    retryDelay: .milliseconds(10),
                    maxRetries: 2
                )
            )
            let req = AgentSendRequest(
                threadID: AgentThreadID(),
                prompt: "hello",
                workingDirectory: dir,
                permissions: DenyAllPermissions()
            )
            var failed = false
            for await event in client.send(req) {
                if case .failed = event { failed = true }
            }
            let count = (try? String(contentsOf: turnsFile, encoding: .utf8))?
                .split(separator: "\n").count ?? 0
            let cfg = (try? Data(contentsOf: configFile))
                .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
            return (count, failed, cfg)
        }

        let directWithCUA = try await runPluginFixture(allowsCUA: true, cuaOnly: false)
        #expect(directWithCUA.turns == 1 && !directWithCUA.failed)

        let directNoCUA = try await runPluginFixture(allowsCUA: false, cuaOnly: false)
        #expect(directNoCUA.turns == 1 && !directNoCUA.failed)

        let mainAgentNoCUA = try await runPluginFixture(allowsCUA: false, cuaOnly: true)
        #expect(mainAgentNoCUA.turns == 1 && !mainAgentNoCUA.failed)
        let plugins = mainAgentNoCUA.threadConfig?["plugins"] as? [String: Any]
        let postman = plugins?["postman@postman"] as? [String: Any]
        #expect(postman?["enabled"] as? Bool == false)

        let brokenMarketplace = try await runPluginFixture(allowsCUA: false, cuaOnly: false, loadError: true)
        #expect(brokenMarketplace.turns == 0 && brokenMarketplace.failed)
    }
}
#endif
