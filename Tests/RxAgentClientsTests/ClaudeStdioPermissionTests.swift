#if os(macOS) || os(Linux)
import Foundation
import Testing
import RxAgentCore
import RxAgentProcess
@testable import RxAgentClients

struct ClaudeStdioPermissionTests {
    @Test("A supervised Claude turn fails when stdout closes without a result")
    func missingResult() async {
        var client = ClaudeCodeClient(binaryPath: "/isolated/claude")
        client.processLauncher = .init { _, _, _, directory in
            try ManagedProcess.launch(
                executable: "/bin/sh", arguments: ["-c", "read -r prompt; exec 1>&-; exec /bin/sleep 8"],
                environment: [:], workingDirectory: directory)
        }
        client.usesStdioPermissions = true
        let request = AgentSendRequest(
            threadID: AgentThreadID(), prompt: "test", workingDirectory: FileManager.default.temporaryDirectory)
        var failures = [Int32]()
        for await event in client.send(request) {
            if case .failed(.processExited(let code, _)) = event { failures.append(code) }
        }
        #expect(failures.count == 1)
        #expect(failures.first != 0)
    }

    private actor Resolver: PermissionResolving {
        var requests = [PermissionRequest]()

        func resolve(_ request: PermissionRequest) async -> PermissionDecision {
            requests.append(request)
            return request.toolName == "Edit" ? .deny : .allow
        }
    }

    @Test("A supervised Claude process receives scoped credentials and one-shot stdio decisions")
    func stdio() async {
        let script = """
        import json, signal, sys
        signal.alarm(10)
        args = sys.argv[1:]
        assert args[args.index('--permission-prompt-tool') + 1] == 'stdio'
        assert '--settings' not in args and '--allowedTools' not in args
        assert json.loads(input())['type'] == 'user'
        def send(**payload):
            print(json.dumps(payload), flush=True)
        send(type='system', subtype='init', session_id='abc')
        for name in ['Bash', 'Edit', 'AskUserQuestion', 'Blocked', 'Unsupported']:
            subtype = 'unsupported' if name == 'Unsupported' else 'can_use_tool'
            payload = {'command': 'echo hello', 'flags': [1, False]}
            send(type='control_request', request_id=name,
                 request=dict(subtype=subtype, tool_name=name, input=payload))
            result = json.loads(input())
            assert result['type'] == 'control_response'
            response = result['response']
            assert response['subtype'] == 'success' and response['request_id'] == name
            decision = response['response']
            if name == 'Bash':
                assert decision == {'behavior': 'allow', 'updatedInput': payload}
            else:
                assert decision['behavior'] == 'deny'
        send(type='assistant', message=dict(content=[dict(type='text', text='checked')]))
        send(type='result', is_error=False)
        """
        var client = ClaudeCodeClient(binaryPath: "/isolated/claude", environment: ["SCOPE": "selected"])
        client.processLauncher = .init { binary, args, environment, directory in
            #expect(binary == "/isolated/claude")
            #expect(environment == ["SCOPE": "selected"])
            return try ManagedProcess.launch(
                executable: "/usr/bin/python3", arguments: ["-c", script] + args,
                environment: environment, workingDirectory: directory
            )
        }
        client.usesStdioPermissions = true
        let resolver = Resolver()
        let request = AgentSendRequest(
            threadID: AgentThreadID(), prompt: "test", workingDirectory: FileManager.default.temporaryDirectory,
            permissions: resolver, disallowedTools: ["Blocked"]
        )
        var text = ""
        var result: TurnResult?
        for await event in client.send(request) {
            switch event {
            case .failed(let error): Issue.record("\(error)")
            case .textDelta(let value): text += value
            case .turnEnded(let turn): result = turn
            default: break
            }
        }
        let requests = await resolver.requests
        #expect(requests.map(\.toolName) == ["Bash", "Edit"])
        #expect(requests.first?.threadID == request.threadID)
        #expect(requests.first?.command == "echo hello")
        #expect(text == "checked")
        #expect(result?.nativeSessionID == "abc")
        #expect(result?.isError == false)
    }
}
#endif
