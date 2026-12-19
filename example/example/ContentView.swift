import RxAgentSDK
import SwiftUI
import UniformTypeIdentifiers

struct ContentView: View {
    @Bindable var model: AgentTestbedModel
    /// `Agent` is `@Observable`, so bind to it directly — `model.agent` is a
    /// `let`, which `@Bindable` cannot project through.
    @Bindable private var agent: Agent

    @Environment(\.scenePhase) private var scenePhase
    @State private var branch: String?
    @State private var isChoosingDirectory = false
    @State private var showingClients = false
    @State private var sidebar: SidebarTab = .sessions

    init(model: AgentTestbedModel) {
        self.model = model
        self.agent = model.agent
    }

    enum SidebarTab: String, CaseIterable, Identifiable {
        case sessions = "History"
        case events = "Events"
        var id: String { rawValue }
    }

    var body: some View {
        NavigationSplitView {
            sidebarContent
                .navigationSplitViewColumnWidth(min: 240, ideal: 300)
        } detail: {
            VStack(spacing: 0) {
                if let startupMessage = model.startupMessage {
                    Label(startupMessage, systemImage: "exclamationmark.triangle")
                        .font(.callout)
                        .foregroundStyle(.orange)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        .background(.orange.opacity(0.12))
                }

                AgentChatView(agent: model.agent)
                    .agentWorkspace(branch: branch) { isChoosingDirectory = true }
                    .agentClientAccounts(manager: model.clientManager)
                    .disabled(model.clientSettingsFailed)
            }
            .toolbar { toolbarContent }
        }
        .sheet(isPresented: $showingClients, onDismiss: model.applyClientSettings) {
            AgentClientSettingsView(manager: model.clientManager, refreshOnAppear: !model.usesShowcaseMode)
        }
        .onChange(of: agent.phase) { _, phase in
            if !phase.isBusy && !showingClients { model.applyClientSettings() }
        }
        .onChange(of: model.clientManager.revision) { _, _ in
            if !showingClients { model.applyClientSettings() }
        }
        #if DEBUG
        .task {
            await ScreenshotCapturer.run(model: model) {
                showingClients = true
            }
        }
        #endif
        .task(id: branchDirectory) {
            guard let directory = branchDirectory else { return }
            let name = await AgentTestbedModel.currentBranch(in: directory)
            guard !Task.isCancelled else { return }
            branch = name
        }
        .fileImporter(
            isPresented: $isChoosingDirectory,
            allowedContentTypes: [.folder]
        ) { result in
            if case .success(let url) = result {
                branch = nil
                model.setWorkingDirectory(url)
            }
        }
    }

    // Refresh after a turn or a switch back from a Git client.
    private var branchDirectory: URL? {
        scenePhase == .active && !agent.phase.isBusy ? agent.workingDirectory : nil
    }

    // MARK: Sidebar

    private var sidebarContent: some View {
        VStack(spacing: 0) {
            Picker("", selection: $sidebar) {
                ForEach(SidebarTab.allCases) { tab in
                    Text(tab.rawValue).tag(tab)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .padding(8)

            Divider()

            switch sidebar {
            case .sessions: sessionList
            case .events: eventLog
            }
        }
    }

    private var sessionList: some View {
        List {
            ForEach(model.pastSessions) { summary in
                Button {
                    Task { await model.resume(summary) }
                } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(summary.title)
                            .lineLimit(2)
                            .font(.callout)
                        Text("\(summary.messageCount) messages · \(summary.modifiedAt.formatted(.relative(presentation: .numeric)))")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(.rect)
                }
                .buttonStyle(.plain)
            }
        }
        .listStyle(.sidebar)
        .overlay {
            if model.pastSessions.isEmpty {
                ContentUnavailableView(
                    "No past sessions",
                    systemImage: "clock",
                    description: Text("Claude Code transcripts for this directory appear here.")
                )
            }
        }
    }

    /// A live view of the normalized event stream. When a decoder misbehaves,
    /// this is where it shows.
    private var eventLog: some View {
        ScrollViewReader { proxy in
            List {
                ForEach(Array(model.eventLog.enumerated()), id: \.offset) { index, line in
                    Text(line)
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(line.hasPrefix("failed") ? .red : .secondary)
                        .id(index)
                }
            }
            .listStyle(.plain)
            .onChange(of: model.eventLog.count) { _, count in
                guard count > 0 else { return }
                proxy.scrollTo(count - 1, anchor: .bottom)
            }
        }
    }

    // MARK: Toolbar

    @ToolbarContentBuilder
    private var toolbarContent: some ToolbarContent {
        if model.showsClientSettingsButton {
            ToolbarItem {
                Button {
                    showingClients = true
                } label: {
                    Label("Manage Clients", systemImage: "slider.horizontal.3")
                }
                .help("Manage agent clients and accounts")
                .accessibilityIdentifier("manageAgentClients")
                .disabled(model.discoveringClients || agent.phase.isBusy || !agent.queuedTurns.isEmpty)
            }
        }

        ToolbarItem {
            Button {
                model.agent.newThread()
                Task { await model.refreshSessions() }
            } label: {
                Label("New Thread", systemImage: "square.and.pencil")
            }
        }

        if sidebar == .events {
            ToolbarItem {
                Button("Clear Log", systemImage: "trash") { model.clearLog() }
                    .help("Clear the event log")
                    .disabled(model.eventLog.isEmpty)
            }
        }
    }
}

#Preview {
    ContentView(model: AgentTestbedModel())
        .frame(width: 1000, height: 700)
}
