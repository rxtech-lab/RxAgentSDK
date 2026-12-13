import os
import RxAgentContext
import RxAgentCore
import SwiftUI
import UniformTypeIdentifiers
#if os(macOS)
import AppKit
#endif

/// The input area: text, attachments, completions, queued turns, send / stop.
///
/// The behaviours that matter, and why:
///
/// - **Enter sends, Shift+Enter inserts a newline.** Chat conventions, not text
///   editor conventions — this is a message box.
/// - **↑ walks back through what you already asked**, but only from an empty
///   draft, so it never eats a real cursor move.
/// - **Typing while a turn runs queues rather than interrupting.** `Agent.send`
///   handles that; the strip here is how the queue becomes visible and editable.
/// - **Completion popups float above the field** instead of pushing the
///   transcript around.
///
/// Supply an agent for the built-in client, model, thinking, and permission
/// controls. Standalone hosts can supply just their own accessories.
public struct AgentComposer<Accessories: View>: View {
    @Binding private var text: String
    private let agent: Agent?
    private let attachments: [AgentAttachment]
    private let isStreaming: Bool
    private let placeholder: String
    private let completions: [AgentCompletionSource]
    private let queuedTurns: [Agent.QueuedTurn]
    private let history: [String]
    private let onSend: () -> Void
    private let onStop: () -> Void
    private let onAddAttachments: (@MainActor ([AgentAttachment]) -> Void)?
    private let onRemoveAttachment: ((AgentAttachment) -> Void)?
    private let onRemoveQueuedTurn: ((UUID) -> Void)?
    private let onSendQueuedTurnNow: ((UUID) -> Void)?
    private let onMergeQueuedTurns: (() -> Void)?
    private let onDropFiles: (@MainActor ([URL]) -> Bool)?
    private let accessories: Accessories

    @State private var isInputFocused = false
    @State private var hasMarkedText = false
    @State private var focusTrigger: UUID? = UUID()
    @State private var selectedCompletion = 0
    @State private var historyIndex = -1
    @State private var isDropTargeted = false
    @State private var showsAttachmentPicker = false
    @State private var attachmentError: String?

    @Environment(\.agentTheme) private var theme

    public init(
        text: Binding<String>,
        agent: Agent? = nil,
        attachments: [AgentAttachment] = [],
        isStreaming: Bool = false,
        placeholder: String = "Message the agent…",
        completions: [AgentCompletionSource] = [],
        queuedTurns: [Agent.QueuedTurn] = [],
        history: [String] = [],
        onSend: @escaping () -> Void,
        onStop: @escaping () -> Void = {},
        onAddAttachments: (@MainActor ([AgentAttachment]) -> Void)? = nil,
        onRemoveAttachment: ((AgentAttachment) -> Void)? = nil,
        onRemoveQueuedTurn: ((UUID) -> Void)? = nil,
        onSendQueuedTurnNow: ((UUID) -> Void)? = nil,
        onMergeQueuedTurns: (() -> Void)? = nil,
        onDropFiles: (@MainActor ([URL]) -> Bool)? = nil,
        @ViewBuilder accessories: () -> Accessories
    ) {
        self._text = text
        self.agent = agent
        self.attachments = attachments
        self.isStreaming = isStreaming
        self.placeholder = placeholder
        self.completions = completions
        self.queuedTurns = queuedTurns
        self.history = history
        self.onSend = onSend
        self.onStop = onStop
        self.onAddAttachments = onAddAttachments
        self.onRemoveAttachment = onRemoveAttachment
        self.onRemoveQueuedTurn = onRemoveQueuedTurn
        self.onSendQueuedTurnNow = onSendQueuedTurnNow
        self.onMergeQueuedTurns = onMergeQueuedTurns
        self.onDropFiles = onDropFiles
        self.accessories = accessories()
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if !queuedTurns.isEmpty { queuedStrip }
            VStack(alignment: .leading, spacing: 0) {
                VStack(alignment: .leading, spacing: 10) {
                    if !attachments.isEmpty { attachmentRow }
                    field.padding(.horizontal, 4)
                    HStack(spacing: 8) {
                        addControl
                        accessories
                        Spacer(minLength: 0)
                        if let agent { AgentComposerOptions(agent: agent) }
                        actionButtons
                    }
                    .frame(minHeight: 32)
                }
                .padding(.horizontal, 14)
                .padding(.top, 16)
                .padding(.bottom, 10)

                if let agent {
                    Rectangle().fill(theme.toolBorder.opacity(0.7)).frame(height: 1)
                    AgentComposerFooter(agent: agent)
                }
            }
            .background(theme.toolChrome)
            .clipShape(fieldShape)
            .overlay {
                fieldShape.strokeBorder(isDropTargeted ? theme.accent : theme.toolBorder,
                                        lineWidth: isDropTargeted ? 2 : 1)
            }
            // Anchored above the field so opening it never reflows anything.
            .overlay(alignment: .topLeading) {
                if let query = activeQuery, !visibleItems(for: query).isEmpty {
                    AgentCompletionPopup(
                        items: visibleItems(for: query),
                        selectedIndex: selectedCompletion,
                        onChoose: { choose(index: $0, query: query) }
                    )
                    .alignmentGuide(.top) { $0[.bottom] + 8 }
                }
            }
        }
        .padding(.horizontal, 8)
        .padding(.top, 8)
        .padding(.bottom, 12)
        #if os(iOS)
        .sensoryFeedback(.impact(weight: .light), trigger: isStreaming)
        .sensoryFeedback(.selection, trigger: attachments.map(\.id))
        .sensoryFeedback(.selection, trigger: queuedTurns.map(\.id))
        #endif
        .onChange(of: text) { _, _ in
            selectedCompletion = 0
            historyIndex = -1
        }
        .onDrop(of: [.fileURL], isTargeted: dropBinding) { providers in
            handleDrop(providers)
        }
        .fileImporter(isPresented: $showsAttachmentPicker, allowedContentTypes: [.item, .folder], allowsMultipleSelection: true) { result in
            switch result {
            case .success(let urls): addAttachmentFiles(urls)
            case .failure(let error): attachmentError = error.localizedDescription
            }
        }
        .alert("Couldn't add attachment", isPresented: Binding(
            get: { attachmentError != nil },
            set: { if !$0 { attachmentError = nil } }
        )) {
            Button("OK") { attachmentError = nil }
        } message: {
            Text(attachmentError ?? "")
        }
    }

    // MARK: - Field

    private var field: some View {
        #if os(macOS)
        AgentTextInput(
            text: $text,
            isFocused: $isInputFocused,
            hasMarkedText: $hasMarkedText,
            focusTrigger: focusTrigger,
            font: .systemFont(ofSize: 14),
            textColor: NSColor(theme.assistantText),
            placeholder: placeholder,
            handlers: AgentTextInputHandlers(
                onReturn: handleReturn,
                onUpArrow: handleUpArrow,
                onDownArrow: handleDownArrow,
                onTab: handleTab,
                onEscape: handleEscape,
                onPasteImages: onAddAttachments,
                onDropFiles: onAddAttachments == nil ? onDropFiles : { @MainActor urls in
                    addAttachmentFiles(urls)
                    return true
                },
                onAttachmentError: { attachmentError = $0.localizedDescription }
            )
        )
        .frame(height: fieldHeight)
        .accessibilityIdentifier("agent-composer-field")
        #else
        AgentTextInput(
            text: $text,
            isFocused: $isInputFocused,
            hasMarkedText: $hasMarkedText,
            focusTrigger: focusTrigger,
            placeholder: placeholder,
            handlers: AgentTextInputHandlers(onReturn: handleReturn)
        )
        .font(.system(size: 14))
        .foregroundStyle(theme.assistantText)
        .lineLimit(theme.composerLines)
        .accessibilityIdentifier("agent-composer-field")
        #endif
    }

    /// Rests at the low end of `theme.composerLines` and grows with the draft
    /// to the high end, then scrolls.
    ///
    /// Measured from newline count rather than a layout pass: the field is an
    /// `NSTextView` in a scroll view, so asking it its intrinsic height mid-edit
    /// fights with its own scrolling.
    private var fieldHeight: CGFloat {
        let lineHeight: CGFloat = 18
        let lines = text.reduce(into: 1) { count, character in
            if character.isNewline { count += 1 }
        }
        return CGFloat(theme.composerLines.clamping(lines)) * lineHeight
    }

    private var fieldShape: RoundedRectangle {
        RoundedRectangle(cornerRadius: theme.cornerRadius + 10, style: .continuous)
    }

    @ViewBuilder
    private var addControl: some View {
        if let agent, agent.activeClient.capabilities.contains(.planMode) || agent.planMode {
            Menu {
                if onAddAttachments != nil {
                    Button("Attach files or folders…", systemImage: "paperclip", action: presentAttachmentPicker)
                        .accessibilityIdentifier("agent-composer-add-attachment")
                    Divider()
                }
                Toggle("Plan Mode", systemImage: "list.bullet.rectangle",
                       isOn: Binding(get: { agent.planMode }, set: { agent.planMode = $0 }))
            } label: {
                plusIcon
            }
            .agentPickerChrome(borderless: true)
            .menuIndicator(.hidden)
            .tint(theme.accent)
            .fixedSize()
            .help("Add")
            .accessibilityLabel("Add")
            .accessibilityIdentifier("agent-composer-add-menu")
            #if os(iOS)
            .sensoryFeedback(.selection, trigger: agent.planMode)
            #endif
            if agent.planMode {
                Button { agent.planMode = false } label: {
                    HStack(spacing: 4) {
                        Text("Plan")
                        Image(systemName: "xmark").font(.caption2)
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .background(theme.accent.opacity(0.12), in: .capsule)
                }
                .buttonStyle(.plain)
                .foregroundStyle(theme.accent)
                .accessibilityLabel("Exit Plan Mode")
            }
        } else if onAddAttachments != nil {
            Button(action: presentAttachmentPicker) { plusIcon }
                .buttonStyle(.plain)
                .help("Add files or folders")
                .accessibilityLabel("Add attachments")
                .accessibilityIdentifier("agent-composer-add-attachment")
        }
    }

    private var plusIcon: some View {
        Image(systemName: "plus")
            .font(.system(size: 15))
            .foregroundStyle(theme.accent)
            .frame(width: 32, height: 32)
            .contentShape(.circle)
    }

    // MARK: - Completions

    private var activeQuery: AgentCompletionQuery? {
        guard !completions.isEmpty, !hasMarkedText else { return nil }
        return AgentCompletionScanner.scan(text, triggers: Set(completions.map(\.trigger)))
    }

    private func visibleItems(for query: AgentCompletionQuery) -> [AgentCompletionItem] {
        guard let source = completions.first(where: { $0.trigger == query.trigger })
        else { return [] }
        return source.items(query.query)
    }

    private func choose(index: Int, query: AgentCompletionQuery) {
        let items = visibleItems(for: query)
        guard items.indices.contains(index) else { return }
        let item = items[index]

        if let insertion = item.insertion {
            text = AgentCompletionScanner.applying(insertion, to: text, query: query)
        } else {
            // A command consumes its own trigger text; leaving `/clear` behind
            // in the draft after running it would be a bug the user has to
            // clean up by hand.
            text = AgentCompletionScanner.removing(query: query, from: text)
            item.action?()
        }
        selectedCompletion = 0
        focusTrigger = UUID()
    }

    // MARK: - Queued turns

    private var queuedStrip: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Image(systemName: "clock")
                    .font(.system(size: 10))
                Text(queuedTurns.count == 1 ? "1 queued" : "\(queuedTurns.count) queued")
                    .font(.caption)
                Spacer(minLength: 0)
                if queuedTurns.count > 1, let onMergeQueuedTurns {
                    Button("Merge", action: onMergeQueuedTurns)
                        .buttonStyle(.plain)
                        .font(.caption)
                        .foregroundStyle(theme.accent)
                }
            }
            .foregroundStyle(theme.secondaryText)

            ForEach(queuedTurns) { turn in
                HStack(spacing: 6) {
                    Text(turn.text.isEmpty ? "Attachments (\(turn.attachments.count))" : turn.text)
                        .font(.caption)
                        .lineLimit(2)
                    Spacer(minLength: 0)
                    if let onSendQueuedTurnNow {
                        Button {
                            onSendQueuedTurnNow(turn.id)
                        } label: {
                            Image(systemName: "arrow.up.circle").font(.system(size: 11))
                        }
                        .buttonStyle(.plain)
                        .foregroundStyle(theme.accent)
                        .help("Send now")
                        .accessibilityLabel("Send now")
                    }
                    if let onRemoveQueuedTurn {
                        Button {
                            onRemoveQueuedTurn(turn.id)
                        } label: {
                            Image(systemName: "xmark").font(.system(size: 8, weight: .bold))
                        }
                        .buttonStyle(.plain)
                        .foregroundStyle(theme.secondaryText)
                    }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(theme.toolChrome, in: .rect(cornerRadius: 7))
            }
        }
        .padding(.horizontal, 4)
        .accessibilityIdentifier("agent-composer-queue")
    }

    // MARK: - Attachments

    private var attachmentRow: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(attachments) { attachment in
                    HStack(spacing: 4) {
                        AgentAttachmentPreview(attachment: attachment)
                        if let onRemoveAttachment {
                            Button {
                                onRemoveAttachment(attachment)
                            } label: {
                                Image(systemName: "xmark").font(.system(size: 8, weight: .bold))
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Remove attachment")
                            .accessibilityIdentifier("agent-remove-attachment-\(attachment.id)")
                        }
                    }
                    .fixedSize()
                    .padding(.leading, 5)
                    .padding(.trailing, 8)
                    .padding(.vertical, 4)
                    .background(theme.background, in: .capsule)
                    .overlay {
                        Capsule().strokeBorder(theme.toolBorder, lineWidth: 1)
                    }
                }
            }
            .padding(.horizontal, 2)
        }
        // Chips slide rather than jump as one arrives or leaves.
        .animation(.smooth(duration: 0.28), value: attachments.map(\.id))
    }

    // MARK: - Action button

    @ViewBuilder
    private var actionButtons: some View {
        if !isStreaming || canSend {
            Button(action: submit) {
                Image(systemName: "arrow.up")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(canSend ? theme.onAccent : theme.secondaryText)
                    .frame(width: 32, height: 32)
                    .background(canSend ? theme.accent : theme.toolBorder, in: .circle)
            }
            .buttonStyle(.plain)
            .disabled(!canSend)
            .help(isStreaming ? "Queue message" : "Send")
            .accessibilityLabel(isStreaming ? "Queue message" : "Send")
            .accessibilityIdentifier("agent-composer-send")
            #if os(macOS)
            .keyboardShortcut(.return, modifiers: .command)
            #endif
        }
        if isStreaming {
            Button(action: onStop) {
                Image(systemName: "stop.fill")
                    .font(.system(size: 12, weight: .bold))
                    .foregroundStyle(theme.onAccent)
                    .frame(width: 32, height: 32)
                    .background(theme.accent, in: .circle)
            }
            .buttonStyle(.plain)
            .help("Stop")
            .accessibilityLabel("Stop")
            .accessibilityIdentifier("agent-composer-stop")
        }
    }

    private var canSend: Bool {
        !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !attachments.isEmpty
    }

    /// Sending while streaming is allowed: `Agent.send` queues it.
    private func submit() {
        guard canSend else { return }
        onSend()
        historyIndex = -1
    }

    // MARK: - Key handling

    private func handleReturn() {
        // A visible popup owns Enter — it is choosing a completion, not sending.
        if let query = activeQuery, !visibleItems(for: query).isEmpty {
            choose(index: selectedCompletion, query: query)
            return
        }
        submit()
    }

    private func handleTab() -> Bool {
        guard let query = activeQuery, !visibleItems(for: query).isEmpty else { return false }
        choose(index: selectedCompletion, query: query)
        return true
    }

    private func handleEscape() -> Bool {
        guard let query = activeQuery, !visibleItems(for: query).isEmpty else { return false }
        // Dismiss by removing the trigger: there is no separate "popup is open"
        // flag to clear, because the popup is a pure function of the text.
        text = AgentCompletionScanner.removing(query: query, from: text)
        return true
    }

    private func handleUpArrow() -> Bool {
        if let query = activeQuery, !visibleItems(for: query).isEmpty {
            selectedCompletion = max(0, selectedCompletion - 1)
            return true
        }
        return recallHistory(offset: 1)
    }

    private func handleDownArrow() -> Bool {
        if let query = activeQuery {
            let items = visibleItems(for: query)
            if !items.isEmpty {
                selectedCompletion = min(items.count - 1, selectedCompletion + 1)
                return true
            }
        }
        return recallHistory(offset: -1)
    }

    /// ↑/↓ through past prompts, newest first.
    ///
    /// Only from an empty draft or while already recalling — otherwise ↑ in the
    /// middle of a half-written message would throw it away.
    private func recallHistory(offset: Int) -> Bool {
        guard !history.isEmpty else { return false }
        guard historyIndex >= 0 || text.isEmpty else { return false }

        let next = historyIndex + offset
        if next < 0 {
            historyIndex = -1
            text = ""
            return true
        }
        guard next < history.count else { return true }

        historyIndex = next
        text = history[history.count - 1 - next]
        return true
    }

    // MARK: - Drop

    private func presentAttachmentPicker() {
        #if os(macOS)
        let panel = NSOpenPanel()
        panel.title = "Add attachments"
        panel.prompt = "Add"
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        let completion: @MainActor (NSApplication.ModalResponse) -> Void = { response in
            if response == .OK { addAttachmentFiles(panel.urls) }
        }
        if let window = NSApp.keyWindow {
            panel.beginSheetModal(for: window, completionHandler: completion)
        } else {
            panel.begin(completionHandler: completion)
        }
        #else
        showsAttachmentPicker = true
        #endif
    }

    private func addAttachmentFiles(_ urls: [URL]) {
        guard let onAddAttachments else { return }
        var imported: [AgentAttachment] = []
        for url in urls {
            do { imported.append(try AgentImageLoader.attachment(from: url)) }
            catch { attachmentError = error.localizedDescription }
        }
        if !imported.isEmpty { onAddAttachments(imported) }
        focusTrigger = UUID()
    }

    private var dropBinding: Binding<Bool> {
        Binding(
            get: { isDropTargeted },
            set: { value in
                guard onDropFiles != nil || onAddAttachments != nil else { return }
                isDropTargeted = value
            }
        )
    }

    private func handleDrop(_ providers: [NSItemProvider]) -> Bool {
        guard onDropFiles != nil || onAddAttachments != nil else { return false }

        Task { @MainActor in
            var urls: [URL] = []
            for provider in providers {
                guard let url = await provider.loadFileURL() else { continue }
                urls.append(url)
            }
            guard !urls.isEmpty else { return }
            if onAddAttachments != nil {
                addAttachmentFiles(urls)
            } else {
                _ = onDropFiles?(urls)
            }
        }
        return true
    }
}

// MARK: - Convenience initializer

public extension AgentComposer where Accessories == EmptyView {
    init(
        text: Binding<String>,
        agent: Agent? = nil,
        attachments: [AgentAttachment] = [],
        isStreaming: Bool = false,
        placeholder: String = "Message the agent…",
        completions: [AgentCompletionSource] = [],
        queuedTurns: [Agent.QueuedTurn] = [],
        history: [String] = [],
        onSend: @escaping () -> Void,
        onStop: @escaping () -> Void = {},
        onAddAttachments: (@MainActor ([AgentAttachment]) -> Void)? = nil,
        onRemoveAttachment: ((AgentAttachment) -> Void)? = nil,
        onRemoveQueuedTurn: ((UUID) -> Void)? = nil,
        onSendQueuedTurnNow: ((UUID) -> Void)? = nil,
        onMergeQueuedTurns: (() -> Void)? = nil,
        onDropFiles: (@MainActor ([URL]) -> Bool)? = nil
    ) {
        self.init(
            text: text,
            agent: agent,
            attachments: attachments,
            isStreaming: isStreaming,
            placeholder: placeholder,
            completions: completions,
            queuedTurns: queuedTurns,
            history: history,
            onSend: onSend,
            onStop: onStop,
            onAddAttachments: onAddAttachments,
            onRemoveAttachment: onRemoveAttachment,
            onRemoveQueuedTurn: onRemoveQueuedTurn,
            onSendQueuedTurnNow: onSendQueuedTurnNow,
            onMergeQueuedTurns: onMergeQueuedTurns,
            onDropFiles: onDropFiles,
            accessories: { EmptyView() }
        )
    }
}

// MARK: - Item provider

private extension NSItemProvider {
    /// `loadItem` is a completion-handler API and can fire more than once in
    /// error paths, which would trap a continuation. The flag guards that.
    func loadFileURL() async -> URL? {
        guard hasItemConformingToTypeIdentifier("public.file-url") else { return nil }
        return await withCheckedContinuation { continuation in
            let resumed = OSAllocatedUnfairLock(initialState: false)
            loadItem(forTypeIdentifier: "public.file-url") { item, _ in
                let alreadyResumed = resumed.withLock { state -> Bool in
                    if state { return true }
                    state = true
                    return false
                }
                guard !alreadyResumed else { return }

                if let url = item as? URL {
                    continuation.resume(returning: url)
                } else if let data = item as? Data {
                    continuation.resume(
                        returning: URL(dataRepresentation: data, relativeTo: nil)
                    )
                } else {
                    continuation.resume(returning: nil)
                }
            }
        }
    }
}

// MARK: - Client picker

/// Switches the active client. One is active at a time; the transcript is
/// continuous across a switch.
public struct AgentClientPicker: View {
    private let clients: [any AgentClient]
    @Binding private var selection: AgentClientID

    @Environment(\.agentTheme) private var theme

    public init(clients: [any AgentClient], selection: Binding<AgentClientID>) {
        self.clients = clients
        self._selection = selection
    }

    public var body: some View {
        if clients.count > 1 {
            Picker("Agent", selection: $selection) {
                ForEach(clients, id: \.id) { client in
                    Text(client.displayName).tag(client.id)
                }
            }
            .pickerStyle(.menu)
            .labelsHidden()
            .fixedSize()
            .accessibilityIdentifier("agent-client-picker")
        }
    }
}
