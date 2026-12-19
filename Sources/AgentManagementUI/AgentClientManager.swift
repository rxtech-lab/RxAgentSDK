#if os(macOS)
import AppKit
import Observation
import RxAgentClients
import RxAgentCore
import RxAgentProcess

typealias NativeRuntime = AgentRuntimeInstaller.Runtime

/// Observable readiness state for any managed agent client, suitable for
/// onboarding, Settings, and chat composer pickers.
public struct AgentClientReadiness: Sendable, Equatable {
    public enum State: String, Sendable, Equatable {
        case notInstalled
        case incompleteConfiguration
        case authRequired
        case authExpired
        case authenticating
        case ready
        case disabled
    }

    public let clientID: AgentClientID
    public let state: State
    public let installedVersion: String?
    public let latestVersion: String?
    public let updateVersion: String?
    public let executablePath: String?
    public let isManaged: Bool
    public let isSignedIn: Bool
    public let activeAccountName: String?
    public let activeAccountIdentity: String?

    public init(
        clientID: AgentClientID,
        state: State,
        installedVersion: String? = nil,
        latestVersion: String? = nil,
        updateVersion: String? = nil,
        executablePath: String? = nil,
        isManaged: Bool = false,
        isSignedIn: Bool = false,
        activeAccountName: String? = nil,
        activeAccountIdentity: String? = nil
    ) {
        self.clientID = clientID
        self.state = state
        self.installedVersion = installedVersion
        self.latestVersion = latestVersion
        self.updateVersion = updateVersion
        self.executablePath = executablePath
        self.isManaged = isManaged
        self.isSignedIn = isSignedIn
        self.activeAccountName = activeAccountName
        self.activeAccountIdentity = activeAccountIdentity
    }
}

/// Runtime state for AgentClientSettingsView. Keep this object in the host to
/// share the configured clients between the settings window and the chat.
@MainActor @Observable
public final class AgentClientManager {
    public let store: ACPClientStore
    public let registry: ACPClientRegistry
    public internal(set) var profiles: [ACPClientProfile] = []
    public internal(set) var antigravity: AntigravityInstallation?
    public internal(set) var catalog: [ACPRegistryEntry] = []
    public internal(set) var revision = 0

    var native: [NativeRuntime: NativeAgentRuntime.Installation] = [:]
    var signedIn: Set<String> = []
    var accountIdentities: [String: String] = [:]
    var nativeAccounts: [String: NativeAccounts] = [:]
    var expiredAccounts: Set<UUID> = []
    var authenticatingClientIDs: Set<AgentClientID> = []
    var latest: [String: String] = [:]
    var registryError: String?
    var storageError: String?
    var refreshing = false
    var loaded = false
    var environmentOnly = false

    public var isRefreshing: Bool { refreshing }
    public var hasLoaded: Bool { loaded }
    public var lastStorageError: String? { storageError }
    public var lastRegistryError: String? { registryError }
    public var isAntigravityEnvironmentOnly: Bool { environmentOnly }

    public func nativeInstallation(for runtime: AgentRuntimeInstaller.Runtime) -> NativeAgentRuntime.Installation? {
        native[runtime]
    }

    public func isSignedIn(for clientID: AgentClientID) -> Bool {
        clientRow(for: clientID)?.signedIn ?? false
    }

    public func activeAccountExpired(for clientID: AgentClientID) -> Bool {
        guard let row = clientRow(for: clientID), let active = activeAccount(for: row) else { return false }
        return expiredAccounts.contains(active.id)
    }

    public func activeAccountIdentity(for clientID: AgentClientID) -> String? {
        guard let row = clientRow(for: clientID) else { return nil }
        if let active = activeAccount(for: row) {
            return accountIdentities["\(row.id)::\(active.id.uuidString)"]
        }
        return accountIdentities[row.id]
    }

    public func latestVersion(for clientID: AgentClientID) -> String? {
        clientRow(for: clientID)?.latest
    }

    public func updateAvailable(for clientID: AgentClientID) -> String? {
        clientRow(for: clientID)?.update
    }

    public func readiness(for clientID: AgentClientID) -> AgentClientReadiness {
        guard let row = clientRow(for: clientID) else {
            return AgentClientReadiness(clientID: clientID, state: .notInstalled)
        }
        let active = activeAccount(for: row)
        let identity = activeAccountIdentity(for: clientID)
        let state: AgentClientReadiness.State
        if row.profile?.enabled == false {
            state = .disabled
        } else if !row.isInstalled {
            state = .notInstalled
        } else if authenticatingClientIDs.contains(clientID) {
            state = .authenticating
        } else if let profile = row.profile, !Self.isLaunchConfigured(profile.installation.launch) {
            state = .incompleteConfiguration
        } else if let active, expiredAccounts.contains(active.id) {
            state = .authExpired
        } else if row.kind != .acp && !row.signedIn {
            state = .authRequired
        } else {
            state = .ready
        }
        return AgentClientReadiness(
            clientID: clientID,
            state: state,
            installedVersion: row.version,
            latestVersion: row.latest,
            updateVersion: row.update,
            executablePath: row.path,
            isManaged: row.removable,
            isSignedIn: row.signedIn,
            activeAccountName: active?.name,
            activeAccountIdentity: identity
        )
    }

    private static func isLaunchConfigured(_ launch: ACPClient.Launch) -> Bool {
        switch launch {
        case .binary(let path, _): !path.isEmpty && FileManager.default.isExecutableFile(atPath: path)
        case .npx(let package, _), .uvx(let package, _): !package.isEmpty
        case .custom(let command, _): !command.isEmpty
        }
    }

    /// Strict client lookup by identifier. Never falls back to another ACP client.
    public func client(for clientID: AgentClientID) throws -> (any AgentClient)? {
        if let storageError { throw ClientError(storageError) }
        switch clientID {
        case .claudeCode:
            guard let installation = native[.claude] else { return nil }
            return ClaudeCodeClient(
                binaryPath: installation.executablePath,
                accountDirectory: activeAccountDirectory(for: .claude)
            )
        case .codex:
            guard let installation = native[.codex] else { return nil }
            return CodexClient(
                binaryPath: installation.executablePath,
                accountDirectory: activeAccountDirectory(for: .codex)
            )
        case .antigravity:
            guard let agy = antigravity else { return nil }
            return ACPClient(
                command: agy.executablePath,
                args: agy.arguments,
                displayName: "Google Antigravity",
                id: .antigravity,
                capabilities: .antigravityDefaults,
                readTextFileCapability: false,
                writeTextFileCapability: false
            )
        default:
            guard let profile = profiles.first(where: {
                $0.enabled && (AgentClientID.acp($0.id) == clientID ||
                    ($0.installation.registryID.map { AgentClientID.acp($0) } == clientID))
            }) else { return nil }
            return try store.makeClient(for: profile)
        }
    }

    public func availableVersions(for clientID: AgentClientID) async throws -> [String] {
        guard let row = clientRow(for: clientID) else { throw ACPClientRegistry.InstallError.incompatible }
        return try await versions(row)
    }

    public func install(
        clientID: AgentClientID,
        version: String = "latest",
        progress: (@Sendable (ClientTransfer) -> Void)? = nil
    ) async throws {
        guard let row = clientRow(for: clientID) else { throw ACPClientRegistry.InstallError.incompatible }
        try await install(row, version: version, progress: progress ?? { _ in })
    }

    public func installRegistryAgent(
        _ entry: ACPRegistryEntry,
        version: String? = nil,
        replacing profileID: String? = nil,
        progress: (@Sendable (ClientTransfer) -> Void)? = nil
    ) async throws -> ACPClientProfile {
        let existing = profileID.flatMap { id in profiles.first { $0.id == id } }
        let item = try await registry.install(entry, version: version, replacing: existing?.installation) {
            progress?(.init($0))
        }
        var profile = existing ?? ACPClientProfile(installation: item)
        profile.installation = item
        try save(profile)
        return profile
    }

    public func remove(clientID: AgentClientID) async throws {
        guard let row = clientRow(for: clientID) else { throw ACPClientRegistry.InstallError.wrongClient }
        try await remove(row)
    }

    public func checkForUpdates(clientID: AgentClientID, force: Bool = true) async throws {
        guard let row = clientRow(for: clientID) else { return }
        try await check(row, force: force)
    }

    public func saveProfile(_ profile: ACPClientProfile, credentials: [String: String] = [:]) throws {
        try save(profile, credentials: credentials)
    }

    public init(store: ACPClientStore = .init(), registry: ACPClientRegistry = .shared) {
        self.store = store
        self.registry = registry
        do { try reloadProfiles() }
        catch { storageError = error.localizedDescription }
    }

    private func reloadProfiles() throws {
        let loaded = try store.load()
        let accounts = try NativeAccounts.load(from: nativeAccountsFile)
        if loaded != profiles || accounts != nativeAccounts { revision += 1 }
        profiles = loaded
        nativeAccounts = accounts
    }

    /// Include enabled registry/custom clients and a discovered official agy
    /// installation. Call refresh() before first use to discover agy.
    public func configuredACPClients() throws -> [ACPClient] {
        var clients = try profiles.filter(\.enabled).map { try store.makeClient(for: $0) }
        if let agy = antigravity {
            clients.insert(ACPClient(command: agy.executablePath, args: agy.arguments,
                                     displayName: "Google Antigravity", id: .antigravity,
                                     capabilities: .antigravityDefaults,
                                     readTextFileCapability: false, writeTextFileCapability: false), at: 0)
        }
        return clients
    }

    var runtimes: [ClientRow] {
        let rows = [NativeRuntime.claude, .codex].map { runtime in
            let installation = native[runtime]
            let active = nativeAccounts[runtime.rawValue]?.active
            let connected = active.map { !expiredAccounts.contains($0.id) } ?? signedIn.contains(runtime.rawValue)
            return ClientRow(kind: .native(runtime), name: runtime == .claude ? "Claude Code" : "Codex",
                             path: installation?.executablePath, version: installation?.version,
                             latest: latest[runtime.rawValue], signedIn: connected,
                             removable: installation?.isManaged == true)
        }
        return rows + [ClientRow(kind: .antigravity, name: "Google Antigravity",
                                 path: antigravity?.executablePath, version: antigravity?.version,
                                 latest: latest["agy"], signedIn: signedIn.contains("agy"),
                                 removable: antigravity.map { AntigravityRuntime.canReplaceCLI(at: $0.executablePath) } ?? false)]
    }

    var installed: [ClientRow] {
        profiles.map { profile in
            let item = profile.installation
            let entry = catalog.first { $0.id == item.registryID }
            return ClientRow(kind: .acp, name: item.name, version: item.version, latest: entry?.version,
                             signedIn: profile.hasAccount, removable: true, profile: profile, entry: entry)
        }
    }

    var available: [ClientRow] {
        let installedIDs = Set(profiles.compactMap { $0.installation.registryID })
        return catalog.filter { $0.isCompatible && !installedIDs.contains($0.id) }.map { entry in
            ClientRow(kind: .acp, name: entry.name, latest: entry.version, entry: entry)
        }
    }

    /// Reads local versions and account status without launching third-party
    /// ACP commands. Contacting release servers is optional.
    public func refresh(checkUpdates: Bool = true, force: Bool = false) async {
        guard !refreshing, !Task.isCancelled else { return }
        refreshing = true
        defer { refreshing = false }
        await AgentRuntimeInstaller.shared.recoverInterruptedInstallations()
        await registry.recoverInterruptedInstallations()
        do {
            try reloadProfiles()
            storageError = nil
        } catch { storageError = error.localizedDescription }
        async let claude: Void = discover(.claude)
        async let codex: Void = discover(.codex)
        async let agy: Void = discoverAntigravity()
        _ = await (claude, codex, agy)
        guard !Task.isCancelled else { return }
        loaded = true
        guard checkUpdates else { return }
        await withTaskGroup(of: Void.self) { group in
            for row in runtimes where row.isInstalled {
                group.addTask { [weak self] in try? await self?.check(row, force: force) }
            }
            await refreshRegistry(force: force)
        }
    }

    func discover(_ runtime: NativeRuntime, binaryPath: String? = nil) async {
        let cli = NativeAgentRuntime(runtime, binaryPath: binaryPath)
        let result = await cli.discover()
        guard !Task.isCancelled else { return }
        // A cancelled CLI command can report a negative login. Publish the
        // installation and default account together only after the probe finishes.
        let identity = result == nil ? nil : await cli.accountIdentity()
        guard !Task.isCancelled else { return }
        native[runtime] = result
        if let identity, identity.isSignedIn {
            signedIn.insert(runtime.rawValue)
            accountIdentities[runtime.rawValue] = identity.identifier
        } else {
            signedIn.remove(runtime.rawValue)
            accountIdentities.removeValue(forKey: runtime.rawValue)
        }
        guard let result else { return }
        for account in nativeAccounts[runtime.rawValue]?.accounts ?? [] {
            let scoped = NativeAgentRuntime(runtime, binaryPath: result.executablePath,
                                            accountDirectory: store.accountDirectory(for: account))
            let identity = await scoped.accountIdentity()
            guard !Task.isCancelled else { return }
            let key = "\(runtime.rawValue)::\(account.id.uuidString)"
            if identity.isSignedIn {
                expiredAccounts.remove(account.id)
                if let id = identity.identifier { accountIdentities[key] = id }
            } else {
                expiredAccounts.insert(account.id)
                accountIdentities.removeValue(forKey: key)
            }
        }
    }

    func discoverAntigravity() async {
        let installation = await AntigravityRuntime.shared.discoverOfficialCLI()
        guard !Task.isCancelled else { return }
        let status: AntigravityAccountStatus?
        if let installation {
            status = await AntigravityRuntime.shared.accountStatus(for: installation)
        } else {
            status = nil
        }
        guard !Task.isCancelled else { return }
        if antigravity != installation { revision += 1 }
        antigravity = installation
        signedIn.remove("agy")
        accountIdentities.removeValue(forKey: "agy")
        environmentOnly = false
        guard let status else { return }
        if status.isSignedInWithGoogle {
            signedIn.insert("agy")
            if let email = status.accountEmail ?? status.accountLabel {
                accountIdentities["agy"] = email.lowercased()
            }
        }
        environmentOnly = status.state == .environmentCredentialsOnly
    }

    private func refreshRegistry(force: Bool) async {
        do {
            catalog = try await registry.agents(forceRefresh: force)
                .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
            registryError = nil
        } catch { if !Task.isCancelled { registryError = error.localizedDescription } }
    }

    func check(_ row: ClientRow, force: Bool) async throws {
        switch row.kind {
        case .native(let runtime):
            latest[row.id] = try await AgentVersionCatalog.shared.latestVersion(for: runtime, forceRefresh: force)
        case .antigravity:
            latest[row.id] = try await AntigravityRuntime.shared.latestManifest(forceRefresh: force).version
        case .acp:
            await refreshRegistry(force: force)
            if let registryError { throw ClientError(registryError) }
        }
    }

    func versions(_ row: ClientRow) async throws -> [String] {
        switch row.kind {
        case .native(let runtime): return try await AgentVersionCatalog.shared.versions(for: runtime)
        case .antigravity:
            try await check(row, force: false)
            return [latest[row.id]].compactMap { $0 }
        case .acp:
            guard let entry = row.entry else { throw ACPClientRegistry.InstallError.incompatible }
            return try await registry.versions(for: entry)
        }
    }

    func install(_ row: ClientRow, version: String, progress: @escaping @Sendable (ClientTransfer) -> Void) async throws {
        switch row.kind {
        case .native(let runtime):
            try await AgentRuntimeInstaller.shared.install(runtime, version: version) { progress(.init($0)) }
            await discover(runtime)
            revision += 1
        case .antigravity:
            let report: @Sendable (AntigravityProgress) -> Void = { progress(.init($0)) }
            let api = AntigravityRuntime.shared
            if let path = row.path, !AntigravityRuntime.canReplaceCLI(at: path) {
                antigravity = try await api.updateOfficialCLI(executablePath: path, progress: report)
            } else {
                let directory = row.path.map { URL(fileURLWithPath: $0).deletingLastPathComponent() }
                antigravity = try await api.installOfficialCLI(targetDirectory: directory, progress: report)
            }
            await discoverAntigravity()
            revision += 1
        case .acp:
            guard let entry = row.entry else { throw ACPClientRegistry.InstallError.incompatible }
            let item = try await registry.install(entry, version: version, replacing: row.profile?.installation) {
                progress(.init($0))
            }
            var profile = row.profile ?? ACPClientProfile(installation: item)
            profile.installation = item
            try save(profile)
        }
    }

    func remove(_ row: ClientRow) async throws {
        guard row.removable else { throw ClientError("Use the original installer to remove this client.") }
        switch row.kind {
        case .native(let runtime):
            try await AgentRuntimeInstaller.shared.uninstall(runtime)
            await discover(runtime)
            revision += 1
        case .antigravity:
            guard let path = row.path else { throw NativeAgentRuntime.AuthError.notInstalled }
            try await AntigravityRuntime.shared.uninstallOfficialCLI(at: path)
            await discoverAntigravity()
        case .acp:
            guard let profile = row.profile else { throw ACPClientRegistry.InstallError.wrongClient }
            try await registry.uninstall(profile.installation)
            try persist(profiles.filter { $0.id != profile.id })
        }
    }

    func save(_ profile: ACPClientProfile, credentials: [String: String] = [:]) throws {
        var updated = profiles
        if let index = updated.firstIndex(where: { $0.id == profile.id }) { updated[index] = profile }
        else { updated.append(profile) }
        try persist(updated, credentials: credentials)
    }

    private func persist(_ updated: [ACPClientProfile], credentials: [String: String] = [:]) throws {
        if let storageError { throw ClientError(storageError) }
        try store.save(updated, replacing: profiles, credentials: credentials)
        profiles = updated
        revision += 1
    }

    /// An isolated manager populated with sample client installations and
    /// accounts, suitable for SwiftUI previews and offline demos.
    public static func preview() -> AgentClientManager {
        let store = ACPClientStore(
            file: URL.temporaryDirectory.appending(path: "rxagent-preview-\(UUID().uuidString)/clients.json")
        )
        let manager = AgentClientManager(store: store)
        manager.loaded = true
        manager.native = [
            .claude: .init(executablePath: "/usr/local/bin/claude", version: "2.1.42", isManaged: false),
            .codex: .init(executablePath: "/usr/local/bin/codex", version: "0.99.0", isManaged: true),
        ]
        manager.antigravity = .init(
            kind: .officialCLI,
            executablePath: "/usr/local/bin/agy",
            arguments: ["acp"],
            version: "1.5.29",
            source: .path
        )
        manager.latest = ["codex": "0.100.0"]
        manager.signedIn = ["claude", "codex", "agy"]
        let work = ClientAccount(name: "Work")
        let personal = ClientAccount(name: "Personal")
        manager.nativeAccounts["codex"] = NativeAccounts(accounts: [personal, work], activeID: work.id)
        manager.catalog = [
            .init(
                id: "gemini",
                name: "Gemini CLI",
                version: "0.26.0",
                description: "Google’s command-line coding assistant.",
                distribution: .init(npx: .init(package: "@google/gemini-cli"))
            ),
            .init(
                id: "opencode",
                name: "OpenCode",
                version: "1.2.0",
                distribution: .init(npx: .init(package: "opencode-ai"))
            ),
            .init(
                id: "qwen",
                name: "Qwen Code",
                version: "0.8.3",
                description: "Work with Qwen models from the terminal.",
                distribution: .init(npx: .init(package: "@qwen-code/qwen-code"))
            ),
        ]
        manager.profiles = [
            .init(
                installation: .init(
                    registryID: "opencode",
                    version: "1.2.0",
                    name: "OpenCode",
                    launch: .npx(package: "opencode-ai@1.2.0", args: ["acp"])
                )
            ),
        ]
        return manager
    }
}

struct ClientError: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

struct ClientRow: Identifiable, Sendable {
    enum Kind: Equatable, Sendable { case native(NativeRuntime), antigravity, acp }
    let kind: Kind
    let name: String
    var path: String?
    var version: String?
    var latest: String?
    var signedIn = false
    var removable = false
    var profile: ACPClientProfile?
    var entry: ACPRegistryEntry?

    var id: String {
        switch kind {
        case .native(let runtime): runtime.rawValue
        case .antigravity: "agy"
        case .acp: "acp-" + (profile?.id ?? entry?.id ?? name)
        }
    }

    var isInstalled: Bool { path != nil || profile != nil }
    var canInstall: Bool { kind != .acp || entry != nil }
    var canSignOut: Bool {
        if let profile { return profile.hasCredentials || profile.supportsLogout }
        return signedIn
    }
    var update: String? {
        guard isInstalled, let latest, let version else { return nil }
        if AgentRuntimeVersion.isUpdate(latest, for: version) { return latest }
        if kind == .acp, AgentRuntimeVersion.parse(version) == nil, version != latest { return latest }
        return nil
    }
}
#endif
