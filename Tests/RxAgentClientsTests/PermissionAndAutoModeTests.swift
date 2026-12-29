#if os(macOS) || os(Linux)
import Foundation
import Testing
import RxAgentBridge
import RxAgentCore
@testable import RxAgentClients

private final class RecordingResolver: PermissionResolving, @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [PermissionRequest] = []
    private let decide: @Sendable (PermissionRequest) async -> PermissionDecision

    init(_ decide: @escaping @Sendable (PermissionRequest) async -> PermissionDecision) {
        self.decide = decide
    }

    var requests: [PermissionRequest] {
        lock.lock(); defer { lock.unlock() }
        return storage
    }

    func record(_ request: PermissionRequest) {
        lock.withLock { storage.append(request) }
    }

    func resolve(_ request: PermissionRequest) async -> PermissionDecision {
        record(request)
        return await decide(request)
    }
}

private func collectEvents(
    _ body: @escaping @Sendable (AsyncStream<AgentEvent>.Continuation) async -> Void
) async -> [AgentEvent] {
    var events: [AgentEvent] = []
    let stream = AsyncStream<AgentEvent> { continuation in
        Task {
            await body(continuation)
            continuation.finish()
        }
    }
    for await event in stream { events.append(event) }
    return events
}

// MARK: - Claude permissions & auto mode

@Suite("Claude permissions and auto mode")
struct ClaudePermissionTests {
    @Test("system/init decodes reported permissionMode")
    func decodesReportedPermissionMode() throws {
        var decoder = ClaudeWireDecoder()
        let events = decoder.decode(line: """
            {"type":"system","subtype":"init","session_id":"s-auto","model":"claude-sonnet-5-5","permissionMode":"auto","tools":["Bash","Edit"]}
            """)
        let started = try #require(events.compactMap {
            if case .sessionStarted(let s) = $0 { s } else { nil }
        }.first)
        #expect(started.nativeSessionID == "s-auto")
        #expect(started.permissionMode == .auto)
        #expect(decoder.reportedPermissionMode == .auto)
    }

    @Test("planMode forces --permission-mode plan and keeps hooks enabled even if permissionMode is bypass")
    func planModeOverridesBypassInArgumentsAndHooks() throws {
        let client = ClaudeCodeClient()
        let request = AgentSendRequest(
            threadID: AgentThreadID(),
            prompt: "Make a plan",
            workingDirectory: URL(filePath: "/tmp"),
            permissionMode: .bypassPermissions,
            planMode: true
        )
        let files = try ClaudeTurnFiles(request: request, preapprovedTools: .claudeDefaultTools())
        defer { files.cleanUp() }

        #expect(files.effectivePermissionMode == .plan)
        #expect(files.hookSettingsPath != nil)

        let args = client.buildArguments(request: request, files: files)
        let idx = try #require(args.firstIndex(of: "--permission-mode"))
        #expect(args[idx + 1] == "plan")
        #expect(args.contains("--settings"))
    }

    @Test("End-to-end Claude auto mode defers Bash to CLI classifier and still asks for AskUserQuestion")
    func endToEndNativeAutoMode() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let script = root.appendingPathComponent("fake-claude.py")
        let hookResultsPath = root.appendingPathComponent("hook-results.json")
        let initialized = root.appendingPathComponent("init-received")
        try """
        #!/usr/bin/env python3
        import json, os, sys, time, urllib.request

        settings_path = None
        perm_mode = 'default'
        args = sys.argv[1:]
        for i, a in enumerate(args):
            if a == '--settings' and i + 1 < len(args):
                settings_path = args[i + 1]
            elif a == '--permission-mode' and i + 1 < len(args):
                perm_mode = args[i + 1]

        _ = sys.stdin.readline()

        print(json.dumps({
            'type': 'system',
            'subtype': 'init',
            'session_id': 'claude-auto-sess',
            'model': 'claude-sonnet-5-5',
            'permissionMode': perm_mode,
        }), flush=True)

        # The hook uses a separate socket. Only test native deferral once
        # the client has processed the CLI's permission mode on stdout.
        for _ in range(1000):
            if os.path.exists('init-received'):
                break
            time.sleep(0.01)
        else:
            sys.exit('Client did not process system/init')

        with open(settings_path) as f:
            settings = json.load(f)
        hook_url = settings['hooks']['PreToolUse'][0]['hooks'][0]['url']

        def call_hook(tool_name, tool_input):
            body = json.dumps({
                'tool_name': tool_name,
                'tool_use_id': 'tu_' + tool_name,
                'tool_input': tool_input,
            }).encode()
            req = urllib.request.Request(hook_url, data=body, headers={'Content-Type': 'application/json'})
            with urllib.request.urlopen(req, timeout=10) as resp:
                return json.loads(resp.read().decode())

        bash_resp = call_hook('Bash', {'command': 'git commit -m test'})
        ask_resp = call_hook('AskUserQuestion', {'question': 'Proceed?'})

        with open('\(hookResultsPath.path)', 'w') as out:
            json.dump({'bash': bash_resp, 'ask': ask_resp}, out)

        print(json.dumps({'type': 'result', 'is_error': False, 'duration_ms': 10}), flush=True)
        """.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)

        let resolver = RecordingResolver { request in
            if request.toolName == "AskUserQuestion" {
                return .allowWithInput(.object(["answers": .object(["q": .string("yes")])]))
            }
            return .deny
        }

        let client = ClaudeCodeClient(binaryPath: script.path)
        let request = AgentSendRequest(
            threadID: AgentThreadID(),
            prompt: "do work",
            workingDirectory: root,
            permissionMode: .auto,
            permissions: resolver
        )

        var ended = false
        for await event in client.send(request) {
            if case .sessionStarted = event { try Data().write(to: initialized) }
            if case .turnEnded(let result) = event { ended = !result.isError }
        }

        #expect(ended)
        #expect(resolver.requests.map(\.toolName) == ["AskUserQuestion"])

        let saved = try JSONDecoder().decode(JSONValue.self, from: Data(contentsOf: hookResultsPath))
        #expect(saved["bash"]?.objectValue == [:])
        #expect(saved["ask"]?["hookSpecificOutput"]?["permissionDecision"]?.stringValue == "allow")
        #expect(saved["ask"]?["hookSpecificOutput"]?["updatedInput"]?["answers"]?["q"]?.stringValue == "yes")
    }
}

// MARK: - Codex permissions & auto mode

@Suite("Codex permissions and auto mode")
struct CodexPermissionTests {
    @Test("Codex sends approvalsReviewer auto_review for auto mode and user for all other modes")
    func approvalsReviewerMapping() {
        let client = CodexClient()
        let threadID = AgentThreadID()

        func makeReq(mode: PermissionMode, planMode: Bool = false) -> AgentSendRequest {
            AgentSendRequest(
                threadID: threadID,
                prompt: "hello",
                workingDirectory: URL(filePath: "/tmp"),
                permissionMode: mode,
                planMode: planMode
            )
        }

        let autoReq = makeReq(mode: .auto)
        #expect(client.startParams(autoReq)["approvalsReviewer"]?.stringValue == "auto_review")
        #expect(client.resumeParams(autoReq, threadID: "t1")["approvalsReviewer"]?.stringValue == "auto_review")
        #expect(client.turnParams(autoReq, threadID: "t1")["approvalsReviewer"]?.stringValue == "auto_review")
        #expect(client.turnParams(autoReq, threadID: "t1")["approvalPolicy"]?.stringValue == "on-request")

        for mode in [PermissionMode.default, .acceptEdits, .plan, .bypassPermissions] {
            let req = makeReq(mode: mode)
            #expect(client.startParams(req)["approvalsReviewer"]?.stringValue == "user")
            #expect(client.turnParams(req, threadID: "t1")["approvalsReviewer"]?.stringValue == "user")
        }

        // Plan mode overrides auto so auto_review does not approve mutations during planning.
        let planAuto = makeReq(mode: .auto, planMode: true)
        #expect(client.startParams(planAuto)["approvalsReviewer"]?.stringValue == "user")
        #expect(client.startParams(planAuto)["sandbox"]?.stringValue == "read-only")
        #expect(client.turnParams(planAuto, threadID: "t1")["approvalsReviewer"]?.stringValue == "user")
        #expect(client.turnParams(planAuto, threadID: "t1")["sandboxPolicy"]?["type"]?.stringValue == "readOnly")

        // Setting permissionMode == .plan alone also activates read-only sandbox.
        let planModeOnly = makeReq(mode: .plan, planMode: false)
        #expect(client.startParams(planModeOnly)["sandbox"]?.stringValue == "read-only")
        #expect(client.startParams(planModeOnly)["approvalPolicy"]?.stringValue == "on-request")
        #expect(client.turnParams(planModeOnly, threadID: "t1")["sandboxPolicy"]?["type"]?.stringValue == "readOnly")
    }

    @Test("CodexTurnDecoder handles elicitation, permissions request, userInput, and bypass")
    func codexServerRequestHandling() async throws {
        let resolver = RecordingResolver { request in
            request.toolName == "mcp__rxcode-ide__ide__run_task" ? .allow : .deny
        }
        let threadID = AgentThreadID()

        _ = await collectEvents { continuation in
            let decoder = CodexTurnDecoder(
                turnID: UUID(),
                continuation: continuation,
                permissions: resolver,
                permissionMode: .default,
                planMode: false,
                agentThreadID: threadID,
                clientID: .codex
            )

            // 1. MCP elicitation preserves server/tool name and returns action + content + _meta.
            let elicit = await decoder.handleServerRequest(
                method: "mcpServer/elicitation/request",
                params: .object([
                    "elicitationId": .string("el_1"),
                    "serverName": .string("rxcode-ide"),
                    "request": .object([
                        "message": .string("Run task?"),
                        "_meta": .object([
                            "tool_name": .string("ide__run_task"),
                            "tool_params": .object(["task_id": .string("42")]),
                        ]),
                    ]),
                ])
            )
            if case .success(let value) = elicit {
                #expect(value["action"]?.stringValue == "accept")
                #expect(value["content"]?.objectValue == [:])
                #expect(value["_meta"]?.isNull == true)
            } else {
                Issue.record("expected elicitation success")
            }

            // 2. item/permissions/requestApproval returns permissions + scope.
            let permDenied = await decoder.handleServerRequest(
                method: "item/permissions/requestApproval",
                params: .object([
                    "itemId": .string("p_1"),
                    "permissions": .object(["network": .bool(true)]),
                ])
            )
            if case .success(let value) = permDenied {
                #expect(value["permissions"]?.objectValue == [:])
                #expect(value["scope"]?.stringValue == "turn")
            } else {
                Issue.record("expected permissions approval response")
            }

            // 3. userInput/request maps to AskUserQuestion with decision response.
            let userInput = await decoder.handleServerRequest(
                method: "userInput/request",
                params: .object(["itemId": .string("u_1"), "prompt": .string("Confirm?")])
            )
            if case .success(let value) = userInput {
                #expect(value["decision"]?.stringValue == "reject")
            } else {
                Issue.record("expected userInput response")
            }

            // 4. Live switch to bypassPermissions auto-accepts command approvals without calling resolver.
            await decoder.updatePermissionMode(.bypassPermissions)
            let bypassed = await decoder.handleServerRequest(
                method: "item/commandExecution/requestApproval",
                params: .object(["itemId": .string("c_1"), "command": .string("swift test")])
            )
            if case .success(let value) = bypassed {
                #expect(value["decision"]?.stringValue == "accept")
            } else {
                Issue.record("expected bypassed approval")
            }
        }

        #expect(resolver.requests.map(\.toolName) == [
            "mcp__rxcode-ide__ide__run_task",
            "Edit",
            "AskUserQuestion",
        ])
        #expect(resolver.requests.allSatisfy { $0.threadID == threadID })
        #expect(resolver.requests[0].id == "el_1")
        #expect(resolver.requests[0].toolInput["message"]?.stringValue == "Run task?")
    }
}

// MARK: - ACP permissions & native auto mode

@Suite("ACP permissions and native auto mode")
struct ACPPermissionTests {
    @Test("ACPModeSelection parses both modern configOptions and legacy modes")
    func modeSelectionParsing() throws {
        let modern = JSONValue.object([
            "configOptions": .array([
                .object([
                    "id": .string("mode"),
                    "category": .string("mode"),
                    "type": .string("select"),
                    "currentValue": .string("ask"),
                    "options": .array([
                        .object(["value": .string("ask"), "name": .string("Ask")]),
                        .object(["value": .string("accept-edits"), "name": .string("Accept Edits")]),
                        .object(["value": .string("auto"), "name": .string("Auto")]),
                        .object(["value": .string("plan"), "name": .string("Plan")]),
                    ]),
                ]),
            ]),
        ])
        let modernSelector = try #require(ACPModeSelection.parse(modern))
        #expect(modernSelector.transport == .configOption(id: "mode"))
        #expect(modernSelector.targetModeId(for: .auto) == "auto")
        #expect(modernSelector.targetModeId(for: .acceptEdits) == "accept-edits")
        #expect(modernSelector.targetModeId(for: .plan) == "plan")
        #expect(modernSelector.targetModeId(for: .default) == "ask")
        #expect(!modernSelector.isAutoActive)

        let legacy = JSONValue.object([
            "modes": .object([
                "currentModeId": .string("auto"),
                "availableModes": .array([
                    .object(["id": .string("default"), "name": .string("Manual")]),
                    .object(["id": .string("auto"), "name": .string("Auto")]),
                    .object(["id": .string("yolo"), "name": .string("Full Access")]),
                ]),
            ]),
        ])
        let legacySelector = try #require(ACPModeSelection.parse(legacy))
        #expect(legacySelector.transport == .sessionMode)
        #expect(legacySelector.isAutoActive)
        #expect(legacySelector.targetModeId(for: .auto) == "auto")
        #expect(legacySelector.targetModeId(for: .bypassPermissions) == "yolo")
        #expect(legacySelector.targetModeId(for: .default) == "default")
    }

    @Test("ACP option selection maps always grants to allow_always and never approves on missing reject option")
    func optionSelectionMapping() {
        let options: [JSONValue] = [
            .object(["optionId": .string("once"), "kind": .string("allow_once")]),
            .object(["optionId": .string("always"), "kind": .string("allow_always")]),
            .object(["optionId": .string("no"), "kind": .string("reject_once")]),
        ]
        #expect(ACPUpdateDecoder.selectOptionID(for: .allow, in: options) == "once")
        #expect(ACPUpdateDecoder.selectOptionID(for: .allowSessionTool, in: options) == "always")
        #expect(ACPUpdateDecoder.selectOptionID(for: .allowAlwaysCommand(command: "ls"), in: options) == "always")
        #expect(ACPUpdateDecoder.selectOptionID(for: .deny, in: options) == "no")

        // If the agent only listed allow options, deny MUST cancel instead of selecting allow!
        let allowOnly: [JSONValue] = [
            .object(["optionId": .string("once"), "kind": .string("allow_once")]),
        ]
        #expect(ACPUpdateDecoder.selectOptionID(for: .deny, in: allowOnly) == nil)
        let outcome = ACPUpdateDecoder.permissionOutcome(for: .deny, in: allowOnly)
        if case .success(let value) = outcome {
            #expect(value["outcome"]?["outcome"]?.stringValue == "cancelled")
        } else {
            Issue.record("expected cancelled outcome")
        }
    }

    @Test("ACPUpdateDecoder enforces bypass, acceptEdits, plan writes, and preserves MCP metadata")
    func acpDecoderPermissionModes() async {
        let resolver = RecordingResolver { _ in .deny }
        let threadID = AgentThreadID()
        let options: [JSONValue] = [
            .object(["optionId": .string("yes"), "kind": .string("allow_once")]),
            .object(["optionId": .string("no"), "kind": .string("reject_once")]),
        ]

        _ = await collectEvents { continuation in
            let decoder = ACPUpdateDecoder(clientID: .acp("test"))

            // Bypass auto-approves Bash, but still asks for AskUserQuestion.
            await decoder.begin(
                turnID: UUID(), continuation: continuation,
                permissions: resolver, permissionMode: .bypassPermissions, threadID: threadID
            )
            let bashBypass = await decoder.handleServerRequest(
                method: "session/request_permission",
                params: .object([
                    "toolCall": .object(["toolCallId": .string("t1"), "kind": .string("execute"), "title": .string("ls")]),
                    "options": .array(options),
                ])
            )
            if case .success(let value) = bashBypass {
                #expect(value["outcome"]?["optionId"]?.stringValue == "yes")
            }

            let askBypass = await decoder.handleServerRequest(
                method: "session/request_permission",
                params: .object([
                    "toolCall": .object([
                        "toolCallId": .string("t2"),
                        "title": .string("MCP Tool ide__ask_user"),
                        "rawInput": .object(["ServerName": .string("rxcode-ide"), "ToolName": .string("ide__ask_user")]),
                    ]),
                    "options": .array(options),
                ])
            )
            if case .success(let value) = askBypass {
                #expect(value["outcome"]?["optionId"]?.stringValue == "no")
            }

            // Accept Edits auto-approves edits without prompting, while MCP tools keep raw title + input.
            await decoder.updatePermissionMode(.acceptEdits)
            let editResp = await decoder.handleServerRequest(
                method: "session/request_permission",
                params: .object([
                    "toolCall": .object(["toolCallId": .string("t3"), "kind": .string("edit"), "title": .string("Edit a.swift")]),
                    "options": .array(options),
                ])
            )
            if case .success(let value) = editResp {
                #expect(value["outcome"]?["optionId"]?.stringValue == "yes")
            }

            _ = await decoder.handleServerRequest(
                method: "session/request_permission",
                params: .object([
                    "toolCall": .object([
                        "toolCallId": .string("t4"),
                        "kind": .string("execute"),
                        "title": .string("MCP Tool ide__set_todos"),
                        "rawInput": .object(["ServerName": .string("rxcode-ide"), "ToolName": .string("ide__set_todos")]),
                    ]),
                    "options": .array(options),
                ])
            )

            // Plan mode rejects fs/write_text_file.
            await decoder.updatePermissionMode(.plan)
            let writePlan = await decoder.handleServerRequest(
                method: "fs/write_text_file",
                params: .object(["path": .string("/tmp/nope.txt"), "content": .string("x")])
            )
            if case .failure(let err) = writePlan {
                #expect(err.code == -32000)
            } else {
                Issue.record("expected plan mode write failure")
            }
        }

        #expect(resolver.requests.map(\.toolName) == ["MCP Tool ide__ask_user", "MCP Tool ide__set_todos"])
        #expect(resolver.requests.last?.toolInput["ServerName"]?.stringValue == "rxcode-ide")
        #expect(resolver.requests.allSatisfy { $0.threadID == threadID })
    }

    @Test("ACPRuntime switches native agent mode across pooled turns", arguments: [false, true])
    func acpRuntimeSwitchesNativeModes(legacy: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let script = root.appendingPathComponent("acp-mode-agent.py")
        let log = root.appendingPathComponent("requests.jsonl")
        try """
        import json, sys
        current = 'ask'
        legacy = \(legacy ? "True" : "False")
        def config():
            if legacy:
                return {'modes': {'currentModeId': current, 'availableModes': [
                    {'id': 'ask', 'name': 'Ask'},
                    {'id': 'accept-edits', 'name': 'Accept Edits'},
                    {'id': 'auto', 'name': 'Auto'},
                    {'id': 'plan', 'name': 'Plan'},
                ]}}
            return {'configOptions': [{'id': 'mode-select', 'category': 'mode', 'type': 'select', 'currentValue': current, 'options': [
                {'value': 'ask', 'name': 'Ask'},
                {'value': 'accept-edits', 'name': 'Accept Edits'},
                {'value': 'auto', 'name': 'Auto'},
                {'value': 'plan', 'name': 'Plan'},
            ]}]}
        for line in sys.stdin:
            request = json.loads(line)
            method = request.get('method')
            params = request.get('params', {})
            with open(sys.argv[1], 'a') as out:
                out.write(json.dumps({'method': method, 'params': params, 'activeMode': current}) + '\\n')
            if 'id' not in request: continue
            result = {}
            if method == 'session/new':
                result = dict(config(), sessionId='acp-mode-sess')
            elif method in ('session/set_mode', 'session/set_config_option'):
                current = params.get('modeId', params.get('value', current))
                result = {'currentModeId': current} if legacy else config()
            elif method == 'session/prompt':
                result = {'stopReason': 'end_turn'}
            print(json.dumps({'jsonrpc': '2.0', 'id': request['id'], 'result': result}), flush=True)
        """.write(to: script, atomically: true, encoding: .utf8)

        let client = ACPClient(command: "/usr/bin/python3", args: [script.path, log.path], displayName: "ModeFixture", id: .acp("mode-fixture"))
        let thread = AgentThreadID()

        for (mode, plan) in [(PermissionMode.auto, false), (.acceptEdits, false), (.auto, true), (.default, false)] {
            var failed = false
            for await event in client.send(AgentSendRequest(
                threadID: thread,
                prompt: "hello",
                workingDirectory: root,
                permissionMode: mode,
                planMode: plan,
                permissions: AllowAllPermissions()
            )) {
                if case .failed = event { failed = true }
            }
            #expect(!failed)
        }
        await client.endSession(thread: thread)

        let rows = try String(contentsOf: log, encoding: .utf8).split(separator: "\n").map {
            try JSONDecoder().decode(JSONValue.self, from: Data($0.utf8))
        }
        let prompts = rows.filter { $0["method"]?.stringValue == "session/prompt" }
        #expect(prompts.compactMap { $0["activeMode"]?.stringValue } == ["auto", "accept-edits", "plan", "ask"])
    }

    @Test("JSONRPCConnection serves notifications while a permission request is awaiting user input")
    func nonBlockingPermissionRequest() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let script = root.appendingPathComponent("acp-concurrent.py")
        try """
        import json, sys
        for line in sys.stdin:
            msg = json.loads(line)
            method = msg.get('method')
            if method == 'initialize':
                print(json.dumps({'jsonrpc': '2.0', 'id': msg['id'], 'result': {'protocolVersion': 1}}), flush=True)
            elif method == 'session/new':
                print(json.dumps({'jsonrpc': '2.0', 'id': msg['id'], 'result': {'sessionId': 's-conc'}}), flush=True)
            elif method == 'session/prompt':
                prompt_id = msg['id']
                # Send a permission request AND immediately emit a text notification before the answer arrives.
                print(json.dumps({
                    'jsonrpc': '2.0',
                    'id': 99,
                    'method': 'session/request_permission',
                    'params': {
                        'toolCall': {'toolCallId': 'tc_1', 'kind': 'execute', 'title': 'echo hi'},
                        'options': [{'optionId': 'yes', 'kind': 'allow_once'}]
                    }
                }), flush=True)
                print(json.dumps({
                    'jsonrpc': '2.0',
                    'method': 'session/update',
                    'params': {'update': {
                        'sessionUpdate': 'agent_message_chunk',
                        'content': {'type': 'text', 'text': 'during-wait'}
                    }}
                }), flush=True)
                # Now wait for the permission response.
                for reply_line in sys.stdin:
                    reply = json.loads(reply_line)
                    if reply.get('id') == 99:
                        print(json.dumps({'jsonrpc': '2.0', 'id': prompt_id, 'result': {'stopReason': 'end_turn'}}), flush=True)
                        break
        """.write(to: script, atomically: true, encoding: .utf8)

        let gate = AsyncStream<Void>.makeStream()
        let resolver = RecordingResolver { _ in
            // Block until the test observes the concurrent text notification.
            for await _ in gate.stream { break }
            return .allow
        }

        let client = ACPClient(command: "/usr/bin/python3", args: [script.path], displayName: "Concurrent", id: .acp("concurrent"))
        let thread = AgentThreadID()
        var sawTextWhileWaiting = false

        for await event in client.send(AgentSendRequest(
            threadID: thread, prompt: "go", workingDirectory: root, permissions: resolver
        )) {
            if case .textDelta(let text) = event, text == "during-wait" {
                sawTextWhileWaiting = true
                gate.continuation.yield(())
                gate.continuation.finish()
            }
        }
        await client.endSession(thread: thread)
        #expect(sawTextWhileWaiting)
    }
}
#endif
