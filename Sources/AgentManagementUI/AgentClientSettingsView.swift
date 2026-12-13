#if os(macOS)
import RxAgentClients
import SwiftUI

/// Present this view in a macOS sheet. Use a shared manager to obtain configured
/// ACP clients and observe changes when the sheet is dismissed.
@MainActor
public struct AgentClientSettingsView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var manager: AgentClientManager
    @State private var activity = ClientActivity()
    @State private var catalog: Bool
    @State private var search = ""
    @State private var action: Action?
    @State private var dropdownID: String?
    private let refreshOnAppear: Bool
    private let embedded: Bool

    private enum Action: Identifiable {
        case install(ClientRow, Bool), account(ClientRow, Bool), edit(ACPClientProfile?), remove(ClientRow)
        case accounts(ClientRow), addAccount(ClientRow), reconnect(ClientRow, ClientAccount?)
        var id: String {
            switch self {
            case .install(let row, _): "install-" + row.id
            case .reconnect(let row, _): "reconnect-" + row.id
            case .accounts(let row): "accounts-" + row.id
            case .addAccount(let row): "add-account-" + row.id
            case .account(let row, _): "account-" + row.id
            case .edit(let profile): "edit-" + (profile?.id ?? "new")
            case .remove(let row): "remove-" + row.id
            }
        }
    }

    public init(manager: AgentClientManager = .init(), showCatalog: Bool = false, refreshOnAppear: Bool = true, embedded: Bool = false) {
        _manager = State(initialValue: manager)
        _catalog = State(initialValue: showCatalog)
        self.refreshOnAppear = refreshOnAppear
        self.embedded = embedded
    }

    init(manager: AgentClientManager, openAccountsFor row: ClientRow) {
        self.init(manager: manager, refreshOnAppear: false)
        _dropdownID = State(initialValue: row.id)
    }

    public var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Text("Agent Clients").font(.title2.weight(.semibold))
                Spacer()
                Picker("Section", selection: $catalog) {
                    Text("Installed").tag(false)
                    Text("Catalog").tag(true)
                }
                .pickerStyle(.segmented).labelsHidden().frame(width: 202)
                .onChange(of: catalog) { search = "" }
                if manager.refreshing {
                    ProgressView().controlSize(.small).frame(width: 28)
                } else {
                    Button("Refresh", systemImage: "arrow.clockwise") {
                        Task { await manager.refresh(force: true) }
                    }
                    .labelStyle(.iconOnly).help("Refresh clients and check for updates")
                }
                if !embedded {
                    Button("Done") {
                        if dropdownID != nil { dropdownID = nil } else { dismiss() }
                    }.keyboardShortcut(.cancelAction)
                }
            }
            .padding(.horizontal, 24).padding(.vertical, 18)
            Divider()
            VStack(alignment: .leading, spacing: 16) {
                HStack(spacing: 12) {
                    HStack(spacing: 6) {
                        Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                        TextField(catalog ? "Search catalog" : "Search installed clients", text: $search)
                            .textFieldStyle(.plain)
                        if !search.isEmpty {
                            Button("Clear", systemImage: "xmark.circle.fill") { search = "" }
                                .buttonStyle(.plain).labelStyle(.iconOnly).foregroundStyle(.secondary)
                        }
                    }
                    .padding(.horizontal, 10).frame(height: 30)
                    .background(.quaternary.opacity(0.65), in: RoundedRectangle(cornerRadius: 8))
                    Button("Add Custom Client", systemImage: "plus") { action = .edit(nil) }
                        .disabled(manager.storageError != nil)
                }
                if let issue = manager.storageError ?? (catalog ? manager.registryError : nil) {
                    Label(issue, systemImage: "exclamationmark.triangle").foregroundStyle(.secondary)
                }
                clientList
            }
            .padding(.horizontal, 24).padding(.top, 18)
        }
        .frame(minWidth: embedded ? 0 : 660, idealWidth: embedded ? nil : 740, maxWidth: .infinity,
               minHeight: embedded ? 0 : 510, idealHeight: embedded ? nil : 604, maxHeight: .infinity, alignment: .topLeading)
        .background(embedded ? Color.clear : Color(nsColor: .windowBackgroundColor))
        .overlayPreferenceValue(AccountAnchor.self) { anchor in
            if let anchor, let dropdownID,
               let row = (manager.runtimes + manager.installed).first(where: { $0.id == dropdownID }) {
                GeometryReader { proxy in
                    let rect = proxy[anchor]
                    let height = proxy.size.height
                    Color.clear.contentShape(Rectangle()).onTapGesture { self.dropdownID = nil }
                    dropdown(row)
                        .alignmentGuide(.top) { size in
                            rect.maxY + size.height + 14 < height
                                ? -rect.maxY - 6 : -max(10, rect.minY - size.height - 6)
                        }
                        .alignmentGuide(.leading) { size in size.width - rect.maxX }
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                }
            }
        }
        .clientActivity(activity)
        .task { if refreshOnAppear { await manager.refresh() } }
        .sheet(item: $action) { action in
            switch action {
            case .install(let row, let update):
                ClientInstallSheet(manager: manager, row: row, updating: update) { message in
                    catalog = false
                    activity.message = message
                }
            case .account(let row, let signingOut):
                ClientAccountSheet(manager: manager, row: row, signingOut: signingOut,
                                   account: manager.activeAccount(for: row)) { activity.message = $0 }
            case .reconnect(let row, let account):
                ClientAccountSheet(manager: manager, row: row, signingOut: false, account: account) { activity.message = $0 }
            case .addAccount(let row):
                ClientAccountSheet(manager: manager, row: row, signingOut: false, adding: true) { activity.message = $0 }
            case .accounts(let row):
                ClientAccountsSheet(manager: manager, row: row)
            case .edit(let profile):
                ClientEditorSheet(manager: manager, profile: profile) { message in
                    catalog = false
                    activity.message = message
                }
            case .remove(let row):
                ClientRemovalSheet(manager: manager, row: row) { activity.message = $0 }
            }
        }
    }

    private func matches(_ row: ClientRow) -> Bool {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        return query.isEmpty || row.name.localizedCaseInsensitiveContains(query)
            || row.id.localizedCaseInsensitiveContains(query)
            || row.entry?.id.localizedCaseInsensitiveContains(query) == true
    }

    @ViewBuilder private var clientList: some View {
        let runtimes = manager.runtimes.filter { $0.isInstalled != catalog && matches($0) }
        let acp = (catalog ? manager.available : manager.installed).filter(matches)
        if !manager.loaded && manager.refreshing {
            ProgressView("Checking installed clients…").frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if runtimes.isEmpty && acp.isEmpty {
            if search.isEmpty {
                ContentUnavailableView {
                    Label(catalog ? "No clients available" : "No clients installed", systemImage: "terminal")
                } description: {
                    Text(catalog ? "Refresh the registry to check for new clients." : "Choose a client from the catalog or add a custom command.")
                } actions: {
                    if !catalog { Button("Browse Catalog") { catalog = true }.buttonStyle(.borderedProminent) }
                }
            } else { ContentUnavailableView.search(text: search) }
        } else {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 20) {
                    if !runtimes.isEmpty { group("Command-line tools", rows: runtimes) }
                    if !acp.isEmpty { group(catalog ? "ACP registry" : "ACP clients", rows: acp) }
                    if !catalog && acp.isEmpty && search.isEmpty {
                        Button("Browse ACP clients", systemImage: "plus.circle") { catalog = true }
                            .buttonStyle(.link)
                    }
                }
                .padding(.bottom, 24)
            }
            .scrollBounceBehavior(.basedOnSize)
            .id(catalog)
        }
    }

    private func group(_ title: String, rows: [ClientRow]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(.headline).padding(.leading, 2)
            LazyVStack(spacing: 0) {
                ForEach(rows) { row in
                    if row.id != rows.first?.id { Divider().padding(.leading, 68) }
                    client(row)
                }
            }
            .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 13))
            .overlay(RoundedRectangle(cornerRadius: 13).stroke(.quaternary, lineWidth: 1))
        }
    }

    private func client(_ row: ClientRow) -> some View {
        HStack(spacing: 12) {
            ClientIcon(row: row)
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 8) {
                    Text(row.name).font(.body.weight(.semibold)).lineLimit(1)
                    if let version = row.version ?? row.latest {
                        Text(version).monospacedDigit().font(.caption).foregroundStyle(.secondary)
                    }
                }
                if catalog {
                    Text(catalogDetail(row)).font(.callout).foregroundStyle(.secondary).lineLimit(2)
                } else {
                    HStack(spacing: 6) {
                        Circle().fill(statusColor(row)).frame(width: 7, height: 7)
                        Text(status(row))
                        if let update = row.update {
                            Text("·").foregroundStyle(.tertiary)
                            Text("Version \(update) available").foregroundStyle(Color.accentColor)
                        }
                    }
                    .font(.callout).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            Spacer(minLength: 6)
            if catalog {
                Button("Install…") { action = .install(row, false) }
                    .disabled(row.kind == .acp && manager.storageError != nil)
            } else {
                if row.supportsProfiles && row.profile?.enabled != false {
                    accountButton(row)
                }
                if row.update != nil {
                    Button("Update…") { action = .install(row, true) }.buttonStyle(.borderedProminent)
                } else if !row.signedIn && row.profile?.enabled != false {
                    Button("Sign In…") { action = .account(row, false) }
                }
                menu(row)
            }
        }
        .padding(.horizontal, 16).padding(.vertical, 13)
        .frame(minHeight: 68)
        .help(row.path ?? row.entry?.description ?? row.name)
    }

    private func accountButton(_ row: ClientRow) -> some View {
        let active = manager.activeAccount(for: row)
        return Button { dropdownID = row.id } label: {
            HStack(spacing: 6) {
                Image(systemName: "person.crop.circle")
                Text(active?.name ?? (row.signedIn ? "Default" : "Accounts")).lineLimit(1)
                Image(systemName: "chevron.down").font(.caption.weight(.semibold))
            }
            .padding(.horizontal, 9).frame(height: 25)
            .foregroundStyle(dropdownID == row.id ? Color.accentColor : Color.primary)
            .background(dropdownID == row.id ? Color.accentColor.opacity(0.12) : Color.secondary.opacity(0.10),
                        in: RoundedRectangle(cornerRadius: 7))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .frame(maxWidth: 148, alignment: .trailing)
        .anchorPreference(key: AccountAnchor.self, value: .bounds) { dropdownID == row.id ? $0 : nil }
        .accessibilityLabel("\(row.name) accounts")
        .accessibilityValue(active?.name ?? "Default")
        .accessibilityIdentifier("accounts-\(row.id)")
    }

    private func dropdown(_ row: ClientRow) -> some View {
        ClientAccountDropdown(manager: manager, row: row) { account in
            dropdownID = nil
            if let scoped = try? manager.accountRow(row, account: account), !scoped.signedIn {
                action = .reconnect(scoped, account)
            } else if manager.activeAccount(for: row)?.id != account?.id {
                activity.switchAccount(account, for: row, manager: manager)
            }
        } add: {
            dropdownID = nil
            action = .addAccount(row)
        } manage: {
            dropdownID = nil
            action = .accounts(row)
        }
    }

    private func statusColor(_ row: ClientRow) -> Color {
        if row.profile?.enabled == false { return .gray }
        return row.signedIn ? .green : .secondary
    }

    private func status(_ row: ClientRow) -> String {
        if row.profile?.enabled == false { return "Disabled" }
        if row.profile?.hasCredentials == true { return "Credentials saved" }
        if row.kind == .antigravity && manager.environmentOnly { return "Environment credentials" }
        if row.signedIn { return "Signed in" }
        return row.kind == .acp ? "Configured" : "Signed out"
    }

    private func catalogDetail(_ row: ClientRow) -> String {
        switch row.kind {
        case .native(.claude): "Anthropic’s command-line coding agent"
        case .native(.codex): "OpenAI’s command-line coding agent"
        case .antigravity: "Official Google Antigravity CLI (agy)"
        case .acp: row.entry.flatMap { $0.description.isEmpty ? nil : $0.description } ?? "Agent Client Protocol"
        }
    }

    private func menu(_ row: ClientRow) -> some View {
        Menu("Manage") {
            if row.supportsProfiles {
                Button("Manage Accounts…") { action = .accounts(row) }
                Button("Add Account…") { action = .addAccount(row) }
            }
            Button(row.signedIn ? "Sign In Again…" : "Sign In…") { action = .account(row, false) }
            if row.canSignOut { Button("Sign Out…") { action = .account(row, true) } }
            if row.canInstall {
                Divider()
                if let update = row.update {
                    Button("Update to \(update)…") { action = .install(row, true) }
                }
                if row.kind != .antigravity {
                    Button("Install Version…") { action = .install(row, false) }
                }
            }
            if row.kind != .acp || row.profile?.installation.registryID != nil {
                Button("Check for Updates") {
                    activity.run("Checking for updates…") {
                        try await manager.check(row, force: true)
                        let current = (manager.runtimes + manager.installed).first { $0.id == row.id }
                        if let update = current?.update {
                            activity.message = "\(row.name) \(update) is available."
                        } else if current?.version != nil && current?.latest != nil {
                            activity.message = "\(row.name) is up to date."
                        } else { throw ClientError("Couldn’t compare the installed and published versions.") }
                    }
                }
            }
            if let profile = row.profile {
                Divider()
                Button("Edit Client…") { action = .edit(profile) }
            }
            if row.removable {
                Divider()
                Button("Remove…", role: .destructive) { action = .remove(row) }
            }
        }
        .fixedSize().accessibilityLabel("Manage \(row.name)")
    }
}

struct ClientIcon: View {
    let row: ClientRow
    private var style: (String, Color) {
        switch row.kind {
        case .native(.claude): ("sun.max.fill", .orange)
        case .native(.codex): ("chevron.left.forwardslash.chevron.right", .blue)
        case .antigravity: ("arrow.up.forward", .indigo)
        case .acp: ("terminal", .teal)
        }
    }
    var body: some View {
        Image(systemName: style.0).font(.system(size: 19, weight: .semibold))
            .foregroundStyle(style.1)
            .frame(width: 40, height: 40)
            .background(style.1.opacity(0.12), in: RoundedRectangle(cornerRadius: 11))
            .accessibilityHidden(true)
    }
}
#endif
