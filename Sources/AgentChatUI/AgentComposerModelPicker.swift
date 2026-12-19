import RxAgentContext
import RxAgentCore
import SwiftUI

// MARK: - Thinking Accent

extension Color {
    static func agentThinkingAccent(index: Int?, count: Int) -> Color {
        guard let index else { return .secondary }
        let fraction = Double(index) / Double(max(1, count - 1))
        return Color.blue
            .mix(with: .indigo, by: min(1, fraction * 2))
            .mix(with: .purple, by: max(0, fraction - 0.5))
    }
}

// MARK: - Pill Button Style

struct AgentComposerPillButtonStyle: ButtonStyle {
    let isActive: Bool
    @State private var hovered = false

    func makeBody(configuration: Configuration) -> some View {
        let highlighted = hovered || isActive || configuration.isPressed
        configuration.label
            .font(.system(size: 13, weight: .medium))
            .lineLimit(1)
            .padding(.horizontal, 10)
            .frame(minHeight: 28)
            .background(.primary.opacity(highlighted ? 0.12 : 0.06), in: Capsule())
            .contentShape(Capsule())
            .onHover { hovered = $0 }
            #if os(macOS)
            .pointerStyle(.link)
            #endif
    }
}

// MARK: - Unified Model & Thinking Picker

/// RxCode-style unified composer pill and popover for choosing the active
/// client, model, reasoning effort slider, and Fast mode.
struct AgentComposerModelPicker: View {
    @Bindable var agent: Agent
    @Environment(\.agentTheme) private var theme
    @Environment(\.agentToolbarVisibility) private var visibility
    @Environment(\.agentModelPickerHeader) private var headerSlot

    @State private var isPresented = false
    @State private var choosingModel = false

    private var levels: [AgentReasoningOption] {
        agent.availableReasoningLevels
    }

    private var selectedModelOption: AgentModelOption? {
        agent.selectedModelOption
    }

    private var fastModeBinding: Binding<Bool>? {
        guard let initial = selectedModelOption?.fastModeDefault ?? agent.fastMode else { return nil }
        return Binding(
            get: { agent.fastMode ?? initial },
            set: { agent.fastMode = $0 }
        )
    }

    private var isFast: Bool {
        fastModeBinding?.wrappedValue == true
    }

    private var hasControls: Bool {
        !levels.isEmpty || fastModeBinding != nil
    }

    private var canChooseModel: Bool {
        agent.clients.count > 1 || !agent.availableModels.isEmpty
    }

    private var hasInteractiveOptions: Bool {
        canChooseModel || hasControls
    }

    private var modelDisplayTitle: String {
        let clientName = agent.activeClient.displayName
        guard let modelID = agent.model else { return clientName }
        let modelName = selectedModelOption?.displayName ?? modelID
        if agent.clients.count > 1, !modelName.localizedCaseInsensitiveContains(clientName) {
            return "\(clientName) · \(modelName)"
        }
        return modelName
    }

    private var selectedLevel: AgentReasoningOption? {
        guard let effort = agent.effort else { return nil }
        return levels.first { $0.id == effort }
    }

    private var selectedLevelIndex: Int? {
        guard let effort = agent.effort else { return nil }
        return levels.firstIndex { $0.id == effort }
    }

    private var summary: String {
        [
            modelDisplayTitle,
            levels.isEmpty ? nil : (selectedLevel?.displayName ?? "Default"),
            isFast ? "Fast" : nil,
        ]
        .compactMap { $0 }
        .joined(separator: " · ")
    }

    var body: some View {
        Group {
            if hasInteractiveOptions {
                Button {
                    choosingModel = !hasControls
                    isPresented = true
                } label: {
                    HStack(spacing: 5) {
                        if isFast {
                            Image(systemName: "bolt.fill")
                                .foregroundStyle(.orange)
                        }
                        Text(verbatim: modelDisplayTitle)
                            .foregroundStyle(theme.assistantText)
                            .truncationMode(.middle)
                        if !levels.isEmpty {
                            Text(selectedLevel?.displayName ?? "Default")
                                .foregroundStyle(Color.agentThinkingAccent(index: selectedLevelIndex, count: levels.count))
                                .layoutPriority(1)
                        }
                    }
                }
                .buttonStyle(AgentComposerPillButtonStyle(isActive: isPresented))
                .help(summary)
                .accessibilityLabel(levels.isEmpty ? "Model" : "Model and thinking level")
                .accessibilityValue(summary)
                .accessibilityIdentifier("agent-client-picker")
                .popover(isPresented: $isPresented, arrowEdge: .top) {
                    popoverContent
                }
            } else if visibility == .visible {
                Text(verbatim: modelDisplayTitle)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(theme.secondaryText)
            }
        }
        #if os(iOS)
        .sensoryFeedback(.selection, trigger: agent.activeClientID)
        .sensoryFeedback(.selection, trigger: agent.model)
        .sensoryFeedback(.selection, trigger: agent.effort)
        .sensoryFeedback(.selection, trigger: agent.fastMode)
        #endif
        #if DEBUG && os(macOS)
        .onReceive(NotificationCenter.default.publisher(for: Notification.Name("RxAgentSDK.DebugModelPicker"))) { note in
            if let choosing = note.userInfo?["choosingModel"] as? Bool {
                choosingModel = choosing
            }
            if let presented = note.userInfo?["presented"] as? Bool {
                isPresented = presented
            }
        }
        #endif
    }

    private var popoverContent: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let headerSlot {
                headerSlot.makeHeader(agent.activeClientID) {
                    isPresented = false
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.top, 10)
                .padding(.horizontal, 12)
            }

            if choosingModel || !hasControls {
                AgentComposerModelList(
                    agent: agent,
                    canGoBack: hasControls,
                    goBack: { choosingModel = false },
                    onSelect: { clientID, modelID, option in
                        let sameClient = clientID == agent.activeClientID
                        agent.select(clientID, model: modelID)
                        choosingModel = false
                        let hasKnownControls: Bool
                        if let knownLevels = option?.reasoningLevels {
                            hasKnownControls = !knownLevels.isEmpty || option?.fastModeDefault != nil
                        } else if sameClient {
                            hasKnownControls = !agent.availableReasoningLevels.isEmpty || option?.fastModeDefault != nil
                        } else {
                            // Keep popover open while the newly selected client's levels load.
                            hasKnownControls = true
                        }
                        if !hasKnownControls {
                            isPresented = false
                        }
                    }
                )
            } else {
                AgentThinkingLevelPicker(
                    modelTitle: modelDisplayTitle,
                    levels: levels,
                    selection: $agent.effort,
                    speed: fastModeBinding,
                    defaultTitle: "Default",
                    chooseModel: canChooseModel ? { choosingModel = true } : nil
                )
            }
        }
        .task {
            await agent.refreshAllClientModels()
        }
    }
}

// MARK: - Model List

struct AgentComposerModelList: View {
    @Bindable var agent: Agent
    let canGoBack: Bool
    let goBack: () -> Void
    let onSelect: (AgentClientID, String?, AgentModelOption?) -> Void

    @Environment(\.colorSchemeContrast) private var contrast
    @State private var highlight: String?
    @FocusState private var focused: Bool

    private struct SectionModel: Identifiable {
        let id: AgentClientID
        let title: String
        let rows: [Row]
    }

    private struct Row: Identifiable {
        let key: String
        let clientID: AgentClientID
        let modelID: String?
        let title: String
        let description: String?
        let option: AgentModelOption?

        var id: String { key }
    }

    private var sections: [SectionModel] {
        agent.clients.map { client in
            let models = agent.availableModelsByClient[client.id]
                ?? (client.id == agent.activeClientID ? agent.availableModels : [])
            var rows: [Row] = []
            if models.isEmpty {
                rows.append(Row(
                    key: Self.rowKey(clientID: client.id, modelID: nil),
                    clientID: client.id,
                    modelID: nil,
                    title: agent.clients.count > 1 ? "Default" : client.displayName,
                    description: nil,
                    option: nil
                ))
            } else {
                if client.id == agent.activeClientID && agent.model == nil {
                    rows.append(Row(
                        key: Self.rowKey(clientID: client.id, modelID: nil),
                        clientID: client.id,
                        modelID: nil,
                        title: "Default",
                        description: "Use \(client.displayName)'s default model",
                        option: nil
                    ))
                }
                rows.append(contentsOf: models.map { option in
                    Row(
                        key: Self.rowKey(clientID: client.id, modelID: option.id),
                        clientID: client.id,
                        modelID: option.id,
                        title: option.displayName,
                        description: option.modelDescription,
                        option: option
                    )
                })
            }
            return SectionModel(id: client.id, title: client.displayName, rows: rows)
        }
    }

    private var selectedKey: String {
        Self.rowKey(clientID: agent.activeClientID, modelID: agent.model)
    }

    private var allRows: [Row] {
        sections.flatMap(\.rows)
    }

    private var estimatedHeight: CGFloat {
        let headerHeight: CGFloat = 34
        let sectionCount = sections.count
        let rowCount = allRows.count
        let contentHeight = CGFloat(rowCount) * 29
            + CGFloat(sectionCount) * (sections.count > 1 ? 34 : 10)
            + headerHeight
            + 20
        return min(350, max(160, contentHeight))
    }

    private static func rowKey(clientID: AgentClientID, modelID: String?) -> String {
        "\(clientID.rawValue)::\(modelID ?? "__default__")"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                if canGoBack {
                    Button("Back", systemImage: "chevron.left", action: goBack)
                        .labelStyle(.iconOnly)
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("agent-model-list-back")
                }
                Text("Select model")
                    .font(.headline)
            }
            .padding(.horizontal, 10)
            .padding(.top, 6)

            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 1) {
                        ForEach(sections) { section in
                            if section.id != sections.first?.id {
                                Rectangle()
                                    .fill(Color.primary.opacity(contrast == .increased ? 0.55 : 0.32))
                                    .frame(height: 1)
                                    .padding(.horizontal, 10)
                                    .padding(.top, 8)
                                    .accessibilityHidden(true)
                            }
                            if sections.count > 1 {
                                Text(section.title)
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(.secondary)
                                    .padding(.horizontal, 10)
                                    .padding(.top, 8)
                                    .padding(.bottom, 2)
                            }
                            ForEach(section.rows) { row in
                                modelRow(row).id(row.key)
                            }
                        }
                    }
                }
                .focusable()
                .focusEffectDisabled()
                .focused($focused)
                .onAppear {
                    focused = true
                    proxy.scrollTo(selectedKey, anchor: .center)
                }
                .onKeyPress(keys: [.upArrow, .downArrow, .return]) { key in
                    let rows = allRows
                    guard !rows.isEmpty else { return .ignored }
                    let index = rows.firstIndex { $0.key == (highlight ?? selectedKey) } ?? 0
                    if key.key == .return {
                        let chosen = rows[index]
                        onSelect(chosen.clientID, chosen.modelID, chosen.option)
                    } else {
                        let step = key.key == .upArrow ? -1 : 1
                        let next = rows[(index + step + rows.count) % rows.count].key
                        highlight = next
                        proxy.scrollTo(next)
                    }
                    return .handled
                }
            }
        }
        .padding(8)
        .frame(width: 278, height: estimatedHeight)
        .accessibilityIdentifier("agent-model-list")
    }

    private func modelRow(_ row: Row) -> some View {
        let isSelected = selectedKey == row.key
        return Button {
            onSelect(row.clientID, row.modelID, row.option)
        } label: {
            HStack {
                Text(verbatim: row.title)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer()
                if isSelected {
                    Image(systemName: "checkmark")
                        .fontWeight(.medium)
                }
            }
            .padding(.horizontal, 10)
            .frame(minHeight: 28)
            .background(.primary.opacity(highlight == row.key ? 0.09 : 0), in: .rect(cornerRadius: 8))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { inside in
            if inside { highlight = row.key }
            else if highlight == row.key { highlight = nil }
        }
        .help(row.description?.isEmpty == false ? (row.description ?? row.title) : row.title)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .accessibilityIdentifier("agent-model-row-\(row.key)")
    }
}

// MARK: - Thinking Level Slider & Fast Mode

struct AgentThinkingLevelPicker: View {
    let modelTitle: String
    let levels: [AgentReasoningOption]
    @Binding var selection: String?
    let speed: Binding<Bool>?
    let defaultTitle: String
    let chooseModel: (() -> Void)?

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @GestureState private var preview: Int?
    @FocusState private var sliderFocused: Bool

    private var currentIndex: Int? {
        guard let selection else { return nil }
        return levels.firstIndex { $0.id == selection }
    }

    private var tint: Color {
        .agentThinkingAccent(index: preview ?? currentIndex, count: levels.count)
    }

    private var displayedLevel: AgentReasoningOption? {
        if let preview, levels.indices.contains(preview) { return levels[preview] }
        guard let selection else { return nil }
        return levels.first { $0.id == selection }
    }

    private var title: String {
        displayedLevel?.displayName ?? defaultTitle
    }

    var body: some View {
        VStack(spacing: 10) {
            VStack(spacing: 2) {
                Text(levels.isEmpty ? "Fast mode" : title)
                    .font(.headline)
                    .foregroundStyle(tint)
                    .lineLimit(1)
                    .padding(.horizontal, 28)
                    .frame(maxWidth: .infinity)
                    .overlay(alignment: .leading) {
                        if let speed {
                            Button {
                                speed.wrappedValue.toggle()
                            } label: {
                                Image(systemName: speed.wrappedValue ? "bolt.fill" : "bolt")
                                    .foregroundStyle(speed.wrappedValue ? Color.orange : Color.secondary)
                                    .frame(width: 24, height: 24)
                                    .contentShape(Rectangle())
                            }
                            .help(speed.wrappedValue ? "Turn off Fast mode" : "Turn on Fast mode")
                            .accessibilityLabel("Fast mode")
                            .accessibilityValue(speed.wrappedValue ? "On" : "Off")
                            .accessibilityIdentifier("agent-fast-mode")
                        }
                    }
                    .overlay(alignment: .trailing) {
                        if !levels.isEmpty {
                            Button("Reset thinking level", systemImage: "arrow.counterclockwise") {
                                selection = nil
                            }
                            .disabled(selection == nil)
                            .help("Reset to \(defaultTitle)")
                            .accessibilityIdentifier("agent-effort-reset")
                        }
                    }
                    .labelStyle(.iconOnly)

                if let chooseModel {
                    Button(action: chooseModel) {
                        HStack(spacing: 4) {
                            Text(verbatim: modelTitle)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Image(systemName: "chevron.right")
                                .font(.caption2.weight(.semibold))
                        }
                        .contentShape(Rectangle())
                    }
                    .help("Select model")
                    .accessibilityIdentifier("agent-choose-model")
                } else {
                    Text(verbatim: modelTitle)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }
            .foregroundStyle(.secondary)
            .buttonStyle(.plain)

            if levels.count > 1 {
                slider
            } else if let only = levels.first {
                Button("Use \(only.displayName)") { selection = only.id }
                    .disabled(selection == only.id)
            }
        }
        .padding(14)
        .frame(width: 278)
        #if os(iOS)
        .sensoryFeedback(.selection, trigger: preview ?? currentIndex)
        #endif
    }

    private var slider: some View {
        let last = levels.count - 1
        let active = preview ?? currentIndex
        let index = active ?? last / 2
        let thumb: CGFloat = 26
        return GeometryReader { geometry in
            let travel = max(1, geometry.size.width - thumb)
            let offset = travel * CGFloat(index) / CGFloat(last)
            let stop = { (x: CGFloat) in
                min(last, max(0, Int(((x - thumb / 2) / travel * CGFloat(last)).rounded())))
            }
            ZStack(alignment: .leading) {
                Capsule().fill(tint.opacity(0.14))
                if let active {
                    Group {
                        if active == last {
                            AgentMaximumThinkingTrack()
                        } else {
                            tint
                        }
                    }
                    .frame(width: offset + thumb)
                    .clipShape(Capsule())
                }
                ForEach(levels.indices, id: \.self) { i in
                    Circle()
                        .fill(i < (active ?? 0) ? Color.white.opacity(0.65) : Color.secondary.opacity(0.6))
                        .frame(width: 4)
                        .offset(x: (thumb - 4) / 2 + travel * CGFloat(i) / CGFloat(last))
                }
                Circle()
                    .fill(.white)
                    .overlay {
                        if sliderFocused {
                            Circle().stroke(tint.opacity(0.65), lineWidth: 2)
                        }
                    }
                    .shadow(color: .black.opacity(0.18), radius: 2, y: 1)
                    .frame(width: thumb, height: thumb)
                    .offset(x: offset)
            }
            .frame(height: thumb)
            .animation(
                reduceMotion ? nil : .snappy(duration: 0.16 + 0.1 * Double(index) / Double(last)),
                value: active
            )
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .updating($preview) { value, state, _ in state = stop(value.location.x) }
                    .onEnded { value in
                        sliderFocused = true
                        selection = levels[stop(value.location.x)].id
                    }
            )
        }
        .frame(height: thumb)
        .focusable()
        .focusEffectDisabled()
        .focused($sliderFocused)
        .onAppear { sliderFocused = true }
        .onKeyPress(keys: [.leftArrow, .rightArrow]) { key in
            let next = min(last, max(0, index + (key.key == .leftArrow ? -1 : 1)))
            selection = levels[next].id
            return .handled
        }
        .help(displayedLevel?.levelDescription ?? title)
        .accessibilityRepresentation {
            Slider(
                value: Binding(
                    get: { Double(index) },
                    set: { selection = levels[min(last, max(0, Int($0.rounded())))].id }
                ),
                in: 0 ... Double(last),
                step: 1
            ) {
                Text("Thinking level")
            }
            .accessibilityValue(title)
            .accessibilityIdentifier("agent-reasoning-slider")
        }
    }
}

/// Animated iridescent track used when the thinking slider is set to its highest level.
private struct AgentMaximumThinkingTrack: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30, paused: reduceMotion)) { context in
            let time = reduceMotion ? 0 : context.date.timeIntervalSinceReferenceDate
            let crest = 0.52 + 0.22 * sin(time * 1.5)
            LinearGradient(
                stops: [
                    .init(color: .blue, location: 0),
                    .init(color: .indigo, location: crest - 0.20),
                    .init(color: Color(red: 0.68, green: 0.47, blue: 1), location: crest),
                    .init(color: Color(red: 0.50, green: 0.32, blue: 1), location: 1),
                ],
                startPoint: .leading,
                endPoint: .trailing
            )
            .overlay {
                Canvas { context, size in
                    for i in 0 ..< 16 {
                        let phase = Double(i) * 2.4
                        let x = size.width * (Double(i) + 0.5 + 0.3 * sin(time + phase)) / 16
                        let y = size.height * (0.5 + 0.28 * cos(phase + time * 0.7))
                        let radius = 0.9 + 0.4 * sin(time * 2 + phase)
                        let dot = CGRect(x: x - radius, y: y - radius, width: radius * 2, height: radius * 2)
                        context.fill(Path(ellipseIn: dot), with: .color(.white.opacity(0.55)))
                    }
                }
            }
        }
    }
}
