#if os(macOS) || os(Linux)
import Foundation
import Testing
import RxAgentCore
@testable import RxAgentClients

struct ProviderParityTests {
    @Test func catalogMetadata() throws {
        let line = #"{"type":"control_response","response":{"request_id":"rxagent-models","response":{"models":[{"value":"a","supportsFastMode":true,"supportedEffortLevels":["low"]},{"value":"b","supportsEffort":false}]}}}"#
        let models = try #require(ClaudeModelList.models(fromLine: line))
        #expect(models.first?.fastModeDefault == false)
        #expect(models.first?.reasoningLevels?.map(\.id) == ["low"])
        #expect(models.last?.reasoningLevels == [])
        #expect(models.last?.fastModeDefault == nil)
        let page = try #require(JSONValue(jsonString: #"{"data":[{"id":"a","supportedReasoningEfforts":[{"reasoningEffort":"high"}]},{"id":"b"}]}"#))
        let extra = try #require(JSONValue(jsonString: #"{"models":[{"slug":"a","service_tiers":[{"id":"priority"}],"default_service_tier":"priority"},{"slug":"b","additional_speed_tiers":["fast"],"supported_reasoning_levels":[{"effort":"low"}]},{"slug":"other"}]}"#))
        let options = CodexModelList.enrich(CodexModelList.page(fromResult: page).models, catalog: extra)
        #expect(options.map(\.fastModeDefault) == [true, false])
        #expect(options.map { $0.reasoningLevels?.first?.id } == ["high", "low"])
    }

    @Test(arguments: [true, false, nil] as [Bool?])
    func speed(_ fast: Bool?) async throws {
        let request = AgentSendRequest(threadID: AgentThreadID(), prompt: "hi",
            workingDirectory: FileManager.default.temporaryDirectory, fastMode: fast)
        let params = CodexClient().turnParams(request, threadID: "id")
        #expect(params["serviceTierForTurn"]?.stringValue == fast.map { $0 ? "priority" : "default" })
        let files = try ClaudeTurnFiles(request: request, preapprovedTools: [])
        defer { files.cleanUp() }
        try await files.stageHooks(request: request)
        let path = try #require(files.hookSettingsPath)
        let settings = try JSONDecoder().decode(JSONValue.self, from: Data(contentsOf: URL(filePath: path)))
        #expect(settings["hooks"] != nil)
        #expect(settings["fastMode"]?.boolValue == fast)
    }

    @Test(arguments: ["rpc", "overlap", "reject"])
    func steer(_ mode: String) async throws {
        let script = """
        import json, sys, time, signal
        signal.alarm(10)
        def send(i, result):
            print(json.dumps(dict(jsonrpc='2.0', id=i, result=result)), flush=True)
        for line in sys.stdin:
            req = json.loads(line)
            if 'id' not in req: continue
            i, method = req['id'], req['method']
            if method == 'initialize':
                send(i, dict(protocolVersion=1, agentInfo=dict(name='@agentclientprotocol/codex-acp',version='2.4.0'),
                             _meta=dict(steering=dict(supported=True))))
            elif method == 'session/new': send(i, dict(sessionId='one'))
            elif method in ['session/prompt','_session/steering']:
                p = req['params']
                if p['prompt'][0]['text'] == 'first':
                    original = i
                    continue
                assert p['sessionId'] == 'one' and p['prompt'][1]['text'] == 'extra'
                if sys.argv[1] == 'overlap':
                    assert method == 'session/prompt'
                    send(original, dict(stopReason='end_turn'))
                    time.sleep(0.35)
                    send(i, dict(stopReason='end_turn'))
                else:
                    assert method == '_session/steering' and p['_meta']['steering']['idleBehavior'] == 'promptRequired'
                    send(i, dict(outcome='promptRequired' if sys.argv[1]=='reject' else 'injected'))
                    send(original, dict(stopReason='end_turn'))
            else: send(i,{})
        """
        let client = ACPClient(command: "/usr/bin/python3", args: ["-c", script, mode],
            displayName: "Fixture", id: mode == "overlap" ? .antigravity : .acp("fixture"))
        let request = AgentSendRequest(threadID: AgentThreadID(), prompt: "first",
                                       workingDirectory: FileManager.default.temporaryDirectory)
        var sent = false
        for await event in client.send(request) {
            if case .failed(let error) = event { Issue.record("\(error)") }
            if case .sessionStarted = event {
                for _ in 0..<100 {
                    if await client.canSteer(turn: request.turnID) { break }
                    try await Task.sleep(for: .milliseconds(10))
                }
                let result = await client.steerOutcome(turn: request.turnID, prompt: "second",
                                                       attachments: [.init(kind: .text("extra"))])
                #expect(result == (mode == "reject" ? .declined : .injected))
                sent = true
            }
        }
        #expect(sent)
        #expect(await client.canSteer(turn: request.turnID) == false)
        await client.endSession(thread: request.threadID)
    }
}
#endif
