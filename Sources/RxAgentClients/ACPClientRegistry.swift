#if os(macOS)
import Foundation
import RxAgentProcess

/// Fetches the official ACP catalog and installs client releases on macOS.
/// Applications own their list of installations and can choose an isolated root.
public actor ACPClientRegistry {
    public static let shared = ACPClientRegistry()

    public struct Progress: Equatable, Sendable {
        public enum Phase: Sendable { case downloading, extracting, preparing }

        public var phase: Phase
        public var downloadedBytes: Int64 = 0
        public var expectedBytes: Int64?
        public var bytesPerSecond: Double?

        public var fraction: Double? {
            guard phase == .downloading, let expectedBytes, expectedBytes > 0 else { return nil }
            return min(max(Double(downloadedBytes) / Double(expectedBytes), 0), 1)
        }
    }

    public enum InstallError: LocalizedError, Equatable {
        case invalidRelease
        case busy
        case wrongClient
        case incompatible
        case unavailableVersion
        case invalidArchive
        case extractionFailed
        case missingExecutable

        public var errorDescription: String? {
            switch self {
            case .invalidRelease: "The registry entry or selected version is invalid."
            case .busy: "An installation for this client is already in progress."
            case .wrongClient: "Only a matching registry client can be updated."
            case .incompatible: "This client has no compatible distribution for this Mac."
            case .unavailableVersion: "The registry only provides a binary for its current release."
            case .invalidArchive: "The client archive or installation path is invalid."
            case .extractionFailed: "Could not extract the client archive."
            case .missingExecutable: "The client archive did not contain the specified executable."
            }
        }
    }

    private struct Registry: Decodable {
        var agents: [ACPRegistryEntry]
    }

    private static let endpoint = URL(string: "https://cdn.agentclientprotocol.com/registry/v1/latest/registry.json")!
    private let root: URL
    private let configuration: URLSessionConfiguration
    private var cache: (date: Date, agents: [ACPRegistryEntry])?
    private var activeIDs = Set<String>()

    public init(installRoot: URL? = nil, sessionConfiguration: URLSessionConfiguration = .default) {
        let host = Bundle.main.bundleIdentifier ?? "RxAgentSDK"
        self.root = installRoot ?? URL.applicationSupportDirectory
            .appending(path: host).appending(path: "AgentClients/acp-binaries")
        self.configuration = sessionConfiguration
    }

    /// Reuses the last successful snapshot if the network is unavailable.
    public func agents(forceRefresh: Bool = false) async throws -> [ACPRegistryEntry] {
        if !forceRefresh, let cache, Date().timeIntervalSince(cache.date) < 3600 {
            return cache.agents
        }
        let snapshot = root.appending(path: ".registry.json")
        let session = URLSession(configuration: configuration)
        defer { session.finishTasksAndInvalidate() }
        do {
            var request = URLRequest(url: Self.endpoint, timeoutInterval: 20)
            if forceRefresh { request.cachePolicy = .reloadIgnoringLocalCacheData }
            let (data, response) = try await session.data(for: request)
            guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
            let entries = try Self.entries(in: data)
            cache = (Date(), entries)
            try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            try? data.write(to: snapshot, options: .atomic)
            return entries
        } catch {
            try Task.checkCancellation()
            if let cache { return cache.agents }
            if let entries = try? Self.entries(in: Data(contentsOf: snapshot)) { return entries }
            throw error
        }
    }

    private static func entries(in data: Data) throws -> [ACPRegistryEntry] {
        var seen = Set<String>()
        return try JSONDecoder().decode(Registry.self, from: data).agents.filter { entry in
            isValidID(entry.id) && seen.insert(entry.id).inserted
        }
    }

    public func versions(for entry: ACPRegistryEntry) async throws -> [String] {
        guard let source = entry.packageSource else { return [entry.version] }
        let versions = try await AgentVersionCatalog.shared.versions(from: source)
        return [entry.version] + versions.filter { $0 != entry.version }
    }

    /// Passing the previous record updates the selected release without losing
    /// user arguments, authentication state or the installation's identity.
    public func install(
        _ entry: ACPRegistryEntry, version: String? = nil, replacing: ACPInstallation? = nil,
        progress: (@Sendable (Progress) -> Void)? = nil
    ) async throws -> ACPInstallation {
        let release = version ?? entry.version
        guard Self.isValidID(entry.id), Self.isComponent(release) else { throw InstallError.invalidRelease }
        if let replacing, replacing.registryID != entry.id { throw InstallError.wrongClient }
        guard activeIDs.insert(entry.id).inserted else { throw InstallError.busy }
        defer { activeIDs.remove(entry.id) }
        try Task.checkCancellation()

        func record(_ launch: ACPClient.Launch, env: [String: String]?) -> ACPInstallation {
            var updated = replacing ?? ACPInstallation(registryID: entry.id, name: entry.name, launch: launch)
            updated.version = release
            updated.launch = launch
            updated.environment = env ?? [:]
            updated.icon = entry.icon
            return updated
        }

        // The catalog archive always refers to its current release. Older
        // releases must run through a package manager with an exact version.
        if release == entry.version, let binary = entry.distribution.binary?[ACPRegistryEntry.platform] {
            do {
                let path = try await installBinary(binary, registryID: entry.id, release: release, progress: progress)
                progress?(Progress(phase: .preparing))
                return record(.binary(path: path, args: binary.args ?? []), env: binary.env)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                try Task.checkCancellation()
                guard entry.packageSource != nil else { throw error }
            }
        }

        guard AgentVersionCatalog.isValid(release) else { throw InstallError.invalidRelease }
        let installation: ACPInstallation
        switch entry.packageSource {
        case .npm(let name):
            let package = entry.distribution.npx
            installation = record(.npx(package: "\(name)@\(release)", args: package?.args ?? []), env: package?.env)
        case .pypi(let name):
            let package = entry.distribution.uvx
            installation = record(.uvx(package: "\(name)@\(release)", args: package?.args ?? []), env: package?.env)
        case nil:
            throw release == entry.version ? InstallError.incompatible : InstallError.unavailableVersion
        }
        progress?(Progress(phase: .preparing))
        // npx and uvx install on first launch. A version is only recorded
        // after the selected package has answered a real ACP handshake.
        try await installation.makeClient().probeInitialization()
        try Task.checkCancellation()
        return installation
    }

    /// Remove incomplete `.install-*` staging directories left behind if the
    /// host exited while downloading or extracting an ACP binary.
    public func recoverInterruptedInstallations() {
        let fm = FileManager.default
        guard let clients = try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) else { return }
        for clientDir in clients where Self.isDirectory(clientDir) {
            let clientID = clientDir.lastPathComponent
            guard !activeIDs.contains(clientID),
                  let entries = try? fm.contentsOfDirectory(at: clientDir, includingPropertiesForKeys: nil)
            else { continue }
            for entry in entries where entry.lastPathComponent.hasPrefix(".install-") {
                try? fm.removeItem(at: entry)
            }
        }
    }

    /// Removes only SDK-owned archives. Custom commands and package manager
    /// caches belong to the caller or to the package manager.
    public func uninstall(_ installation: ACPInstallation) throws {
        guard let registryID = installation.registryID, case .binary(let path, _) = installation.launch else { return }
        guard Self.isValidID(registryID) else { throw InstallError.invalidRelease }
        guard !activeIDs.contains(registryID) else { throw InstallError.busy }
        let directory = root.appending(path: registryID)
        guard FileManager.default.fileExists(atPath: directory.path) else { return }
        guard Self.isDirectory(directory),
              URL(fileURLWithPath: path).resolvingSymlinksInPath().path.hasPrefix(directory.resolvingSymlinksInPath().path + "/")
        else { throw InstallError.invalidArchive }
        try FileManager.default.removeItem(at: directory)
    }

    private static func isValidID(_ id: String) -> Bool {
        id.lowercased() != "antigravity-acp" && isComponent(id)
    }

    private static func isComponent(_ name: String) -> Bool {
        name.range(of: #"\A[A-Za-z0-9][A-Za-z0-9._+-]*\z"#, options: .regularExpression) != nil
    }

    private static func isDirectory(_ url: URL) -> Bool {
        (try? FileManager.default.attributesOfItem(atPath: url.path)[.type] as? FileAttributeType) == .typeDirectory
    }

    private func installBinary(
        _ binary: ACPRegistryEntry.Binary, registryID: String, release: String,
        progress: (@Sendable (Progress) -> Void)?
    ) async throws -> String {
        let fm = FileManager.default
        let command = binary.cmd.hasPrefix("./") ? String(binary.cmd.dropFirst(2)) : binary.cmd
        guard command.components(separatedBy: "/").allSatisfy(Self.isComponent),
              let archive = URL(string: binary.archive), archive.scheme == "https", archive.host != nil,
              ["zip", "tar", "gz", "tgz"].contains(archive.pathExtension.lowercased())
        else { throw InstallError.invalidArchive }

        let directory = root.appending(path: registryID)
        try fm.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        guard Self.isDirectory(directory) else { throw InstallError.invalidArchive }
        let destination = directory.appending(path: release)
        let executable = destination.appending(path: command)
        if Self.isDirectory(destination), Self.isRegularCommand(executable, in: destination),
           fm.isExecutableFile(atPath: executable.path) {
            return executable.path
        }

        let staging = directory.appending(path: ".install-\(UUID().uuidString)")
        let contents = staging.appending(path: "contents")
        let file = staging.appending(path: "archive")
        try fm.createDirectory(at: staging, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: staging) }
        try fm.createDirectory(at: contents, withIntermediateDirectories: false)

        progress?(Progress(phase: .downloading))
        try await AgentArchiveTransfer.download(archive, to: file, configuration: configuration) { bytes, total, speed in
            progress?(Progress(phase: .downloading, downloadedBytes: bytes, expectedBytes: total, bytesPerSecond: speed))
        }
        try Task.checkCancellation()
        progress?(Progress(phase: .extracting))
        try await Self.extract(file, into: contents)
        try Task.checkCancellation()
        let stagedExecutable = contents.appending(path: command)
        guard Self.isRegularCommand(stagedExecutable, in: contents) else { throw InstallError.missingExecutable }
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: stagedExecutable.path)
        guard fm.isExecutableFile(atPath: stagedExecutable.path) else { throw InstallError.missingExecutable }

        // Publish only the fully extracted release. Failed installs leave
        // other releases and the previously active installation untouched.
        if fm.fileExists(atPath: destination.path) {
            guard Self.isDirectory(destination) else { throw InstallError.invalidArchive }
            _ = try fm.replaceItemAt(destination, withItemAt: contents)
        } else {
            try fm.moveItem(at: contents, to: destination)
        }
        return executable.path
    }

    private static func isRegularCommand(_ file: URL, in directory: URL) -> Bool {
        let resolved = file.resolvingSymlinksInPath()
        return resolved.path.hasPrefix(directory.resolvingSymlinksInPath().path + "/") &&
            (try? FileManager.default.attributesOfItem(atPath: file.path)[.type] as? FileAttributeType) == .typeRegular
    }

    private static func extract(_ archive: URL, into directory: URL) async throws {
        // macOS bsdtar handles both zip and tar and checks unsafe paths by default.
        let tar = try ManagedProcess.launch(
            executable: "/usr/bin/tar",
            arguments: ["-xf", archive.path, "--no-same-owner", "--no-same-permissions"],
            environment: ["PATH": "/usr/bin:/bin"], workingDirectory: directory.path
        )
        tar.closeStdin()
        let exit = await withTaskCancellationHandler {
            await tar.waitForExit()
        } onCancel: {
            Task { await tar.terminate() }
        }
        try Task.checkCancellation()
        guard exit == 0 else { throw InstallError.extractionFailed }
    }
}
#endif
