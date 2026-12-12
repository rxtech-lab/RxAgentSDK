#if os(macOS)
import AppKit
import Observation
import RxAgentClients
import RxAgentProcess

typealias NativeRuntime = AgentRuntimeInstaller.Runtime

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
    var nativeAccounts: [String: NativeAccounts] = [:]
    var expiredAccounts: Set<UUID> = []
    var latest: [String: String] = [:]
    var registryError: String?
    var storageError: String?
    var refreshing = false
    var loaded = false
    var environmentOnly = false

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
        guard !refreshing else { return }
        refreshing = true
        defer { refreshing = false }
        do {
            try reloadProfiles()
            storageError = nil
        } catch { storageError = error.localizedDescription }
        async let claude: Void = discover(.claude)
        async let codex: Void = discover(.codex)
        async let agy: Void = discoverAntigravity()
        _ = await (claude, codex, agy)
        loaded = !Task.isCancelled
        guard loaded, checkUpdates else { return }
        await withTaskGroup(of: Void.self) { group in
            for row in runtimes where row.isInstalled {
                group.addTask { [weak self] in try? await self?.check(row, force: force) }
            }
            await refreshRegistry(force: force)
        }
    }

    func discover(_ runtime: NativeRuntime) async {
        let cli = NativeAgentRuntime(runtime)
        let result = await cli.discover()
        native[runtime] = result
        if result != nil, await cli.isSignedIn() { signedIn.insert(runtime.rawValue) }
        else { signedIn.remove(runtime.rawValue) }
        guard let result else { return }
        for account in nativeAccounts[runtime.rawValue]?.accounts ?? [] {
            let scoped = NativeAgentRuntime(runtime, binaryPath: result.executablePath,
                                            accountDirectory: store.accountDirectory(for: account))
            let connected = await scoped.isSignedIn()
            guard !Task.isCancelled else { return }
            if connected { expiredAccounts.remove(account.id) }
            else { expiredAccounts.insert(account.id) }
        }
    }

    func discoverAntigravity() async {
        let previous = antigravity
        antigravity = await AntigravityRuntime.shared.discoverOfficialCLI()
        if previous != antigravity { revision += 1 }
        signedIn.remove("agy")
        environmentOnly = false
        guard let antigravity else { return }
        let status = await AntigravityRuntime.shared.accountStatus(for: antigravity)
        if status.isSignedInWithGoogle { signedIn.insert("agy") }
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
