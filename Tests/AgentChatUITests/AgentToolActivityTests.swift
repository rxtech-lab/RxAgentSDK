import Foundation
import RxAgentCore
import SwiftUI
import Testing
import ViewInspector
@testable import AgentChatUI

@MainActor
@Suite("Grouped tool activity")
struct AgentToolActivityTests {
    private let command = AgentToolCall(
        id: "shell", name: "Bash", input: ["command": .string("git status")],
        result: "ok", hasCompleteInput: true
    )
    private let edit = AgentToolCall(
        id: "edit", name: "Edit", input: [
            "file_path": .string("Sources/App.swift"),
            "old_string": .string("let a = 1\nlet b = 2\n"),
            "new_string": .string("let a = 1\nlet b = 3\n"),
        ], result: "Applied 1 edit.", hasCompleteInput: true
    )

    @Test("Mixed messages keep text, group adjacent calls by default and honor opt-out")
    func inlineGrouping() {
        let before = AgentBlock.text(id: UUID(), "Looking up the file.")
        let after = AgentBlock.text(id: UUID(), "Done.")
        let blocks: [AgentBlock] = [before, .toolCall(command), .text(id: UUID(), "\n"), .toolCall(edit), after]
        let grouped = AgentRenderBlock.make(blocks, collapse: EnvironmentValues().agentToolCallCollapse)
        #expect(grouped == [
            .text(before.id, "Looking up the file."),
            .group("group-shell", [command, edit]),
            .text(after.id, "Done."),
        ])
        let separate = AgentRenderBlock.make(blocks, collapse: .never)
        #expect(separate == [
            .text(before.id, "Looking up the file."), .call(command), .call(edit), .text(after.id, "Done."),
        ])
        #expect(AgentRenderBlock.make(blocks, collapse: .consecutive(minimum: 3)) == separate)
    }

    @Test("Reasoning and visible text separate calls")
    func boundaries() {
        let thinking = AgentBlock.thinking(id: UUID(), "Weighing options")
        let text = AgentBlock.text(id: UUID(), "Writing a change")
        let blocks: [AgentBlock] = [.toolCall(command), thinking, .toolCall(edit), text, .toolCall(command)]
        let rows = AgentRenderBlock.make(blocks, collapse: .consecutive())
        #expect(rows == [
            .call(command), .thinking(thinking.id, "Weighing options"), .call(edit),
            .text(text.id, "Writing a change"), .call(command),
        ])
    }

    @Test("Tool-only runs count calls across messages and preserve the group id as results arrive")
    func acrossMessages() throws {
        var pending = edit
        pending.result = nil
        let first = AgentMessage(role: .assistant, blocks: [.toolCall(command)])
        var last = AgentMessage(role: .assistant, blocks: [.toolCall(pending)])
        let rows = AgentTranscriptItem.items(for: [first, last], transientGroupMinSize: 2)
        #expect(rows.map(\.kind) == [.transientGroup([command, pending])])
        last.blocks = [.toolCall(edit)]
        let complete = AgentTranscriptItem.items(for: [first, last], transientGroupMinSize: 2)
        #expect(complete.map(\.id) == rows.map(\.id))
        #expect(complete.map(\.kind) == [.transientGroup([command, edit])])
        let multi = AgentMessage(role: .assistant, blocks: [.toolCall(command), .toolCall(edit)])
        #expect(AgentTranscriptItem.items(for: [multi], transientGroupMinSize: 2).map(\.kind) == complete.map(\.kind))
        last.error = "Turn failed"
        #expect(AgentTranscriptItem.items(for: [first, last], transientGroupMinSize: 2).count == 2)
    }

    @Test("Diff context, unchanged lines and trailing line breaks don't inflate totals")
    func editCounts() throws {
        let change = try #require(AgentToolDiff.changes(in: edit).first)
        #expect(change.lines.map(\.kind) == [.context, .removed, .added])
        var second = edit
        second.input["old_string"] = .string("A\nB\nC")
        second.input["new_string"] = .string("a\nB\nc\n")
        let middle = try #require(AgentToolDiff.changes(in: second).first)
        #expect(middle.lines.map(\.kind) == [.removed, .added, .context, .removed, .added])
        let totals = AgentToolChanges([command, edit, second])
        #expect(totals.paths == ["Sources/App.swift"])
        #expect(totals.added == 3)
        #expect(totals.removed == 3)
    }

    @Test("Failed or pending calls retain the proposed diff but contribute no applied changes")
    func proposedEdits() {
        var pending = edit
        pending.result = nil
        var failed = edit
        failed.isError = true
        #expect(!AgentToolDiff.changes(in: failed).isEmpty)
        #expect(!AgentToolDiff.changes(in: pending).isEmpty)
        #expect(AgentToolChanges([pending, failed]) == AgentToolChanges([]))
    }

    @Test("Codex unified diffs ignore headers but preserve blank and marker-prefixed lines in a hunk")
    func codexDiff() throws {
        var multiple = edit
        multiple.input = ["changes": .array([
            .object(["path": .string("a"), "diff": .string("--- a\n+++ a\n@@ -1 +1 @@\n---old\n+++new\n+\n")]),
            .object(["path": .string("b"), "diff": .string("first\nsecond\n")]),
        ])]
        let hunks = AgentToolDiff.changes(in: multiple)
        #expect(hunks.map(\.path) == ["a", "b"])
        let first = try #require(hunks.first)
        #expect(first.lines.map(\.kind) == [.header, .header, .header, .removed, .added, .added])
        let totals = AgentToolChanges([multiple])
        #expect(totals.paths == ["a", "b"])
        #expect(totals.added == 4)
        #expect(totals.removed == 1)
    }

    @Test("MultiEdit accepts the parent path and an ACP path override")
    func multiEdit() {
        var call = edit
        call.name = "MultiEdit"
        call.input = [
            "file_path": .string("one"),
            "edits": .array([
                .object(["old_string": .string("a"), "new_string": .string("b")]),
                .object(["old_string": .string(""), "new_string": .string("c"), "file_path": .string("two")]),
            ]),
        ]
        let changes = AgentToolChanges([call])
        #expect(changes.paths == ["one", "two"])
        #expect(changes.added == 2)
        #expect(changes.removed == 1)
    }

    @Test("Harness tools use camel case and multi-file patch envelopes")
    func harnessEdits() {
        var call = edit
        call.input = ["path": .string("a"), "oldString": .string("old"), "newString": .string("new")]
        let patch = AgentToolCall(id: "p", name: "patch", input: [
            "patchText": .string("*** Begin Patch\n*** Add File: b\n+new\n*** Update File: c\n@@\n-before\n+after\n*** End Patch"),
        ], result: "ok", hasCompleteInput: true)
        let changes = AgentToolChanges([call, patch])
        #expect(changes.paths == ["a", "b", "c"])
        #expect(changes.added == 3)
        #expect(changes.removed == 2)
    }

    @Test("The summary hides individual calls and the edit detail opens on its diff")
    func summaryAndDetails() throws {
        let group = AgentTransientGroupRow(calls: [command, edit])
        let buttons = try group.inspect().findAll(ViewType.Button.self)
        #expect(try buttons.map { try $0.accessibilityIdentifier() } == ["tool-calls-toggle"])
        let titles = try group.inspect().findAll(ViewType.Text.self).compactMap { try? $0.string() }
        #expect(titles.contains("2 tool calls"))
        #expect(titles.contains("+1"))
        #expect(titles.contains("−1"))
        let row = AgentToolCallRow(call: edit)
        let diff = try row.inspect().find(AgentDiffView.self).actualView()
        #expect(diff.lines.map(\.text) == ["let a = 1", "let b = 2", "let b = 3"])
    }
}
