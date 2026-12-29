#if os(macOS) || os(Linux)
import Foundation
import RxAgentCore
import RxAgentProcess
import Testing
@testable import RxAgentClients

struct CodexHostTests {
    private actor Decisions: PermissionResolving {
        var requests: [PermissionRequest] = []

        func resolve(_ request: PermissionRequest) async -> PermissionDecision {
            requests.append(request)
            return request.toolName == "Bash" ? .allowAndSetMode(newMode: .bypassPermissions) : .deny
        }
    }

    /// A short-lived app-server, including the case where EOF races turn/completed.
    private static let server = """
    import json, os, signal, sys
    signal.alarm(10)
    def send(**payload):
        print(json.dumps(payload), flush=True)
    def receive(method):
        request = json.loads(input())
        assert request['method'] == method
        return request
    isolated, mode = sys.argv[1:3]
    assert os.environ['ACCOUNT'] == 'selected'
    send(id=receive('initialize')['id'], result={})
    receive('initialized')
    policy, sandbox, turn_sandbox = ('untrusted', 'danger-full-access', 'dangerFullAccess') if isolated == 'yes' else ('on-request', 'workspace-write', 'workspaceWrite')
    reviewer = 'auto_review' if isolated == 'yes' else 'user'
    resume = mode in ['resume', 'mismatch']
    thread = receive('thread/resume' if resume else 'thread/start')
    params = thread['params']
    assert params.get('threadId') == ('session' if resume else None)
    assert params['approvalPolicy'] == policy and params['approvalsReviewer'] == reviewer
    assert params['sandbox'] == sandbox and params['developerInstructions'] == 'job rules'
    if mode == 'missing':
        send(id=thread['id'], result=dict(id='response-id'))
        sys.exit()
    send(id=thread['id'], result=dict(thread=dict(id='other' if mode == 'mismatch' else 'session')))
    if resume:
        update = receive('thread/inject_items')
        assert update['params']['threadId'] == 'session'
        assert update['params']['items'][0]['content'][0]['text'].endswith('job rules')
        send(id=update['id'], result={})
    turn = receive('turn/start')
    params = turn['params']
    assert params['threadId'] == 'session' and params['model'] == 'selected-model'
    assert params['input'][0]['text'] == 'user text'
    assert params['approvalPolicy'] == policy and params['approvalsReviewer'] == reviewer
    assert params['sandboxPolicy']['type'] == turn_sandbox
    send(id=turn['id'], result=dict(turn=dict(id='turn', status='inProgress')))
    send(method='item/agentMessage/delta', params=dict(delta='ready'))
    if mode == 'eof':
        sys.exit()
    if mode == 'failed':
        send(method='turn/completed', params=dict(turn=dict(status='failed')))
        sys.exit()
    for index, (method, decision) in enumerate([
        ('item/commandExecution/requestApproval', 'accept'),
        ('item/fileChange/requestApproval', 'decline'),
        ('item/permissions/requestApproval', None),
        ('item/tool/requestUserInput', None)
    ]):
        params = dict(command='check') if index == 0 else dict(reason='change')
        send(id=index+10, method=method, params=params)
        response = json.loads(input())
        assert response['id'] == index+10
        if decision:
            assert response['result']['decision'] == decision
        else:
            assert response['error']['code'] == -32601
    send(method='item/started', params=dict(item=dict(type='commandExecution', id='tool', command='check')))
    send(method='item/completed', params=dict(item=dict(type='commandExecution', id='tool', exitCode=1, aggregatedOutput='failed')))
    send(method='turn/completed', params=dict(turn=dict(status='completed')))
    """

    @Test(arguments: [true, false], ["start", "resume", "missing", "mismatch", "eof", "failed"])
    func supervisedTurn(isolated: Bool, mode: String) async {
        var client = CodexClient(
            binaryPath: "/job/codex",
            approvalPolicy: isolated ? .untrusted : .onRequest,
            sandbox: isolated ? .dangerFullAccess : .workspaceWrite,
            configOverrides: ["mcp_servers.notes.command=\"notes\""],
            environment: ["ACCOUNT": "selected"]
        )
        client.processLauncher = .init { binary, args, environment, directory in
            #expect(binary == "/job/codex")
            #expect(args == ["app-server", "--listen", "stdio://", "-c", "mcp_servers.notes.command=\"notes\""])
            #expect(environment == ["ACCOUNT": "selected"])
            return try ManagedProcess.launch(
                executable: "/usr/bin/python3", arguments: ["-c", Self.server, isolated ? "yes" : "no", mode],
                environment: environment, workingDirectory: directory
            )
        }
        let decisions = Decisions()
        let request = AgentSendRequest(
            threadID: AgentThreadID(), resumeSessionID: ["resume", "mismatch"].contains(mode) ? "session" : nil,
            prompt: "user text", workingDirectory: FileManager.default.temporaryDirectory, model: "selected-model",
            permissionMode: isolated ? .auto : .bypassPermissions, contextText: "job rules", permissions: decisions
        )
        var session: String?
        var text = ""
        var failures = [AgentError]()
        var finished = false
        var failedTool = false
        for await event in client.send(request) {
            switch event {
            case .sessionStarted(let start): session = start.nativeSessionID
            case .textDelta(let delta): text += delta
            case .toolCallResult(let id, let result, let isError):
                failedTool = id == "tool" && isError && result == "failed"
            case .turnEnded(let turn): finished = !turn.isError && turn.nativeSessionID == "session"
            case .failed(let error): failures.append(error)
            default: break
            }
        }
        let requests = await decisions.requests
        if mode == "start" || mode == "resume" {
            #expect(failures.isEmpty)
            #expect(finished && failedTool)
            #expect(requests.map(\.toolName) == ["Bash", "Edit"])
            #expect(requests.allSatisfy { $0.mode == .default && $0.threadID == request.threadID })
        } else {
            #expect(failures.count == 1)
            #expect(!finished)
            #expect(requests.isEmpty)
        }
        let rejected = mode == "mismatch" || mode == "missing"
        #expect(session == (rejected ? nil : "session"))
        #expect(text == (rejected ? "" : "ready"))
    }
}
#endif
