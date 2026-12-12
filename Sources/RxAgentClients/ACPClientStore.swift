#if os(macOS)
import Foundation
import Security

/// A user-named login. Its UUID picks a private directory, independent of the
/// display name. Only Keychain references, never secret values, are Codable.
public struct ClientAccount: Codable, Hashable, Identifiable, Sendable {
    public let id: UUID
    public var name: String
    public fileprivate(set) var authMethodID: String?
    public fileprivate(set) var terminalMethodID: String?
    public fileprivate(set) var supportsLogout = false
    public fileprivate(set) var credentialID: UUID?
    public var hasCredentials: Bool { credentialID != nil }

    public init(id: UUID = UUID(), name: String) {
        self.id = id
        self.name = name
    }
}

/// One installation may have several logins. The implicit default continues
/// using the original CLI configuration and the original on-disk JSON keys.
public struct ACPClientProfile: Codable, Hashable, Identifiable, Sendable {
    public var id: String { installation.id }
    public var installation: ACPInstallation
    public var enabled: Bool
    private var defaultTerminalMethodID: String?
    private var defaultSupportsLogout = false
    private var defaultCredentialID: UUID?
    private var namedAccounts: [ClientAccount]?
    public private(set) var activeAccountID: UUID?

    private enum CodingKeys: String, CodingKey {
        case installation, enabled, activeAccountID
        case namedAccounts = "accounts"
        case defaultTerminalMethodID = "terminalMethodID"
        case defaultSupportsLogout = "supportsLogout"
        case defaultCredentialID = "credentialID"
    }

    public var accounts: [ClientAccount] { namedAccounts ?? [] }
    public var activeAccount: ClientAccount? { accounts.first { $0.id == activeAccountID } }
    public var authMethodID: String? {
        activeAccountID == nil ? installation.authMethodID : activeAccount?.authMethodID
    }
    public var terminalMethodID: String? {
        get { activeAccountID == nil ? defaultTerminalMethodID : activeAccount?.terminalMethodID }
        set {
            if let index = accounts.firstIndex(where: { $0.id == activeAccountID }) {
                namedAccounts?[index].terminalMethodID = newValue
            } else { defaultTerminalMethodID = newValue }
        }
    }
    public var supportsLogout: Bool {
        get { activeAccountID == nil ? defaultSupportsLogout : activeAccount?.supportsLogout == true }
        set {
            if let index = accounts.firstIndex(where: { $0.id == activeAccountID }) {
                namedAccounts?[index].supportsLogout = newValue
            } else { defaultSupportsLogout = newValue }
        }
    }
    public var credentialID: UUID? {
        activeAccountID == nil ? defaultCredentialID : activeAccount?.credentialID
    }
    public var hasCredentials: Bool { credentialID != nil }
    public var hasDefaultAccount: Bool {
        defaultCredentialID != nil || defaultTerminalMethodID != nil || installation.authMethodID != nil
    }
    public var hasAccount: Bool { activeAccount != nil || (activeAccountID == nil && hasDefaultAccount) }

    fileprivate var credentialIDs: [UUID] {
        accounts.compactMap(\.credentialID) + [defaultCredentialID].compactMap { $0 }
    }

    public init(installation: ACPInstallation, enabled: Bool = true) {
        self.installation = installation
        self.enabled = enabled
    }

    public mutating func selectAccount(_ id: UUID?) throws {
        if let id, !accounts.contains(where: { $0.id == id }) {
            throw ACPAuthenticationError.methodUnavailable
        }
        activeAccountID = id
    }

    /// A successful sign-in selects that account. Sign-out only deselects the
    /// account if it was active. Other accounts keep their original credentials.
    public mutating func recordSignIn(method: ACPAuthMethod?, supportsLogout: Bool, account: ClientAccount? = nil) {
        var authID: String?
        var terminalID: String?
        var key: UUID?
        switch method?.kind {
        case .agent: authID = method?.id
        case .terminal: terminalID = method?.id
        case .envVar: key = UUID()
        case nil: break
        }

        if var account {
            var updated = accounts
            let index = updated.firstIndex { $0.id == account.id }
            if method != nil {
                account.authMethodID = authID
                account.terminalMethodID = terminalID
                account.credentialID = key
                account.supportsLogout = supportsLogout
                if let index { updated[index] = account } else { updated.append(account) }
                activeAccountID = account.id
            } else if let index {
                updated.remove(at: index)
                if activeAccountID == account.id { activeAccountID = nil }
            }
            namedAccounts = updated.isEmpty ? nil : updated
        } else {
            installation.authMethodID = authID
            defaultTerminalMethodID = terminalID
            defaultCredentialID = key
            defaultSupportsLogout = method != nil && supportsLogout
            if method != nil { activeAccountID = nil }
        }
    }

    public mutating func clearAccounts() {
        namedAccounts = nil
        activeAccountID = nil
        recordSignIn(method: nil, supportsLogout: false)
    }
}

/// Stores the host's client list in Application Support. Credential values
/// supplied via the sign-in form are separate Keychain items.
public struct ACPClientStore: Sendable {
    public let file: URL
    private let service: String

    public init(file: URL? = nil, service: String? = nil) {
        let host = Bundle.main.bundleIdentifier ?? "RxAgentSDK"
        self.file = file ?? URL.applicationSupportDirectory
            .appending(path: host).appending(path: "AgentClients/clients.json")
        self.service = service ?? host + ".RxAgentSDK.ACP"
    }

    public func load() throws -> [ACPClientProfile] {
        guard FileManager.default.fileExists(atPath: file.path) else { return [] }
        return try JSONDecoder().decode([ACPClientProfile].self, from: Data(contentsOf: file))
    }

    public func accountDirectory(for account: ClientAccount) -> URL {
        file.deletingLastPathComponent().appending(path: "Accounts", directoryHint: .isDirectory)
            .appending(path: account.id.uuidString, directoryHint: .isDirectory)
    }

    /// Builds the chat client with the selected account's Keychain item.
    public func makeClient(for profile: ACPClientProfile) throws -> ACPClient {
        guard profile.activeAccountID == profile.activeAccount?.id else {
            throw ACPAuthenticationError.methodUnavailable
        }
        var configured = profile
        if let key = profile.credentialID {
            var query = attributes(key)
            query[kSecReturnData] = true
            var output: CFTypeRef?
            let status = SecItemCopyMatching(query as CFDictionary, &output)
            guard status == errSecSuccess, let data = output as? Data else { throw keychainError(status) }
            let credentials = try JSONDecoder().decode([String: String].self, from: data)
            configured.installation.extraEnvironment.merge(credentials) { _, new in new }
        }
        return try makeClient(for: configured, account: profile.activeAccount)
    }

    /// Used during authentication, including before a new account is saved.
    /// Never reads another login's Keychain item while discovering methods.
    public func makeClient(for profile: ACPClientProfile, account: ClientAccount?) throws -> ACPClient {
        guard let account else { return profile.installation.makeClient() }
        let home = accountDirectory(for: account)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        var installation = profile.installation
        installation.authMethodID = account.authMethodID
        installation.extraEnvironment.merge([
            "HOME": home.path,
            "XDG_CONFIG_HOME": home.appending(path: ".config").path,
            "XDG_DATA_HOME": home.appending(path: ".local/share").path,
            "XDG_STATE_HOME": home.appending(path: ".local/state").path,
            "XDG_CACHE_HOME": home.appending(path: ".cache").path,
        ]) { _, scoped in scoped }
        var client = installation.makeClient()
        client.sessionScope = home.standardizedFileURL.path
        return client
    }

    /// A sign-in writes a fresh Keychain item before committing the new list.
    /// Failed writes preserve the previous sign-in. Deleting a profile also
    /// removes its credential item.
    public func save(_ profiles: [ACPClientProfile], replacing previous: [ACPClientProfile],
                     credentials: [String: String] = [:]) throws {
        let before = Set(previous.flatMap(\.credentialIDs))
        let after = Set(profiles.flatMap(\.credentialIDs))
        let added = after.subtracting(before)
        guard added.count <= 1, added.isEmpty == credentials.isEmpty else {
            throw ACPAuthenticationError.methodUnavailable
        }
        let data = try JSONEncoder().encode(profiles)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(),
                                                withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        if let key = added.first {
            var item = attributes(key)
            item[kSecValueData] = try JSONEncoder().encode(credentials)
            item[kSecAttrLabel] = "ACP client credentials"
            let status = SecItemAdd(item as CFDictionary, nil)
            guard status == errSecSuccess else { throw keychainError(status) }
        }
        do {
            try data.write(to: file, options: .atomic)
        } catch {
            if let key = added.first { SecItemDelete(attributes(key) as CFDictionary) }
            throw error
        }
        for key in before.subtracting(after) {
            let status = SecItemDelete(attributes(key) as CFDictionary)
            if status != errSecSuccess, status != errSecItemNotFound { throw keychainError(status) }
        }
    }

    private func attributes(_ key: UUID) -> [CFString: Any] {
        [kSecClass: kSecClassGenericPassword, kSecAttrService: service, kSecAttrAccount: key.uuidString]
    }

    private func keychainError(_ status: OSStatus) -> NSError {
        NSError(domain: NSOSStatusErrorDomain, code: Int(status), userInfo: [
            NSLocalizedDescriptionKey: SecCopyErrorMessageString(status, nil) as String? ?? "Could not access Keychain."
        ])
    }
}
#endif
