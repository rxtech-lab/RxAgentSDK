#if os(macOS) || os(Linux)
import Foundation
import Testing
import RxAgentCore
import RxAgentProcess
@testable import RxAgentClients

struct ACPSingleJobTests {
    private actor Resolver: PermissionResolving {
        var requests = [PermissionRequest]()
        func resolve(_ request: PermissionRequest) async -> PermissionDecision {
            requests.append(request)
            return request.toolName == "Edit" ? .deny : .allowSessionTool
        }
    }

    @Test("A one-turn ACP job can request only a one-time approval and cannot access host files")
    func isolatedCallbacks() async throws {
        let decoder = ACPUpdateDecoder(clientID: .acp("fixture"), singleJob: true)
        let resolver = Resolver()
        let (events, continuation) = AsyncStream<AgentEvent>.makeStream()
        await decoder.begin(turnID: UUID(), continuation: continuation, permissions: resolver,
                            permissionMode: .bypassPermissions)
        await decoder.updatePermissionMode(.acceptEdits)

        for method in ["fs/read_text_file", "fs/write_text_file"] {
            switch await decoder.handleServerRequest(method: method, params: [:]) {
            case .failure(let error): #expect(error.code == -32601)
            case .success: Issue.record("Unexpected file callback")
            }
        }

        func result(_ call: JSONValue, _ options: [JSONValue]) async throws -> JSONValue? {
            let response = await decoder.handleServerRequest(
                method: "session/request_permission", params: ["toolCall": call, "options": .array(options)]
            )
            return try response.get()["outcome"]
        }
        let once: JSONValue = ["kind": "allow_once", "optionId": "once"]
        let always: JSONValue = ["kind": "allow_always", "optionId": "always"]
        let run: JSONValue = ["title": "ls", "kind": "execute"]
        let cancelled: JSONValue = ["outcome": "cancelled"]
        #expect(try await result(run, [always]) == cancelled)
        #expect(try await result(run, [once, once]) == cancelled)
        #expect(try await result(["kind": "question"], [once]) == cancelled)
        #expect(try await result(["title": "AskUserQuestion"], [once]) == cancelled)
        #expect(try await result(["kind": "edit"], [once]) == cancelled)
        #expect(try await result(run, [always, once]) == ["outcome": "selected", "optionId": "once"])
        let requests = await resolver.requests
        #expect(requests.map(\.toolName) == ["Edit", "Bash"])
        #expect(requests.allSatisfy { $0.mode == .default })
        await decoder.finishTurn(sessionID: "job", stopReason: "max_tokens")
        continuation.finish()
        var failed = false
        for await event in events {
            if case .turnEnded(let result) = event { failed = result.isError }
        }
        #expect(failed)
    }

    @Test("A supervised job rejects an unauthorized mode before prompting",
          arguments: ["auto", "bypass", "acceptEdits"])
    func rejectsPermissiveMode(_ mode: String) async throws {
        let script = """
        import json, signal, sys
        signal.alarm(10)
        def reply(**result):
            print(json.dumps(dict(id=json.loads(input())['id'], result=result)), flush=True)
        reply(agentCapabilities={})
        active = sys.argv[1]
        reply(sessionId='job', modes=dict(currentModeId=active, availableModes=[dict(id=active)]))
        reply(stopReason='end_turn')
        """
        var client = ACPClient(binaryFile: URL(fileURLWithPath: "/opt/agent"), args: [],
                               env: [:], id: .acp("fixture"))
        client.sessionPolicy = .singleJob(mcpServers: [])
        client.processLauncher = .init { _, _, environment, directory in
            try ManagedProcess.launch(
                executable: "/usr/bin/python3", arguments: ["-c", script, mode],
                environment: environment, workingDirectory: directory
            )
        }
        let request = AgentSendRequest(
            threadID: AgentThreadID(), prompt: "test", workingDirectory: FileManager.default.temporaryDirectory,
            permissionMode: mode == "auto" ? .default : .auto
        )
        var rejected = false
        for await event in client.send(request) {
            switch event {
            case .failed(.acpManualModeSwitchFailed(let previous, _)):
                #expect(previous == mode)
                rejected = true
            case .failed(let error): Issue.record("\(error)")
            case .sessionStarted, .turnEnded: Issue.record("Unexpected permissive session")
            default: break
            }
        }
        #expect(rejected)
    }

    @Test("ACP isolated turns reauthenticate, resume the same session and omit replayed text")
    func resume() async throws {
        let script = """
        import json, signal, sys
        signal.alarm(10)
        def receive(method):
            message = json.loads(input())
            assert message['method'] == method
            return message
        def reply(msg, **result):
            print(json.dumps(dict(jsonrpc='2.0', id=msg['id'], result=result)), flush=True)
        def update(text):
            data = dict(sessionUpdate='agent_message_chunk', content=dict(type='text', text=text))
            print(json.dumps(dict(method='session/update', params=dict(update=data))), flush=True)
        init = receive('initialize')
        assert init['params']['clientCapabilities'] == {}
        reply(init, agentCapabilities=dict(mcpCapabilities=dict(http=True)))
        auth = receive('authenticate')
        assert auth['params']['methodId'] == 'oauth'
        reply(auth)
        load = receive('session/load')
        assert load['params']['mcpServers'][0]['name'] == 'tools'
        update('history')
        if load['params']['sessionId'] == 'old':
            reply(load, sessionId='other')
            sys.exit(0)
        assert load['params']['sessionId'] == 'original'
        reply(load, configOptions=[dict(type='select',id='model',options=[dict(value='base')])])
        model = receive('session/set_model')
        assert model['params']['modelId'] == 'base-high'
        reply(model)
        turn = receive('session/prompt')
        assert turn['params']['sessionId'] == 'original'
        assert turn['params']['prompt'][0]['text'] == 'context\\n\\nhello'
        update('fresh')
        reply(turn, stopReason='end_turn')
        """
        var client = ACPClient(binaryFile: URL(fileURLWithPath: "/opt/agent"), args: ["acp"],
                               env: ["SCOPE": "selected"], id: .antigravity)
        client.sessionPolicy = .singleJob(mcpServers: [["type": "http", "name": "tools", "url": "https://example.org"]])
        client.authenticationMethodID = "oauth"
        client.processLauncher = .init { binary, args, environment, directory in
            #expect(binary == "/opt/agent" && args == ["acp"])
            #expect(environment == ["SCOPE": "selected"])
            return try ManagedProcess.launch(
                executable: "/usr/bin/python3", arguments: ["-c", script],
                environment: environment, workingDirectory: directory
            )
        }
        let thread = AgentThreadID()
        for key in ["old", "original", "original"] {
            let request = AgentSendRequest(
                threadID: thread, resumeSessionID: key, prompt: "hello",
                workingDirectory: FileManager.default.temporaryDirectory, model: "base-high", contextText: "context"
            )
            var text = ""
            var completed = false
            var rejected = false
            for await event in client.send(request) {
                switch event {
                case .failed(.acpSessionRestoreFailed): rejected = true
                case .failed(let error): Issue.record("\(error)")
                case .textDelta(let delta): text += delta
                case .turnEnded(let result): completed = !result.isError
                default: break
                }
            }
            #expect(rejected == (key == "old"))
            #expect(completed == (key == "original"))
            #expect(text == (key == "original" ? "fresh" : ""))
        }
    }
}
#endif
