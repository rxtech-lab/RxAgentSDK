#if os(macOS)
import RxAgentClients
import RxAgentCore
import SwiftUI

/// Presentable installation or update sheet for any managed client.
@MainActor
public struct AgentClientInstallSheet: View {
    private let manager: AgentClientManager
    private let clientID: AgentClientID
    private let entry: ACPRegistryEntry?
    private let updating: Bool
    private let completion: (String) -> Void

    public init(
        manager: AgentClientManager,
        clientID: AgentClientID,
        updating: Bool = false,
        completion: @escaping (String) -> Void = { _ in }
    ) {
        self.manager = manager
        self.clientID = clientID
        self.entry = nil
        self.updating = updating
        self.completion = completion
    }

    public init(
        manager: AgentClientManager,
        registryEntry: ACPRegistryEntry,
        updating: Bool = false,
        completion: @escaping (String) -> Void = { _ in }
    ) {
        self.manager = manager
        self.clientID = .acp(registryEntry.id)
        self.entry = registryEntry
        self.updating = updating
        self.completion = completion
    }

    private var resolvedRow: ClientRow? {
        if let existing = manager.clientRow(for: clientID) { return existing }
        if let entry {
            return ClientRow(kind: .acp, name: entry.name, latest: entry.version, entry: entry)
        }
        return nil
    }

    public var body: some View {
        if let row = resolvedRow {
            ClientInstallSheet(manager: manager, row: row, updating: updating, completion: completion)
        } else {
            ContentUnavailableView("Client Unavailable", systemImage: "exclamationmark.triangle")
                .frame(width: 420, height: 260)
        }
    }
}

/// Presentable sign-in, sign-out, or add-account sheet for any managed client.
@MainActor
public struct AgentClientAccountSheet: View {
    private let manager: AgentClientManager
    private let clientID: AgentClientID
    private let signingOut: Bool
    private let adding: Bool
    private let account: ClientAccount?
    private let completion: (String) -> Void

    public init(
        manager: AgentClientManager,
        clientID: AgentClientID,
        signingOut: Bool = false,
        adding: Bool = false,
        account: ClientAccount? = nil,
        completion: @escaping (String) -> Void = { _ in }
    ) {
        self.manager = manager
        self.clientID = clientID
        self.signingOut = signingOut
        self.adding = adding
        self.account = account
        self.completion = completion
    }

    public var body: some View {
        if let row = manager.clientRow(for: clientID) {
            ClientAccountSheet(
                manager: manager,
                row: row,
                signingOut: signingOut,
                account: account ?? (adding ? nil : manager.activeAccount(for: row)),
                adding: adding,
                completion: completion
            )
        } else {
            ContentUnavailableView("Client Unavailable", systemImage: "person.crop.circle.badge.exclamationmark")
                .frame(width: 420, height: 260)
        }
    }
}

/// Presentable account-management sheet for switching, adding, or signing out of accounts.
@MainActor
public struct AgentClientAccountsSheet: View {
    private let manager: AgentClientManager
    private let clientID: AgentClientID

    public init(manager: AgentClientManager, clientID: AgentClientID) {
        self.manager = manager
        self.clientID = clientID
    }

    public var body: some View {
        if let row = manager.clientRow(for: clientID) {
            ClientAccountsSheet(manager: manager, row: row)
        } else {
            ContentUnavailableView("Client Unavailable", systemImage: "person.2.slash")
                .frame(width: 420, height: 260)
        }
    }
}

/// Presentable editor sheet for creating or updating custom/ACP client profiles.
@MainActor
public struct AgentClientEditorSheet: View {
    private let manager: AgentClientManager
    private let profile: ACPClientProfile?
    private let completion: (String) -> Void

    public init(
        manager: AgentClientManager,
        profile: ACPClientProfile? = nil,
        completion: @escaping (String) -> Void = { _ in }
    ) {
        self.manager = manager
        self.profile = profile
        self.completion = completion
    }

    public var body: some View {
        ClientEditorSheet(manager: manager, profile: profile, completion: completion)
    }
}
#endif
