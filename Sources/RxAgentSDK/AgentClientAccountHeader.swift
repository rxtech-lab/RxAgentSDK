#if os(macOS)
import AgentChatUI
import AgentManagementUI
import RxAgentClients
import RxAgentCore
import SwiftUI

public extension View {
    /// Displays the active client's account chip and quick account switcher at
    /// the top of the built-in composer model picker popover.
    func agentClientAccounts(manager: AgentClientManager) -> some View {
        modifier(AgentClientAccountHeaderModifier(manager: manager))
    }
}

private struct AgentClientAccountHeaderModifier: ViewModifier {
    let manager: AgentClientManager

    @State private var sheet: Sheet?
    @State private var errorMessage: String?

    private enum Sheet: Identifiable {
        case install(AgentClientID)
        case signIn(AgentClientID, ClientAccount?)
        case addAccount(AgentClientID)
        case accounts(AgentClientID)
        case settings

        var id: String {
            switch self {
            case .install(let id): "install-\(id.rawValue)"
            case .signIn(let id, let account): "signin-\(id.rawValue)-\(account?.id.uuidString ?? "default")"
            case .addAccount(let id): "add-\(id.rawValue)"
            case .accounts(let id): "accounts-\(id.rawValue)"
            case .settings: "settings"
            }
        }
    }

    func body(content: Content) -> some View {
        content
            .agentModelPickerHeader { clientID, dismissPopover in
                AgentComposerAccountChip(
                    manager: manager,
                    clientID: clientID,
                    onPresent: { target in
                        dismissPopover()
                        sheet = target
                    },
                    onError: { message in
                        dismissPopover()
                        errorMessage = message
                    }
                )
            }
            .sheet(item: $sheet) { active in
                switch active {
                case .install(let clientID):
                    AgentClientInstallSheet(manager: manager, clientID: clientID)
                case .signIn(let clientID, let account):
                    AgentClientAccountSheet(manager: manager, clientID: clientID, account: account)
                case .addAccount(let clientID):
                    AgentClientAccountSheet(manager: manager, clientID: clientID, adding: true)
                case .accounts(let clientID):
                    AgentClientAccountsSheet(manager: manager, clientID: clientID)
                case .settings:
                    AgentClientSettingsView(manager: manager)
                }
            }
            .alert("Agent Account Error", isPresented: Binding(
                get: { errorMessage != nil },
                set: { if !$0 { errorMessage = nil } }
            )) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(errorMessage ?? "")
            }
    }

    private struct AgentComposerAccountChip: View {
        let manager: AgentClientManager
        let clientID: AgentClientID
        let onPresent: (Sheet) -> Void
        let onError: (String) -> Void

        @State private var hovering = false

        private var clientName: String {
            switch clientID {
            case .claudeCode: "Claude Code"
            case .codex: "Codex"
            case .antigravity: "Google Antigravity"
            default:
                manager.profiles.first {
                    AgentClientID.acp($0.id) == clientID
                        || $0.installation.registryID.map { AgentClientID.acp($0) } == clientID
                }?.installation.name ?? clientID.rawValue
            }
        }

        private var isManagedClient: Bool {
            switch clientID {
            case .claudeCode, .codex, .antigravity: true
            default: clientID.rawValue.hasPrefix("acp:")
            }
        }

        var body: some View {
            if isManagedClient {
                let readiness = manager.readiness(for: clientID)
                if manager.hasLoaded || readiness.state != .notInstalled {
                    if readiness.state == .ready {
                        readyChip(readiness)
                    } else {
                        attentionChip(readiness)
                    }
                }
            }
        }

        private func chip<LabelContent: View>(
            tint: Color? = nil,
            @ViewBuilder content: () -> LabelContent
        ) -> some View {
            HStack(spacing: 5) { content() }
                .font(.caption.weight(.medium))
                .padding(.leading, 3)
                .padding(.trailing, 8)
                .padding(.vertical, 3)
                .background(
                    Capsule().fill((tint ?? .primary).opacity(hovering ? 0.16 : (tint == nil ? 0.07 : 0.12)))
                )
                .contentShape(Capsule())
        }

        private func avatar(for name: String) -> some View {
            let initial = String(name.trimmingCharacters(in: .whitespacesAndNewlines).prefix(1)).uppercased()
            return Text(initial.isEmpty ? "D" : initial)
                .font(.system(size: 9, weight: .bold))
                .foregroundStyle(.white)
                .frame(width: 16, height: 16)
                .background(Color.indigo, in: Circle())
                .accessibilityHidden(true)
        }

        @ViewBuilder
        private func readyChip(_ readiness: AgentClientReadiness) -> some View {
            let accountName = readiness.activeAccountName ?? "Default"
            let identity = readiness.activeAccountIdentity.flatMap { $0.contains("@") ? $0 : nil }
            let detail = [clientName, identity ?? (readiness.isSignedIn ? "Signed in" : nil)]
                .compactMap { $0 }
                .joined(separator: " · ")
            let supportsAccounts = clientID != .antigravity

            let label = chip {
                avatar(for: accountName)
                Text(verbatim: accountName)
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(maxWidth: 160)
                    .fixedSize(horizontal: true, vertical: false)
                if supportsAccounts {
                    Image(systemName: "chevron.down")
                        .font(.system(size: 8, weight: .bold))
                        .foregroundStyle(.secondary)
                }
            }

            if supportsAccounts {
                let accounts = manager.accounts(for: clientID)
                let active = manager.activeAccount(for: clientID)
                Menu {
                    Section(detail) {
                        Button {
                            switchAccount(nil)
                        } label: {
                            if active == nil {
                                Label("Default", systemImage: "checkmark")
                            } else {
                                Text("Default")
                            }
                        }
                        ForEach(accounts) { account in
                            Button {
                                switchAccount(account)
                            } label: {
                                if active?.id == account.id {
                                    Label(account.name, systemImage: "checkmark")
                                } else {
                                    Text(verbatim: account.name)
                                }
                            }
                        }
                    }
                    Divider()
                    Button("Add Account…", systemImage: "person.badge.plus") {
                        onPresent(.addAccount(clientID))
                    }
                    Button("Manage Accounts…", systemImage: "person.2") {
                        onPresent(.accounts(clientID))
                    }
                } label: {
                    label
                }
                .menuStyle(.button)
                .buttonStyle(.plain)
                .menuIndicator(.hidden)
                .fixedSize()
                .onHover { hovering = $0 }
                .animation(.easeOut(duration: 0.12), value: hovering)
                .help("Switch \(clientName) account")
                .accessibilityLabel("\(clientName) account")
                .accessibilityValue(accountName)
                .accessibilityIdentifier("agent-composer-account-menu")
            } else {
                label
                    .fixedSize()
                    .help(detail)
                    .accessibilityElement(children: .combine)
            }
        }

        private func switchAccount(_ account: ClientAccount?) {
            do {
                try manager.selectAccount(account?.id, for: clientID)
            } catch {
                onError(error.localizedDescription)
            }
        }

        private func attentionChip(_ readiness: AgentClientReadiness) -> some View {
            let info = attentionInfo(readiness.state)
            return Button {
                perform(readiness.state)
            } label: {
                chip(tint: info.tint) {
                    Group {
                        if readiness.state == .authenticating {
                            ProgressView().controlSize(.mini)
                        } else {
                            Image(systemName: info.icon)
                                .font(.system(size: 11, weight: .semibold))
                        }
                    }
                    .foregroundStyle(info.tint)
                    .frame(width: 16, height: 16)
                    Text(verbatim: info.title)
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Text(info.action)
                        .foregroundStyle(info.tint)
                        .lineLimit(1)
                }
            }
            .buttonStyle(.plain)
            .fixedSize()
            .onHover { hovering = $0 }
            .animation(.easeOut(duration: 0.12), value: hovering)
            .help(clientName)
            .accessibilityIdentifier("agent-composer-account-action")
        }

        private func attentionInfo(_ state: AgentClientReadiness.State) -> (icon: String, title: String, action: String, tint: Color) {
            switch state {
            case .notInstalled:
                ("arrow.down.circle.fill", "Not installed", "Install…", .accentColor)
            case .incompleteConfiguration:
                ("wrench.and.screwdriver.fill", "Configuration incomplete", "Configure…", .orange)
            case .authRequired:
                ("person.crop.circle.badge.exclamationmark", "Sign-in required", "Sign In…", .orange)
            case .authExpired:
                ("clock.badge.exclamationmark", "Session expired", "Sign In…", .orange)
            case .authenticating:
                ("person.crop.circle", "Signing in…", "View…", .blue)
            case .disabled:
                ("pause.circle.fill", "Disabled in Settings", "Settings…", .gray)
            case .ready:
                ("checkmark.circle.fill", "Ready", "Accounts…", .green)
            }
        }

        private func perform(_ state: AgentClientReadiness.State) {
            switch state {
            case .notInstalled:
                onPresent(.install(clientID))
            case .incompleteConfiguration, .disabled:
                onPresent(.settings)
            case .authRequired, .authExpired, .authenticating, .ready:
                onPresent(.signIn(clientID, nil))
            }
        }
    }
}
#endif
