#if os(macOS) || os(Linux)
import Foundation
import Testing
import RxAgentCore
import RxAgentProcess
@testable import RxAgentClients

/// A child that swallows stdin, so writes succeed until stdin is closed.
private func reader() throws -> ManagedProcess {
    try ManagedProcess.launch(
        executable: "/bin/sh",
        arguments: ["-c", "cat > /dev/null"],
        environment: ProcessInfo.processInfo.environment,
        workingDirectory: "/tmp"
    )
}

private func prompt() -> [String: Any] { ClaudeCodeClient.userFrame(content: [["type": "text", "text": "hi"]]) }

@Suite("Steering")
struct SteeringTests {

    @Test("Claude and Codex advertise steering; ACP does not")
    func capabilities() {
        #expect(AgentCapabilities.claudeCodeDefaults.contains(.steering))
        #expect(AgentCapabilities.codexDefaults.contains(.steering))
        #expect(!AgentCapabilities.acpDefaults.contains(.steering))
    }

    @Test("Claude asks the CLI to echo user input")
    func replayArgument() throws {
        let request = AgentSendRequest(threadID: AgentThreadID(), prompt: "hi", workingDirectory: URL(filePath: "/tmp"))
        let files = try ClaudeTurnFiles(request: request, preapprovedTools: [])
        defer { files.cleanUp() }
        #expect(ClaudeCodeClient().buildArguments(request: request, files: files).contains("--replay-user-messages"))
    }

    @Test("An echoed user frame reports the accepted text")
    func replayDecodes() {
        var decoder = ClaudeWireDecoder()
        let events = decoder.decode(line: #"{"type":"user","isReplay":true,"message":{"role":"user","content":[{"type":"text","text":"also run tests"}]}}"#)
        guard case .userInputAccepted(let text) = events.first else {
            Issue.record("expected userInputAccepted, got \(events)")
            return
        }
        #expect(text == "also run tests")
        #expect(decoder.replayedUserMessages == 1)
    }

    @Test("A Claude steer is written while stdin is open")
    func claudeSteerAccepted() async throws {
        let runtime = ClaudeRuntime()
        let turn = UUID()
        let process = try reader()
        #expect(await runtime.register(turnID: turn, process: process))
        try await runtime.write(turnID: turn, userMessage: prompt())

        #expect(await runtime.steer(turnID: turn, userMessage: prompt()))
        await runtime.cancel(turnID: turn)
    }

    @Test("Stdin stays open at a result while a steer is still unread")
    func claudeKeepsStdinForPendingSteer() async throws {
        let runtime = ClaudeRuntime()
        let turn = UUID()
        let process = try reader()
        #expect(await runtime.register(turnID: turn, process: process))
        try await runtime.write(turnID: turn, userMessage: prompt())
        #expect(await runtime.steer(turnID: turn, userMessage: prompt()))

        // Only the prompt was echoed: the steer is pending, so stdin stays open.
        await runtime.closeStdinIfIdle(turnID: turn, replayedUserMessages: 1)
        #expect(await runtime.steer(turnID: turn, userMessage: prompt()))

        // Everything echoed: stdin closes and later steers are declined.
        await runtime.closeStdinIfIdle(turnID: turn, replayedUserMessages: 3)
        #expect(await runtime.steer(turnID: turn, userMessage: prompt()) == false)
        await runtime.cancel(turnID: turn)
    }

    @Test("A CLI that never echoes is treated as caught up")
    func claudeClosesWithoutReplays() async throws {
        let runtime = ClaudeRuntime()
        let turn = UUID()
        let process = try reader()
        #expect(await runtime.register(turnID: turn, process: process))
        try await runtime.write(turnID: turn, userMessage: prompt())
        #expect(await runtime.steer(turnID: turn, userMessage: prompt()))

        await runtime.closeStdinIfIdle(turnID: turn, replayedUserMessages: 0)
        #expect(await runtime.steer(turnID: turn, userMessage: prompt()) == false)
        await runtime.cancel(turnID: turn)
    }

    @Test("Steering an unknown or cancelled turn is declined")
    func steerDeclined() async throws {
        #expect(await ClaudeCodeClient().steer(turn: UUID(), prompt: "x", attachments: []) == false)
        #expect(await CodexClient().steer(turn: UUID(), prompt: "x", attachments: []) == false)

        let runtime = ClaudeRuntime()
        let turn = UUID()
        let process = try reader()
        #expect(await runtime.register(turnID: turn, process: process))
        try await runtime.write(turnID: turn, userMessage: prompt())
        await runtime.cancel(turnID: turn)
        #expect(await runtime.steer(turnID: turn, userMessage: prompt()) == false)
    }

    @Test("Codex steers target the live native turn until it ends")
    func codexSteerTarget() async {
        let (_, continuation) = AsyncStream<AgentEvent>.makeStream()
        let decoder = CodexTurnDecoder(
            turnID: UUID(), continuation: continuation,
            permissions: AllowAllPermissions(), permissionMode: .default, clientID: .codex
        )
        #expect(await decoder.steerTarget() == nil)

        await decoder.recordThreadID("thread-1")
        await decoder.handleNotification(method: "turn/started", params: .object([
            "turn": .object(["id": .string("turn-7")]),
        ]))
        let target = await decoder.steerTarget()
        #expect(target?.threadID == "thread-1")
        #expect(target?.turnID == "turn-7")

        // `turn/start`'s result never overrides the id the notification reported.
        await decoder.recordNativeTurnID("other")
        #expect(await decoder.steerTarget()?.turnID == "turn-7")

        await decoder.handleNotification(method: "turn/completed", params: .object([:]))
        #expect(await decoder.steerTarget() == nil)
    }

    @Test("Codex steer input carries text and images")
    func codexInput() {
        let input = CodexClient.turnInput(
            prompt: "look",
            attachments: [AgentAttachment(kind: .image(Data([1]), mimeType: "image/png"))]
        )
        #expect(input.arrayValue?.count == 2)
        #expect(input.arrayValue?.first?["text"]?.stringValue == "look")
        #expect(input.arrayValue?.last?["type"]?.stringValue == "image")
    }
}
#endif
