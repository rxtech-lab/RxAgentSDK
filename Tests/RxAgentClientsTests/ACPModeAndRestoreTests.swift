#if os(macOS)
import Foundation
import RxAgentCore
import Testing
@testable import RxAgentClients

@Suite("ACP reasoning, permission modes, and session restore")
struct ACPModeAndRestoreTests {
    @Test("Applies thought_level, mode selection, readTextFile=false, and session/resume across process restarts")
    func resumeAndReapplyMode() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let script = root.appendingPathComponent("agent.py")
        let log = root.appendingPathComponent("requests.jsonl")
        try """
        import json, sys
        mode = 'default'
        thought = 'high'
        model = 'gemini-4-neon'
        def cfg():
            return {
                'configOptions': [
                    {'id': 'model', 'category': 'model', 'type': 'select', 'currentValue': model, 'options': [
                        {'value': 'gemini-4-neon', 'name': 'Gemini 4 Neon'},
                    ]},
                    {'id': 'thought_level', 'category': 'thought_level', 'type': 'select', 'currentValue': thought, 'options': [
                        {'value': 'low', 'name': 'Low'},
                        {'value': 'high', 'name': 'High'},
                        {'value': 'xhigh', 'name': 'Extra'},
                    ]},
                    {'id': 'mode', 'category': 'mode', 'type': 'select', 'currentValue': mode, 'options': [
                        {'value': 'default', 'name': 'Default'},
                        {'value': 'accept-edits', 'name': 'Accept edits'},
                        {'value': 'auto', 'name': 'Auto'},
                        {'value': 'plan', 'name': 'Plan'},
                    ]},
                ]
            }
        for line in sys.stdin:
            req = json.loads(line)
            method = req.get('method')
            params = req.get('params', {})
            with open(sys.argv[1], 'a') as f:
                f.write(json.dumps({'method': method, 'params': params, 'mode': mode, 'thought': thought}) + '\\n')
            if 'id' not in req:
                continue
            rid = req['id']
            if method == 'initialize':
                res = {'protocolVersion': 1, 'agentCapabilities': {'loadSession': True, 'sessionCapabilities': {'resume': {}, 'load': {}}}}
            elif method == 'session/new':
                res = dict(cfg(), sessionId='sess-agy-1')
            elif method == 'session/resume':
                # Simulate agy acp 1.5.29 resetting mode back to default on resume AND catalog 1.5.2 omitting sessionId
                mode = 'default'
                res = cfg()
            elif method == 'session/set_config_option':
                cid = params.get('configId')
                val = params.get('value')
                if cid == 'mode': mode = val
                elif cid == 'thought_level': thought = val
                elif cid == 'model': model = val
                res = cfg()
            elif method == 'session/prompt':
                print(json.dumps({'jsonrpc': '2.0', 'method': 'session/update', 'params': {'sessionId': params['sessionId'], 'update': {'sessionUpdate': 'agent_message_chunk', 'content': {'type': 'text', 'text': 'ok'}}}}), flush=True)
                res = {'stopReason': 'end_turn'}
            else:
                res = {}
            print(json.dumps({'jsonrpc': '2.0', 'id': rid, 'result': res}), flush=True)
        """.write(to: script, atomically: true, encoding: .utf8)

        let factory = AntigravityFactory(command: "/usr/bin/python3", arguments: [script.path, log.path])
        let client = try factory.makeClient(configuration: AgentClientConfiguration(clientID: .antigravity))
        let thread = AgentThreadID()

        var capturedSessionID: String?
        for await event in client.send(AgentSendRequest(
            threadID: thread,
            prompt: "turn 1",
            workingDirectory: root,
            model: "gemini-4-neon",
            effort: "xhigh",
            permissionMode: .auto,
            permissions: AllowAllPermissions()
        )) {
            if case .sessionStarted(let started) = event {
                capturedSessionID = started.nativeSessionID
            }
        }
        #expect(capturedSessionID == "sess-agy-1")

        let levels = await client.availableReasoningLevels()
        #expect(levels.map(\.id) == ["low", "high", "xhigh"])

        // Tear down process to simulate app restart, then resume with permissionMode: .auto.
        await client.endSession(thread: thread)

        var resumedSessionID: String?
        var failed = false
        for await event in client.send(AgentSendRequest(
            threadID: thread,
            resumeSessionID: capturedSessionID,
            prompt: "turn 2",
            workingDirectory: root,
            model: "gemini-4-neon",
            effort: "low",
            permissionMode: .auto,
            permissions: AllowAllPermissions()
        )) {
            if case .sessionStarted(let started) = event {
                resumedSessionID = started.nativeSessionID
            }
            if case .failed = event { failed = true }
        }
        await client.endSession(thread: thread)

        #expect(!failed)
        #expect(resumedSessionID == "sess-agy-1")

        let rows = try String(contentsOf: log, encoding: .utf8)
            .split(separator: "\n")
            .map { try JSONDecoder().decode(JSONValue.self, from: Data($0.utf8)) }

        let initCalls = rows.filter { $0["method"]?.stringValue == "initialize" }
        #expect(initCalls.count == 2)
        #expect(initCalls[0]["params"]?["clientCapabilities"]?["fs"]?["readTextFile"]?.boolValue == false)

        #expect(rows.filter { $0["method"]?.stringValue == "session/resume" }.count == 1)
        let prompts = rows.filter { $0["method"]?.stringValue == "session/prompt" }
        #expect(prompts.count == 2)
        #expect(prompts[0]["mode"]?.stringValue == "auto")
        #expect(prompts[0]["thought"]?.stringValue == "xhigh")
        // Mode MUST have been reapplied to `auto` after resume reset it to `default`!
        #expect(prompts[1]["mode"]?.stringValue == "auto")
        #expect(prompts[1]["thought"]?.stringValue == "low")
    }

    @Test("Suppresses historical replay updates during session/load fallback")
    func suppressesSessionLoadReplay() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let script = root.appendingPathComponent("load_agent.py")
        try """
        import json, sys
        for line in sys.stdin:
            req = json.loads(line)
            method = req.get('method')
            params = req.get('params', {})
            if 'id' not in req:
                continue
            rid = req['id']
            if method == 'initialize':
                res = {'protocolVersion': 1, 'agentCapabilities': {'loadSession': True}}
            elif method == 'session/load':
                # Emit historical replay that must NOT appear in live turn output.
                print(json.dumps({'jsonrpc': '2.0', 'method': 'session/update', 'params': {'sessionId': params['sessionId'], 'update': {'sessionUpdate': 'agent_message_chunk', 'content': {'type': 'text', 'text': 'REPLAYED_OLD_TEXT'}}}}), flush=True)
                res = {'sessionId': params['sessionId']}
            elif method == 'session/prompt':
                print(json.dumps({'jsonrpc': '2.0', 'method': 'session/update', 'params': {'sessionId': params['sessionId'], 'update': {'sessionUpdate': 'agent_message_chunk', 'content': {'type': 'text', 'text': 'FRESH_REPLY'}}}}), flush=True)
                res = {'stopReason': 'end_turn'}
            else:
                res = {}
            print(json.dumps({'jsonrpc': '2.0', 'id': rid, 'result': res}), flush=True)
        """.write(to: script, atomically: true, encoding: .utf8)

        let client = ACPClient(
            command: "/usr/bin/python3",
            args: [script.path],
            displayName: "LoadOnly",
            id: .acp("load-only")
        )
        let thread = AgentThreadID()
        var texts: [String] = []
        for await event in client.send(AgentSendRequest(
            threadID: thread,
            resumeSessionID: "sess-load-1",
            prompt: "hello",
            workingDirectory: root,
            permissions: AllowAllPermissions()
        )) {
            if case .textDelta(let delta) = event {
                texts.append(delta)
            }
        }
        await client.endSession(thread: thread)

        #expect(texts == ["FRESH_REPLY"])
    }
}
#endif
