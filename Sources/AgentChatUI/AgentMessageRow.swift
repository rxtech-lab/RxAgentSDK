import AgentMarkdownUI
import RxAgentCore
import SwiftUI

/// One transcript row: a user bubble, an assistant response, or a collapsed
/// group of transient tool calls.
public struct AgentMessageRow: View {
    private let item: AgentTranscriptItem

    public init(item: AgentTranscriptItem) {
        self.item = item
    }

    public var body: some View {
        switch item.kind {
        case .message(let message):
            AgentMessageBubble(message: message)
        case .transientGroup(let calls):
            AgentTransientGroupRow(calls: calls)
        case .accessory:
            EmptyView()
        }
    }
}

// MARK: - Bubble

struct AgentMessageBubble: View {
    let message: AgentMessage
    @Environment(\.agentToolCallCollapse) private var collapse
    @Environment(\.agentTheme) private var theme

    var body: some View {
        switch message.role {
        case .user:
            userBubble
        case .assistant, .system:
            assistantContent
        }
    }

    private var userBubble: some View {
        HStack {
            Spacer(minLength: 40)
            VStack(alignment: .trailing, spacing: 6) {
                // Hug the text so short messages get a short bubble; long ones still wrap at the row width.
                MarkdownView(text: message.plainText, style: userMarkdown, expandsHorizontally: false)
                    .textSelection(.enabled)
                if !message.attachments.isEmpty {
                    attachmentChips
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .background(theme.userBubble, in: .rect(cornerRadius: theme.cornerRadius))
        }
    }

    private var userMarkdown: MarkdownStyle {
        var style = theme.markdown
        style.bodyColor = theme.userText
        style.codeTextColor = theme.userText
        return style
    }

    private var attachmentChips: some View {
        HStack(spacing: 6) {
            ForEach(message.attachments) { attachment in
                AgentAttachmentPreview(attachment: attachment)
                    .foregroundStyle(theme.userText)
            }
        }
    }

    private var assistantContent: some View {
        let renderBlocks = AgentRenderBlock.make(message.blocks, collapse: collapse)
        return VStack(alignment: .leading, spacing: 10) {
            ForEach(renderBlocks, id: \.id) { block in
                switch block {
                case .text(_, let text):
                    MarkdownView(
                        text: text,
                        showsTrailingCursor: message.isStreaming && block.id == renderBlocks.last?.id,
                        style: theme.markdown,
                        fadeNewText: message.isStreaming
                    )
                    .textSelection(.enabled)

                case .thinking(_, let text):
                    AgentThinkingBlock(text: text, isStreaming: message.isStreaming)

                case .call(let call):
                    AgentToolCallRow(call: call)

                case .group(_, let calls):
                    AgentTransientGroupRow(calls: calls)
                }
            }

            if let error = message.error {
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .font(.callout)
                    .foregroundStyle(theme.danger)
                    .textSelection(.enabled)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

// Codex streams many calls inside a single message, while other providers can
// emit one assistant message per call. Leave the underlying transcript intact.
nonisolated enum AgentRenderBlock: Identifiable, Equatable {
    case text(String, String)
    case thinking(String, String)
    case call(AgentToolCall)
    case group(String, [AgentToolCall])

    var id: String {
        switch self {
        case .text(let id, _), .thinking(let id, _), .group(let id, _): id
        case .call(let call): "tool-\(call.id)"
        }
    }

    static func make(_ blocks: [AgentBlock], collapse: AgentToolCallCollapse) -> [Self] {
        var result: [Self] = []
        var calls: [AgentToolCall] = []

        func flush() {
            guard let first = calls.first else { return }
            if let minimum = collapse.minimumRun, calls.count >= minimum {
                result.append(.group("group-\(first.id)", calls))
            } else {
                result += calls.map(Self.call)
            }
            calls = []
        }

        for block in blocks {
            switch block {
            case .toolCall(let call):
                calls.append(call)
            case .text(_, let text):
                if !calls.isEmpty, text.allSatisfy(\.isWhitespace) { continue }
                flush()
                if case .text(let id, let previous) = result.last {
                    result[result.count - 1] = .text(id, previous + text)
                } else {
                    result.append(.text(block.id, text))
                }
            case .thinking(_, let text):
                guard !text.allSatisfy(\.isWhitespace) else { continue }
                flush()
                result.append(.thinking(block.id, text))
            }
        }
        flush()
        return result
    }
}

// MARK: - Thinking

struct AgentThinkingBlock: View {
    let text: String
    let isStreaming: Bool

    @State private var isExpanded = false
    @Environment(\.agentTheme) private var theme

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button {
                withAnimation(.snappy(duration: 0.18)) { isExpanded.toggle() }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                        .font(.system(size: 9, weight: .semibold))
                    Image(systemName: "brain")
                        .font(.system(size: 10))
                    Text(isStreaming ? "Thinking…" : "Thought process")
                        .font(.caption)
                }
                .foregroundStyle(theme.secondaryText)
            }
            .buttonStyle(.plain)

            if isExpanded {
                Text(text)
                    .font(.callout)
                    .foregroundStyle(theme.secondaryText)
                    .textSelection(.enabled)
                    .padding(.leading, 16)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
