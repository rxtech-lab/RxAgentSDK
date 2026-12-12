import Foundation
import RxAgentCore
import Testing
@testable import RxAgentContext

@MainActor
@Suite("Agent client replacement")
struct AgentReplacementTests {
    private struct AccountClient: AgentClient {
        let sessionScope: String?
        let id: AgentClientID = "first"
        let displayName = "Account"
        let provider = AgentProvider.claudeCode
        let capabilities = AgentCapabilities.claudeCodeDefaults

        func send(_ request: AgentSendRequest) -> AsyncStream<AgentEvent> {
            AsyncStream { $0.finish() }
        }
        func cancel(turn: UUID) async {}
    }

    private var first: PreviewAgentClient { PreviewAgentClient(id: "first", displayName: "First") }
    private var second: PreviewAgentClient { PreviewAgentClient(id: "second", displayName: "Second") }

    @Test func replacingASelectedClientRetainsThreadAndSelection() {
        let agent = Agent(clients: [first, second])
        agent.select("second")
        agent.model = "selected-model"
        let threadID = agent.thread.id
        agent.thread.appendUserMessage("Keep this message")
        let updated = PreviewAgentClient(id: "second", displayName: "Updated")
        #expect(agent.replaceClients([first, updated]))
        #expect(agent.activeClientID == "second")
        #expect(agent.activeClient.displayName == "Updated")
        #expect(agent.model == "selected-model")
        #expect(agent.thread.id == threadID)
        #expect(agent.thread.messages.first?.plainText == "Keep this message")
    }

    @Test func removingSelectionResetsClientOptions() {
        let agent = Agent(clients: [first, second])
        agent.model = "old-model"
        agent.effort = "high"
        #expect(agent.replaceClients([second]))
        #expect(agent.activeClientID == "second")
        #expect(agent.model == nil)
        #expect(agent.effort == nil)
    }

    @Test func invalidListsAreRejectedWithoutMutatingSelection() {
        let agent = Agent(clients: [first, second])
        agent.select("second")
        #expect(!agent.replaceClients([]))
        #expect(!agent.replaceClients([first, first]))
        #expect(agent.clients.map(\.id) == [first.id, second.id])
        #expect(agent.activeClientID == "second")
    }

    @Test func runningAndQueuedTurnsKeepTheirOriginalClient() async {
        let agent = Agent(clients: [first])
        agent.send("first prompt")
        #expect(!agent.replaceClients([second]))
        agent.send("next prompt")
        #expect(!agent.replaceClients([second]))
        #expect(agent.queuedTurns.map(\.text) == ["next prompt"])
        #expect(agent.activeClientID == first.id)
        await agent.shutdown()
    }

    @Test func switchingAccountsStartsFreshAndRejectsPreviousHistory() {
        let work = AccountClient(sessionScope: "work")
        let personal = AccountClient(sessionScope: "personal")
        let agent = Agent(clients: [work, second])
        let original = agent.thread
        original.load(messages: [], nativeSessionIDs: [work.id: "work-session"], sessionScopes: [work.id: "work"])
        original.appendUserMessage("private")
        agent.model = "work-only"
        #expect(agent.replaceClients([work, second]))
        #expect(agent.thread === original)
        #expect(agent.replaceClients([personal, second]))
        #expect(agent.thread !== original)
        #expect(agent.thread.messages.isEmpty)
        #expect(agent.thread.nativeSessionIDs.isEmpty)
        #expect(agent.model == nil)
        #expect(agent.activeClientID == work.id)
        agent.resume(original)
        #expect(agent.lastError != nil)
        #expect(agent.thread !== original)
        #expect(agent.replaceClients([work, second]))
        agent.resume(original)
        #expect(agent.lastError == nil)
        #expect(agent.thread.resumeID(for: work.id) == "work-session")
    }

    @Test func interruptedTurnBindsAccountBeforeSessionIsKnown() async {
        let agent = Agent(clients: [AccountClient(sessionScope: "work")])
        agent.send("private prompt")
        agent.stop()
        let previous = agent.thread
        #expect(previous.nativeSessionIDs.isEmpty)
        #expect(previous.sessionScopes[first.id] == "work")
        #expect(agent.replaceClients([first]))
        #expect(agent.thread !== previous)
        #expect(agent.thread.messages.isEmpty)
        await agent.shutdown()
    }

    @Test func directLoadOfDefaultSessionIsRejectedBeforeNamedAccountSend() {
        let agent = Agent(clients: [AccountClient(sessionScope: "work")])
        agent.thread.load(messages: [], nativeSessionIDs: [first.id: "legacy"])
        agent.send("must not start")
        #expect(!agent.phase.isBusy)
        #expect(agent.thread.messages.isEmpty)
        #expect(agent.lastError != nil)
    }
}
