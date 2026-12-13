#if os(macOS)
import RxAgentClients
import SwiftUI

private struct AccountBadge: View {
    let account: ClientAccount?
    private let size: CGFloat = 32
    private var tint: Color { account == nil ? .secondary : .accentColor }

    var body: some View {
        Group {
            if let account {
                Text(String(account.name.prefix(1)).uppercased()).font(.system(size: size * 0.46, weight: .semibold))
            } else {
                Image(systemName: "person.fill").font(.system(size: size * 0.44))
            }
        }
        .foregroundStyle(tint)
        .frame(width: size, height: size)
        .background(tint.opacity(0.12), in: Circle())
        .accessibilityHidden(true)
    }
}

extension ClientActivity {
    func switchAccount(_ account: ClientAccount?, for row: ClientRow, manager: AgentClientManager) {
        run("Switching accounts…") {
            try Task.checkCancellation()
            try manager.selectAccount(account?.id, for: row.clientID)
            self.message = "\(row.name) is using \(account?.name ?? "Default")."
        }
    }
}

struct ClientAccountsSheet: View {
    let manager: AgentClientManager
    let row: ClientRow
    @Environment(\.dismiss) private var dismiss
    @State private var activity = ClientActivity()
    @State private var operation: Operation?

    private struct Operation: Identifiable {
        let id = UUID()
        let row: ClientRow
        var account: ClientAccount?
        var adding = false
        var signingOut = false
    }

    private var current: ClientRow { manager.clientRow(for: row.clientID) ?? row }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                ClientIcon(row: row)
                VStack(alignment: .leading, spacing: 3) {
                    Text("\(row.name) Accounts").font(.title2.weight(.semibold))
                    if row.supportsProfiles {
                        Text("Choose the account to use for new chats.").foregroundStyle(.secondary)
                    }
                }
                Spacer()
                if row.supportsProfiles {
                    Button("Add Account", systemImage: "plus") {
                        operation = Operation(row: current, adding: true)
                    }
                }
            }
            .padding(22)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    VStack(spacing: 0) {
                        entry(nil)
                        ForEach(manager.accounts(for: current)) { account in
                            Divider().padding(.leading, 60)
                            entry(account)
                        }
                    }
                    .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 12))
                    .overlay(RoundedRectangle(cornerRadius: 12).stroke(.quaternary))
                    if row.supportsProfiles {
                        Label("Switching starts a new chat if this client has already participated in the conversation.",
                              systemImage: "bubble.left.and.bubble.right")
                            .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(22)
            }
            .scrollBounceBehavior(.basedOnSize)
            Divider()
            HStack {
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
            }.padding(18)
        }
        .frame(width: 550)
        .frame(minHeight: 430, idealHeight: 448, maxHeight: .infinity, alignment: .top)
        .clientActivity(activity)
        .sheet(item: $operation) { action in
            ClientAccountSheet(manager: manager, row: action.row, signingOut: action.signingOut,
                               account: action.account, adding: action.adding) { activity.message = $0 }
        }
    }

    @ViewBuilder private func entry(_ account: ClientAccount?) -> some View {
        if let target = try? manager.accountRow(current, account: account) {
            let active = manager.activeAccount(for: current)?.id == account?.id
            let name = account?.name ?? "Default"
            HStack(spacing: 12) {
                AccountBadge(account: account)
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 8) {
                        Text(name).fontWeight(.semibold).lineLimit(1)
                        if active {
                            Text("Active").font(.caption.weight(.medium)).foregroundStyle(Color.accentColor)
                                .padding(.horizontal, 7).padding(.vertical, 2)
                                .background(Color.accentColor.opacity(0.11), in: Capsule())
                        }
                    }
                    Text(target.signedIn ? (account == nil ? "CLI default" : "Signed in") : "Sign-in required")
                        .font(.callout).foregroundStyle(.secondary)
                }
                Spacer()
                if !target.signedIn {
                    Button("Sign In…") { operation = Operation(row: target, account: account) }
                } else if !active {
                    Button("Switch") { activity.switchAccount(account, for: current, manager: manager) }
                        .accessibilityLabel("Switch to \(name)")
                }
                if target.canSignOut {
                    Menu {
                        Button("Sign Out…", role: .destructive) {
                            operation = Operation(row: target, account: account, signingOut: true)
                        }
                    } label: {
                        Image(systemName: "ellipsis.circle").font(.title3)
                    }
                    .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                    .accessibilityLabel("Manage \(name)")
                }
            }
            .padding(.horizontal, 15).frame(height: 65)
        }
    }
}
#endif
