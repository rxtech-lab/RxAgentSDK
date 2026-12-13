#if os(macOS)
import Foundation
import RxAgentClients
import RxAgentCore

/// A nil selection leaves the user's original command-line configuration intact.
/// Only labels and opaque identifiers are persisted here. Each CLI owns its login.
struct NativeAccounts: Codable, Equatable {
    var accounts: [ClientAccount] = []
    var activeID: UUID?
    var active: ClientAccount? { accounts.first { $0.id == activeID } }

    static func load(from file: URL) throws -> [String: NativeAccounts] {
        guard FileManager.default.fileExists(atPath: file.path) else { return [:] }
        let values = try JSONDecoder().decode([String: NativeAccounts].self, from: Data(contentsOf: file))
        let ids = values.values.flatMap { $0.accounts.map(\.id) }
        guard Set(ids).count == ids.count, values.values.allSatisfy({ $0.activeID == nil || $0.active != nil }) else {
            throw ClientError("Couldn’t identify the selected accounts. Check the account settings file.")
        }
        return values
    }
}

extension AgentClientManager {
    var nativeAccountsFile: URL {
        store.file.deletingPathExtension().appendingPathExtension("accounts.json")
    }

    public func activeAccountDirectory(for runtime: AgentRuntimeInstaller.Runtime) -> URL? {
        nativeAccounts[runtime.rawValue]?.active.map(store.accountDirectory(for:))
    }

    /// Use for initial construction and whenever revision changes while the agent is idle.
    public func configuredClients() throws -> [any AgentClient] {
        if let storageError { throw ClientError(storageError) }
        return [
            ClaudeCodeClient(accountDirectory: activeAccountDirectory(for: .claude)),
            CodexClient(accountDirectory: activeAccountDirectory(for: .codex))
        ] as [any AgentClient] + (try configuredACPClients())
    }

    func accounts(for row: ClientRow) -> [ClientAccount] {
        row.profile?.accounts ?? nativeAccounts[row.id]?.accounts ?? []
    }

    /// A signed-in CLI default has no named profile. Conversely, a signed-out
    /// default may have saved profiles that can be selected or reconnected.
    func shouldOfferSignIn(for row: ClientRow) -> Bool {
        row.isInstalled && !row.signedIn && accounts(for: row).isEmpty
    }

    func activeAccount(for row: ClientRow) -> ClientAccount? {
        row.profile?.activeAccount ?? nativeAccounts[row.id]?.active
    }

    func accountNameAvailable(_ name: String, for row: ClientRow) -> Bool {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return !trimmed.isEmpty && trimmed.count <= 64 &&
            !(["Default"] + accounts(for: row).map(\.name)).contains {
                $0.localizedCaseInsensitiveCompare(trimmed) == .orderedSame
            }
    }

    /// Resolve the account against the latest saved installation, including its
    /// own logout capability, even when managing an inactive profile.
    func accountRow(_ row: ClientRow, account: ClientAccount?) throws -> ClientRow {
        var result = row
        if let profile = row.profile {
            guard var current = profiles.first(where: { $0.id == profile.id }) else {
                throw ACPClientRegistry.InstallError.wrongClient
            }
            try current.selectAccount(account?.id)
            result.profile = current
            result.signedIn = current.hasAccount
        } else if let account {
            guard accounts(for: row).contains(where: { $0.id == account.id }) else {
                throw ClientError("This account is no longer available.")
            }
            result.signedIn = !expiredAccounts.contains(account.id)
        } else {
            result.signedIn = signedIn.contains(row.id)
        }
        return result
    }

    public func accounts(for clientID: AgentClientID) -> [ClientAccount] {
        guard let row = clientRow(for: clientID) else { return [] }
        return accounts(for: row)
    }

    public func activeAccount(for clientID: AgentClientID) -> ClientAccount? {
        clientRow(for: clientID).flatMap { activeAccount(for: $0) }
    }

    func clientRow(for clientID: AgentClientID) -> ClientRow? {
        (runtimes + installed).first { $0.clientID == clientID }
    }

    /// Switch only this client. Pass nil to use the original CLI account.
    public func selectAccount(_ id: UUID?, for clientID: AgentClientID) throws {
        guard let row = clientRow(for: clientID), row.supportsProfiles else {
            throw ClientError("This client doesn’t support account switching.")
        }
        guard id != activeAccount(for: row)?.id else { return }
        if var profile = row.profile {
            try profile.selectAccount(id)
            try save(profile)
        } else {
            var selection = nativeAccounts[row.id] ?? NativeAccounts()
            guard id == nil || selection.accounts.contains(where: { $0.id == id }) else {
                throw ClientError("This account is no longer available.")
            }
            selection.activeID = id
            try saveNative(selection, for: row.id)
        }
    }

    /// Called only after the CLI has confirmed the result of the operation.
    func recordNativeLogin(_ account: ClientAccount?, for row: ClientRow, signingOut: Bool) throws {
        guard case .native = row.kind else { throw ClientError("Unknown command-line client.") }
        var selection = nativeAccounts[row.id] ?? NativeAccounts()
        if let account {
            if signingOut {
                selection.accounts.removeAll { $0.id == account.id }
                if selection.activeID == account.id { selection.activeID = nil }
            } else {
                if !selection.accounts.contains(where: { $0.id == account.id }) {
                    guard accountNameAvailable(account.name, for: row) else {
                        throw ClientError("Choose a different account name.")
                    }
                    selection.accounts.append(account)
                }
                selection.activeID = account.id
            }
            try saveNative(selection, for: row.id)
            expiredAccounts.remove(account.id)
        } else {
            if signingOut { signedIn.remove(row.id) }
            else { signedIn.insert(row.id) }
            if !signingOut && selection.activeID != nil {
                selection.activeID = nil
                try saveNative(selection, for: row.id)
            } else { revision += 1 }
        }
    }

    private func saveNative(_ selection: NativeAccounts, for key: String) throws {
        if let storageError { throw ClientError(storageError) }
        var updated = nativeAccounts
        updated[key] = selection
        try FileManager.default.createDirectory(at: nativeAccountsFile.deletingLastPathComponent(),
                                                withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try JSONEncoder().encode(updated).write(to: nativeAccountsFile, options: .atomic)
        nativeAccounts = updated
        revision += 1
    }
}

extension ClientRow {
    var supportsProfiles: Bool { kind != .antigravity }

    var clientID: AgentClientID {
        switch kind {
        case .native(.claude): .claudeCode
        case .native(.codex): .codex
        case .antigravity: .antigravity
        case .acp: .acp(profile?.installation.registryID ?? profile?.id ?? id)
        }
    }
}
#endif
