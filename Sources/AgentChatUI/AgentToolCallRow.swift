import RxAgentCore
import SwiftUI

/// A group shares its latest action and the totals for successful edits.
struct AgentTransientGroupRow: View {
    let calls: [AgentToolCall]

    @State private var isExpanded = false
    @Environment(\.agentTheme) private var theme

    var body: some View {
        let changes = AgentToolChanges(calls)
        VStack(alignment: .leading, spacing: 10) {
            Button {
                withAnimation(.snappy(duration: 0.2)) { isExpanded.toggle() }
            } label: {
                HStack(spacing: 8) {
                    if calls.contains(where: \.isError) {
                        Image(systemName: "exclamationmark.circle").foregroundStyle(theme.danger)
                            .accessibilityLabel("Tool failed")
                    } else if calls.contains(where: { !$0.isComplete }) {
                        ProgressView().controlSize(.small)
                    } else {
                        Image(systemName: "eye.slash").frame(width: 18)
                    }
                    if let latest = calls.last {
                        Text(latest.actionTitle)
                            .foregroundStyle(theme.assistantText)
                            .truncationMode(.middle)
                    }
                    Text(calls.count == 1 ? "1 tool call" : "\(calls.count) tool calls")
                        .monospacedDigit()
                        .fixedSize()
                    Image(systemName: "chevron.down")
                        .font(.system(size: 10, weight: .medium))
                        .rotationEffect(.degrees(isExpanded ? 180 : 0))
                    if !changes.paths.isEmpty {
                        totals(changes)
                    }
                }
                .lineLimit(1)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(theme.secondaryText)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, 6)
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .accessibilityValue(isExpanded ? "Expanded" : "Collapsed")
            .accessibilityIdentifier("tool-calls-toggle")

            #if !os(iOS)
            if isExpanded { details }
            #endif
        }
        #if os(iOS)
        .sensoryFeedback(.selection, trigger: isExpanded)
        .sheet(isPresented: $isExpanded) {
            NavigationStack {
                ScrollView { details.padding() }
                    .navigationTitle("Tool Calls")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) {
                            Button("Done") { isExpanded = false }
                        }
                    }
            }
            .presentationDetents([.medium, .large])
        }
        #endif
    }

    private func totals(_ changes: AgentToolChanges) -> some View {
        let count = changes.paths.count
        return HStack(spacing: 6) {
            ViewThatFits(in: .horizontal) {
                Text(count == 1 ? "1 file changed" : "\(count) files changed").fixedSize()
                Text(count == 1 ? "1 file" : "\(count) files").fixedSize()
            }
            .font(.system(size: 12, weight: .medium))
            if changes.added > 0 {
                Text("+\(changes.added)")
                    .foregroundStyle(.green)
                    .accessibilityLabel("\(changes.added) lines added")
            }
            if changes.removed > 0 {
                Text("−\(changes.removed)")
                    .foregroundStyle(theme.danger)
                    .accessibilityLabel("\(changes.removed) lines removed")
            }
        }
        .font(.system(size: 11, weight: .semibold, design: .monospaced))
        .layoutPriority(1)
        .contentTransition(.numericText())
    }

    private var details: some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(calls) { call in
                AgentToolCallRow(call: call)
            }
        }
    }
}

private extension AgentToolCall {
    var summary: String? {
        if let path = AgentToolDiff.filePath(.object(input)) ?? input["changes"]?[0]?["path"]?.stringValue {
            return (path as NSString).lastPathComponent
        }
        if let count = input["todos"]?.arrayValue?.count { return "\(count) items" }
        for key in ["description", "command", "query", "pattern", "url", "title"] {
            if let value = input[key]?.stringValue, !value.isEmpty { return value }
        }
        return nil
    }

    var actionTitle: String {
        if let description = input["description"]?.stringValue, !description.isEmpty {
            return description
        }
        let action = name.components(separatedBy: "__").last ?? name
        guard let summary else { return action }
        return "\(action) \(summary)"
    }
}

/// Each call can be inspected independently. Edits open on their diff, other
/// tools initially show only their name, target and status.
struct AgentToolCallRow: View {
    let call: AgentToolCall

    @State private var expanded: Bool?
    @Environment(\.agentTheme) private var theme

    var body: some View {
        let diffs = AgentToolDiff.changes(in: call)
        let isExpanded = expanded ?? !diffs.isEmpty
        VStack(alignment: .leading, spacing: 0) {
            Button {
                withAnimation(.snappy(duration: 0.18)) { expanded = !isExpanded }
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: diffs.isEmpty ? call.category.systemImage : "pencil")
                        .foregroundStyle(theme.accent)
                        .frame(width: 16)
                    Text(call.name)
                        .fontWeight(.medium)
                        .foregroundStyle(theme.assistantText)
                        .truncationMode(.middle)
                    if let summary = call.summary {
                        Text(summary)
                            .font(theme.monoFont)
                            .truncationMode(.middle)
                    }
                    Spacer(minLength: 0)
                    statusIndicator
                    Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
                        .font(.system(size: 10, weight: .medium))
                }
                .font(.system(size: 12))
                .foregroundStyle(theme.secondaryText)
                .lineLimit(1)
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .accessibilityValue(isExpanded ? "Expanded" : "Collapsed")
            .accessibilityIdentifier("tool-call-\(call.name)")
            #if os(iOS)
            .sensoryFeedback(.selection, trigger: expanded)
            #endif

            if isExpanded {
                Divider().overlay(theme.toolBorder)
                detail(diffs)
                    .padding(10)
            }
        }
        .background(theme.toolChrome, in: .rect(cornerRadius: theme.cornerRadius))
        .overlay {
            RoundedRectangle(cornerRadius: theme.cornerRadius)
                .strokeBorder(theme.toolBorder, lineWidth: 1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private var statusIndicator: some View {
        if call.isError {
            Image(systemName: "xmark.circle.fill")
                .foregroundStyle(theme.danger)
                .accessibilityLabel("Failed")
        } else if call.isComplete {
            Image(systemName: "checkmark.circle")
                .foregroundStyle(.green)
                .accessibilityLabel("Completed")
        } else {
            ProgressView().controlSize(.small)
        }
    }

    private func detail(_ diffs: [AgentToolDiff]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            if !diffs.isEmpty {
                ForEach(diffs.indices, id: \.self) { index in
                    let diff = diffs[index]
                    if let path = diff.path, index == 0 || path != diffs[index - 1].path {
                        Text(path)
                            .foregroundStyle(theme.secondaryText)
                            .textSelection(.enabled)
                    }
                    AgentDiffView(lines: diff.lines)
                }
            } else if call.name.lowercased() == "todowrite" {
                ForEach(TodoExtractor.parse(todoWriteInput: call.input)) { todo in
                    AgentTodoRow(todo: todo)
                }
            } else if let command = call.input["command"]?.stringValue {
                Text("$ \(command)")
                    .textSelection(.enabled)
            } else {
                ForEach(call.input.keys.sorted(), id: \.self) { key in
                    if let value = call.input[key] {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(key).font(.caption.weight(.medium)).foregroundStyle(theme.secondaryText)
                            Text(value.stringValue ?? value.jsonString).textSelection(.enabled)
                        }
                    }
                }
            }
            if let result = call.result, !result.isEmpty {
                ScrollView([.horizontal, .vertical]) {
                    Text(result)
                        .foregroundStyle(call.isError ? theme.danger : theme.secondaryText)
                        .textSelection(.enabled)
                        .fixedSize()
                }
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxHeight: 220, alignment: .topLeading)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .foregroundStyle(theme.assistantText)
        .font(theme.monoFont)
    }
}

struct AgentDiffView: View {
    let lines: [AgentToolDiff.Line]
    @State private var showAll = false
    @Environment(\.agentTheme) private var theme

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(lines.indices.prefix(showAll ? lines.count : 60), id: \.self) { index in
                let line = lines[index]
                let color: Color = switch line.kind {
                case .removed: theme.danger
                case .added: .green
                case .context: .clear
                case .header: theme.accent
                }
                let prefix = line.kind == .removed ? "− " : line.kind == .added ? "+ " : "  "
                Text(verbatim: prefix + line.text)
                    .font(theme.monoFont)
                    .foregroundStyle(line.kind == .header ? theme.secondaryText : theme.assistantText)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(color.opacity(0.13))
                    .textSelection(.enabled)
            }
            if lines.count > 60 {
                Button(showAll ? "Show less" : "Show \(lines.count - 60) more lines") {
                    showAll.toggle()
                }
                .buttonStyle(.plain)
                .foregroundStyle(theme.accent)
                .padding(6)
            }
        }
        .clipShape(.rect(cornerRadius: 6))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("tool-diff")
    }
}

// MARK: - Todos

struct AgentTodoRow: View {
    let todo: TodoItem
    @Environment(\.agentTheme) private var theme

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: symbol)
                .font(.system(size: 11))
                .foregroundStyle(todo.status == .completed ? theme.accent : theme.secondaryText)
            Text(todo.status == .inProgress ? todo.activeForm : todo.content)
                .font(.callout)
                .foregroundStyle(theme.assistantText)
                .strikethrough(todo.status == .completed, color: theme.secondaryText)
            Spacer(minLength: 0)
        }
    }

    private var symbol: String {
        switch todo.status {
        case .completed: "checkmark.circle.fill"
        case .inProgress: "circle.dotted"
        case .pending: "circle"
        }
    }
}

/// The compact todo strip shown above the composer.
struct AgentTodoStrip: View {
    let todos: [TodoItem]
    @Environment(\.agentTheme) private var theme

    var body: some View {
        if let active = todos.first(where: { $0.status == .inProgress }) {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text(active.activeForm)
                    .font(.caption)
                    .foregroundStyle(theme.secondaryText)
                    .lineLimit(1)
                Spacer(minLength: 0)
                Text("\(completedCount)/\(todos.count)")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(theme.secondaryText)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
            // A floating pill, not a full-width bar: it sits over the transcript
            // just above the composer, so it must not read as a docked strip.
            .background {
                let shape = Capsule(style: .continuous)
                shape.fill(.ultraThinMaterial)
                    .overlay { shape.fill(theme.toolChrome.opacity(0.6)) }
                    .overlay { shape.strokeBorder(theme.toolBorder, lineWidth: 1) }
            }
            .clipShape(.capsule(style: .continuous))
            .shadow(color: .black.opacity(0.14), radius: 10, y: 3)
        }
    }

    private var completedCount: Int {
        todos.filter { $0.status == .completed }.count
    }
}
