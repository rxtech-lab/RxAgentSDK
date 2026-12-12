#if os(macOS)
import CryptoKit
import Foundation
import RxAgentProcess

public enum AntigravityInstallationKind: String, Sendable, Equatable, Codable {
    case officialCLI
    case catalogBinary
}

public enum AntigravitySignInMode: String, Sendable, Equatable, Codable {
    case terminalCLI
    case acpAuthenticate
    case guidedCLI
}

public struct AntigravitySupportedActions: Sendable, Equatable, Codable {
    public let canInstallOfficialCLI: Bool
    public let canUpdateInApp: Bool
    public let canCheckAuthStatusNonInteractively: Bool
    public let canSignInInApp: Bool
    public let canSignOutInApp: Bool
    public let canReadCLIUsage: Bool
    public let preferredSignInMode: AntigravitySignInMode

    public init(
        canInstallOfficialCLI: Bool,
        canUpdateInApp: Bool,
        canCheckAuthStatusNonInteractively: Bool,
        canSignInInApp: Bool,
        canSignOutInApp: Bool,
        canReadCLIUsage: Bool,
        preferredSignInMode: AntigravitySignInMode
    ) {
        self.canInstallOfficialCLI = canInstallOfficialCLI
        self.canUpdateInApp = canUpdateInApp
        self.canCheckAuthStatusNonInteractively = canCheckAuthStatusNonInteractively
        self.canSignInInApp = canSignInInApp
        self.canSignOutInApp = canSignOutInApp
        self.canReadCLIUsage = canReadCLIUsage
        self.preferredSignInMode = preferredSignInMode
    }

    public static let officialCLI = AntigravitySupportedActions(
        canInstallOfficialCLI: true,
        canUpdateInApp: true,
        canCheckAuthStatusNonInteractively: true,
        canSignInInApp: true,
        canSignOutInApp: true,
        canReadCLIUsage: true,
        preferredSignInMode: .terminalCLI
    )

    public static let catalogBinary = AntigravitySupportedActions(
        canInstallOfficialCLI: true,
        canUpdateInApp: false,
        canCheckAuthStatusNonInteractively: true,
        canSignInInApp: true,
        canSignOutInApp: false,
        canReadCLIUsage: false,
        preferredSignInMode: .acpAuthenticate
    )
}

public struct AntigravityInstallation: Sendable, Equatable, Codable {
    public enum Source: String, Sendable, Equatable, Codable {
        case path
        case localBin
        case managed
        case catalog
    }

    public let kind: AntigravityInstallationKind
    public let executablePath: String
    public let arguments: [String]
    public let version: String?
    public let source: Source
    public let supportedActions: AntigravitySupportedActions

    public init(
        kind: AntigravityInstallationKind,
        executablePath: String,
        arguments: [String],
        version: String? = nil,
        source: Source,
        supportedActions: AntigravitySupportedActions? = nil
    ) {
        self.kind = kind
        self.executablePath = executablePath
        self.arguments = arguments
        self.version = version
        self.source = source
        self.supportedActions = supportedActions ?? (kind == .officialCLI ? .officialCLI : .catalogBinary)
    }
}

public struct AntigravityAccountStatus: Sendable, Equatable, Codable {
    public enum AuthState: String, Sendable, Equatable, Codable {
        case googleOAuth
        case environmentCredentialsOnly
        case signedOut
        case unknown
    }

    public let state: AuthState
    public let accountEmail: String?
    public let accountLabel: String?
    public let detectedEnvironmentVariables: [String]
    public let rawDetail: String?

    public init(
        state: AuthState,
        accountEmail: String? = nil,
        accountLabel: String? = nil,
        detectedEnvironmentVariables: [String] = [],
        rawDetail: String? = nil
    ) {
        self.state = state
        self.accountEmail = accountEmail
        self.accountLabel = accountLabel
        self.detectedEnvironmentVariables = detectedEnvironmentVariables
        self.rawDetail = rawDetail
    }

    public var isSignedInWithGoogle: Bool { state == .googleOAuth }
    public var hasEnvironmentCredentials: Bool { !detectedEnvironmentVariables.isEmpty }
    public var needsSignIn: Bool { state != .googleOAuth }
}

public struct AntigravityReleaseManifest: Sendable, Equatable, Codable {
    public let version: String
    public let url: URL
    public let sha512: String

    public init(version: String, url: URL, sha512: String) {
        self.version = version
        self.url = url
        self.sha512 = sha512
    }
}

public struct AntigravityProgress: Sendable, Equatable {
    public enum Phase: String, Sendable, Equatable {
        case resolving
        case downloading
        case verifying
        case extracting
        case updating
        case finalizing
    }

    public let phase: Phase
    public let resolvedVersion: String?
    public let downloadedBytes: Int64
    public let expectedBytes: Int64?
    public let message: String?
    public let bytesPerSecond: Double?

    public init(
        phase: Phase,
        resolvedVersion: String? = nil,
        downloadedBytes: Int64 = 0,
        expectedBytes: Int64? = nil,
        message: String? = nil,
        bytesPerSecond: Double? = nil
    ) {
        self.phase = phase
        self.resolvedVersion = resolvedVersion
        self.downloadedBytes = downloadedBytes
        self.expectedBytes = expectedBytes
        self.message = message
        self.bytesPerSecond = bytesPerSecond
    }

    public var fraction: Double? {
        switch phase {
        case .resolving:
            return nil
        case .downloading:
            guard let expectedBytes, expectedBytes > 0 else { return nil }
            return min(Double(downloadedBytes) / Double(expectedBytes) * 0.85, 0.85)
        case .verifying:
            return 0.90
        case .extracting, .updating:
            return 0.95
        case .finalizing:
            return 1.0
        }
    }
}

public struct AntigravityUsageBucket: Sendable, Equatable, Codable {
    public let window: String
    public let remainingFraction: Double
    public let resetTime: String?
    public let resetAt: Date?

    public init(window: String, remainingFraction: Double, resetTime: String? = nil, resetAt: Date? = nil) {
        self.window = window
        self.remainingFraction = remainingFraction
        self.resetTime = resetTime
        self.resetAt = resetAt
    }

    public var usedFraction: Double {
        min(max(1.0 - remainingFraction, 0.0), 1.0)
    }
}

public struct AntigravityUsageGroup: Sendable, Equatable, Codable {
    public let label: String
    public let models: [String]
    public let buckets: [AntigravityUsageBucket]

    public init(label: String, models: [String], buckets: [AntigravityUsageBucket]) {
        self.label = label
        self.models = models
        self.buckets = buckets
    }
}

public struct AntigravityUsageSnapshot: Sendable, Equatable, Codable {
    public let groups: [AntigravityUsageGroup]
    public let fetchedAt: Date

    public init(groups: [AntigravityUsageGroup], fetchedAt: Date = Date()) {
        self.groups = groups
        self.fetchedAt = fetchedAt
    }
}

/// Manages Google Antigravity CLI discovery, official manifest installation and updates,
/// non-interactive Google account status inspection, sign-out, and CLI usage retrieval.
public actor AntigravityRuntime {
    public enum RuntimeError: LocalizedError, Sendable, Equatable {
        case invalidManifest
        case downloadFailed(String)
        case checksumMismatch(expected: String, actual: String)
        case extractionFailed(String)
        case executableMissing(String)
        case commandFailed(String)
        case unsupportedAction(String)

        public var errorDescription: String? {
            switch self {
            case .invalidManifest:
                "Could not read the Google Antigravity release manifest."
            case .downloadFailed(let detail):
                "Download failed: \(detail)"
            case .checksumMismatch:
                "Downloaded Google Antigravity archive failed SHA-512 verification."
            case .extractionFailed(let detail):
                "Could not extract the Google Antigravity binary: \(detail)"
            case .executableMissing(let path):
                "Google Antigravity binary was not found at \(path)."
            case .commandFailed(let detail):
                detail
            case .unsupportedAction(let detail):
                detail
            }
        }
    }

    public static let shared = AntigravityRuntime()

    public static let manifestBaseURL = "https://antigravity-cli-auto-updater-974169037036.us-central1.run.app/manifests"
    public static let environmentCredentialKeys = [
        "GEMINI_API_KEY",
        "GOOGLE_API_KEY",
        "GOOGLE_APPLICATION_CREDENTIALS",
        "GOOGLE_CLOUD_PROJECT",
    ]

    public nonisolated static var defaultInstallDirectory: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/bin", isDirectory: true)
    }

    public nonisolated static var managedInstallDirectory: URL {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return support.appendingPathComponent("RxCode/agent-runtimes/antigravity", isDirectory: true)
    }

    public nonisolated static var currentPlatformSlug: String {
        #if arch(arm64)
        return "darwin_arm64"
        #else
        return "darwin_amd64"
        #endif
    }

    private var manifestCache: (date: Date, manifest: AntigravityReleaseManifest)?
    private let manifestCacheLifetime: TimeInterval = 3600
    private var inFlightInstall: Task<AntigravityInstallation, Error>?

    public init() {}

    // MARK: - Discovery & Version

    /// Discovers Google's official `agy` CLI from login-shell PATH, standard user/Homebrew
    /// locations, and RxCode's managed runtime folder.
    public func discoverOfficialCLI(
        extraSearchPaths: [String] = [],
        environment: [String: String]? = nil
    ) async -> AntigravityInstallation? {
        let fm = FileManager.default
        let home = fm.homeDirectoryForCurrentUser.path
        var candidates: [(path: String, source: AntigravityInstallation.Source)] = []

        for raw in extraSearchPaths where !raw.isEmpty {
            let expanded = (raw as NSString).expandingTildeInPath
            let path = expanded.hasSuffix("/agy") ? expanded : URL(fileURLWithPath: expanded).appendingPathComponent("agy").path
            candidates.append((path, .path))
        }

        if let env = environment, let envPath = env["PATH"] {
            for dir in envPath.split(separator: ":") {
                candidates.append((URL(fileURLWithPath: String(dir)).appendingPathComponent("agy").path, .path))
            }
        } else if let shellFound = await ShellEnvironment.shared.findBinary(named: "agy") {
            let source: AntigravityInstallation.Source = shellFound.hasPrefix("\(home)/.local/bin/") ? .localBin : .path
            candidates.append((shellFound, source))
        }

        candidates.append(("\(home)/.local/bin/agy", .localBin))
        candidates.append(("/opt/homebrew/bin/agy", .path))
        candidates.append(("/usr/local/bin/agy", .path))
        candidates.append((Self.managedInstallDirectory.appendingPathComponent("agy").path, .managed))

        var seen = Set<String>()
        for candidate in candidates {
            let standardized = URL(fileURLWithPath: candidate.path).standardizedFileURL.path
            guard seen.insert(standardized).inserted else { continue }
            guard fm.isExecutableFile(atPath: standardized) else { continue }
            let version = await inspectVersion(at: standardized, environment: environment)
            guard !Task.isCancelled else { return nil }
            return AntigravityInstallation(
                kind: .officialCLI,
                executablePath: standardized,
                arguments: ["acp"],
                version: version,
                source: candidate.source,
                supportedActions: .officialCLI
            )
        }
        return nil
    }

    public nonisolated func discoverCatalogBinary(
        executablePath: String,
        arguments: [String] = [],
        knownVersion: String? = nil
    ) -> AntigravityInstallation? {
        let standardized = URL(fileURLWithPath: executablePath).standardizedFileURL.path
        guard FileManager.default.isExecutableFile(atPath: standardized) else { return nil }
        return AntigravityInstallation(
            kind: .catalogBinary,
            executablePath: standardized,
            arguments: arguments,
            version: knownVersion,
            source: .catalog,
            supportedActions: .catalogBinary
        )
    }

    public nonisolated func preferredInstallation(
        official: AntigravityInstallation?,
        catalog: AntigravityInstallation?
    ) -> AntigravityInstallation? {
        official ?? catalog
    }

    public func installedVersion(at executablePath: String) async -> String? {
        await inspectVersion(at: executablePath, environment: nil)
    }

    private func inspectVersion(at executablePath: String, environment: [String: String]?) async -> String? {
        guard FileManager.default.isExecutableFile(atPath: executablePath),
              let result = try? await runSimpleCommand(
                executable: executablePath, arguments: ["--version"], environment: environment, timeoutSeconds: 6
              ), result.exitCode == 0
        else { return nil }
        return Self.parseVersionString(result.stdout.isEmpty ? result.stderr : result.stdout)
    }

    public nonisolated static func parseVersionString(_ output: String) -> String? {
        let trimmed = output.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        guard let match = trimmed.range(
            of: #"[0-9]+\.[0-9]+\.[0-9]+(?:[-+][0-9A-Za-z.-]+)?"#,
            options: .regularExpression
        ) else { return nil }
        return String(trimmed[match])
    }

    // MARK: - Release Manifest, Install & Update

    public func latestManifest(forceRefresh: Bool = false) async throws -> AntigravityReleaseManifest {
        if !forceRefresh,
           let cached = manifestCache,
           Date().timeIntervalSince(cached.date) < manifestCacheLifetime {
            return cached.manifest
        }

        guard let manifestURL = URL(string: "\(Self.manifestBaseURL)/\(Self.currentPlatformSlug).json") else {
            throw RuntimeError.invalidManifest
        }
        var request = URLRequest(url: manifestURL)
        request.timeoutInterval = 15
        if forceRefresh {
            request.cachePolicy = .reloadIgnoringLocalCacheData
        }
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            throw RuntimeError.invalidManifest
        }
        let manifest = try Self.decodeManifest(data)
        manifestCache = (Date(), manifest)
        return manifest
    }

    public nonisolated static func decodeManifest(_ data: Data) throws -> AntigravityReleaseManifest {
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let version = json["version"] as? String, !version.isEmpty,
              let urlString = json["url"] as? String, let url = URL(string: urlString), url.scheme == "https", url.host != nil,
              let sha512 = json["sha512"] as? String, !sha512.isEmpty
        else {
            throw RuntimeError.invalidManifest
        }
        return AntigravityReleaseManifest(version: version, url: url, sha512: sha512.lowercased())
    }

    /// Downloads, SHA-512 verifies, and atomically installs Google's official `agy` binary.
    public func installOfficialCLI(
        targetDirectory: URL? = nil,
        progress: (@Sendable (AntigravityProgress) -> Void)? = nil
    ) async throws -> AntigravityInstallation {
        if let running = inFlightInstall {
            return try await running.value
        }

        let directory = targetDirectory ?? Self.defaultInstallDirectory
        let task = Task {
            try await self.performManifestInstall(into: directory, progress: progress)
        }
        inFlightInstall = task
        defer { inFlightInstall = nil }

        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
    }

    /// Updates an official `agy` CLI installation. Prefers Google's native `agy update`,
    /// falling back to atomic verified manifest replacement if `agy update` fails.
    public func updateOfficialCLI(
        executablePath: String,
        progress: (@Sendable (AntigravityProgress) -> Void)? = nil
    ) async throws -> AntigravityInstallation {
        guard FileManager.default.isExecutableFile(atPath: executablePath) else {
            throw RuntimeError.executableMissing(executablePath)
        }
        progress?(AntigravityProgress(phase: .updating, message: "Running agy update…"))
        let updateResult = try await runSimpleCommand(
            executable: executablePath,
            arguments: ["update"],
            timeoutSeconds: 120
        )
        if updateResult.exitCode == 0 {
            progress?(AntigravityProgress(phase: .finalizing, message: "Verifying installed version…"))
            let version = await installedVersion(at: executablePath)
            try Task.checkCancellation()
            let home = FileManager.default.homeDirectoryForCurrentUser.path
            let source: AntigravityInstallation.Source
            if executablePath.hasPrefix(Self.managedInstallDirectory.path) {
                source = .managed
            } else if executablePath.hasPrefix("\(home)/.local/bin/") {
                source = .localBin
            } else {
                source = .path
            }
            return AntigravityInstallation(
                kind: .officialCLI,
                executablePath: executablePath,
                arguments: ["acp"],
                version: version,
                source: source,
                supportedActions: .officialCLI
            )
        }

        // Never replace a package manager symlink or an unrelated executable.
        let targetDir = URL(fileURLWithPath: executablePath).deletingLastPathComponent()
        try Task.checkCancellation()
        if Self.canReplaceCLI(at: executablePath), FileManager.default.isWritableFile(atPath: targetDir.path) {
            return try await performManifestInstall(into: targetDir, progress: progress)
        }

        let detail = updateResult.stderr.isEmpty ? updateResult.stdout : updateResult.stderr
        throw RuntimeError.commandFailed(
            detail.isEmpty ? "agy update exited with status \(updateResult.exitCode)." : detail
        )
    }

    /// Only the managed and official user-local locations support manifest replacement.
    public nonisolated static func canReplaceCLI(at path: String) -> Bool {
        let url = URL(fileURLWithPath: path).standardizedFileURL
        guard [defaultInstallDirectory, managedInstallDirectory].contains(where: {
            $0.appendingPathComponent("agy").standardizedFileURL == url
        }) else { return false }
        let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
        return attributes?[.type] as? FileAttributeType == .typeRegular
    }

    public func uninstallOfficialCLI(at path: String) throws {
        guard inFlightInstall == nil, Self.canReplaceCLI(at: path) else {
            throw RuntimeError.unsupportedAction("This Antigravity installation cannot be removed here.")
        }
        try FileManager.default.removeItem(atPath: path)
    }

    private func performManifestInstall(
        into targetDirectory: URL,
        progress: (@Sendable (AntigravityProgress) -> Void)?
    ) async throws -> AntigravityInstallation {
        progress?(AntigravityProgress(phase: .resolving, message: "Checking latest Antigravity CLI release…"))
        let manifest = try await latestManifest(forceRefresh: true)

        progress?(AntigravityProgress(
            phase: .downloading,
            resolvedVersion: manifest.version,
            message: "Downloading Antigravity CLI \(manifest.version)…"
        ))
        let tempURL = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: tempURL) }
        try await AgentArchiveTransfer.download(manifest.url, to: tempURL) { bytes, expected, speed in
            progress?(AntigravityProgress(
                phase: .downloading, resolvedVersion: manifest.version,
                downloadedBytes: bytes, expectedBytes: expected, bytesPerSecond: speed
            ))
        }
        try Task.checkCancellation()
        let payloadData = try Data(contentsOf: tempURL, options: .mappedIfSafe)
        progress?(AntigravityProgress(
            phase: .verifying,
            resolvedVersion: manifest.version,
            downloadedBytes: Int64(payloadData.count),
            expectedBytes: Int64(payloadData.count),
            message: "Verifying SHA-512 checksum…"
        ))

        let digest = SHA512.hash(data: payloadData)
        let actualHash = digest.map { String(format: "%02x", $0) }.joined()
        guard actualHash.lowercased() == manifest.sha512.lowercased() else {
            throw RuntimeError.checksumMismatch(expected: manifest.sha512, actual: actualHash)
        }

        let fm = FileManager.default
        let staging = fm.temporaryDirectory.appendingPathComponent("antigravity-staging-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: staging, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: staging) }

        let extractedBinary: URL
        if manifest.url.path.contains(".tar.gz") || manifest.url.absoluteString.contains(".tar.gz") {
            progress?(AntigravityProgress(
                phase: .extracting,
                resolvedVersion: manifest.version,
                downloadedBytes: Int64(payloadData.count),
                expectedBytes: Int64(payloadData.count),
                message: "Extracting binary…"
            ))
            let extract = try await runSimpleCommand(
                executable: "/usr/bin/tar",
                arguments: ["-xzf", tempURL.path, "-C", staging.path],
                timeoutSeconds: 30
            )
            guard extract.exitCode == 0 else {
                throw RuntimeError.extractionFailed(extract.stderr.isEmpty ? "tar exited \(extract.exitCode)" : extract.stderr)
            }
            let candidates = ["antigravity", "agy"].map { staging.appendingPathComponent($0) }
            guard let found = candidates.first(where: { fm.fileExists(atPath: $0.path) }) else {
                throw RuntimeError.extractionFailed("Archive did not contain an antigravity executable.")
            }
            extractedBinary = found
        } else {
            let direct = staging.appendingPathComponent("agy")
            try payloadData.write(to: direct, options: .atomic)
            extractedBinary = direct
        }

        try Task.checkCancellation()
        guard try fm.attributesOfItem(atPath: extractedBinary.path)[.type] as? FileAttributeType == .typeRegular else {
            throw RuntimeError.extractionFailed("Expected a regular executable file.")
        }
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: extractedBinary.path)
        try fm.createDirectory(at: targetDirectory, withIntermediateDirectories: true)

        progress?(AntigravityProgress(
            phase: .finalizing,
            resolvedVersion: manifest.version,
            downloadedBytes: Int64(payloadData.count),
            expectedBytes: Int64(payloadData.count),
            message: "Installing binary…"
        ))

        let destination = targetDirectory.appendingPathComponent("agy")
        let backup = targetDirectory.appendingPathComponent("agy.backup-\(UUID().uuidString)")
        let hadExisting = fm.fileExists(atPath: destination.path)
        if let attributes = try? fm.attributesOfItem(atPath: destination.path),
           attributes[.type] as? FileAttributeType != .typeRegular {
            throw RuntimeError.unsupportedAction("Use the original package manager to update this installation.")
        }
        if hadExisting {
            try fm.moveItem(at: destination, to: backup)
        }
        do {
            try fm.moveItem(at: extractedBinary, to: destination)
            if hadExisting {
                try? fm.removeItem(at: backup)
            }
        } catch {
            if hadExisting, fm.fileExists(atPath: backup.path) {
                try? fm.moveItem(at: backup, to: destination)
            }
            throw error
        }

        guard fm.isExecutableFile(atPath: destination.path) else {
            throw RuntimeError.executableMissing(destination.path)
        }

        let detectedVersion = await installedVersion(at: destination.path) ?? manifest.version
        let home = fm.homeDirectoryForCurrentUser.path
        let source: AntigravityInstallation.Source
        if targetDirectory.standardizedFileURL == Self.managedInstallDirectory.standardizedFileURL {
            source = .managed
        } else if destination.path.hasPrefix("\(home)/.local/bin/") {
            source = .localBin
        } else {
            source = .path
        }

        return AntigravityInstallation(
            kind: .officialCLI,
            executablePath: destination.path,
            arguments: ["acp"],
            version: detectedVersion,
            source: source,
            supportedActions: .officialCLI
        )
    }

    // MARK: - Non-interactive Auth Status, Sign-In & Sign-Out

    /// Checks Google Antigravity sign-in state without opening a browser or starting a chat turn.
    /// Explicitly distinguishes signed-in Google OAuth accounts from environment-variable credentials.
    public func accountStatus(
        for installation: AntigravityInstallation,
        environment: [String: String]? = nil
    ) async -> AntigravityAccountStatus {
        let resolvedEnv: [String: String]
        if let environment {
            resolvedEnv = environment
        } else {
            resolvedEnv = await ShellEnvironment.shared.environment()
        }
        let envKeys = Self.detectedEnvironmentCredentialKeys(in: resolvedEnv)

        switch installation.kind {
        case .officialCLI:
            let result: CommandResult
            do {
                result = try await runSimpleCommand(
                    executable: installation.executablePath,
                    arguments: ["login", "--status"],
                    environment: resolvedEnv,
                    timeoutSeconds: 8
                )
            } catch {
                // A timeout or a failed launch tells us nothing about the user's account.
                return AntigravityAccountStatus(
                    state: .unknown, detectedEnvironmentVariables: envKeys, rawDetail: error.localizedDescription
                )
            }
            let combined = [result.stdout, result.stderr]
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
                .joined(separator: "\n")
            return Self.parseLoginStatusOutput(
                exitCode: result.exitCode,
                output: combined,
                detectedEnvKeys: envKeys
            )

        case .catalogBinary:
            if await hasCatalogOAuthCredentials(environment: resolvedEnv) {
                return AntigravityAccountStatus(
                    state: .googleOAuth,
                    accountEmail: nil,
                    accountLabel: "Google OAuth (Catalog)",
                    detectedEnvironmentVariables: envKeys,
                    rawDetail: "Stored Antigravity ACP credentials found."
                )
            }
            if !envKeys.isEmpty {
                return AntigravityAccountStatus(
                    state: .environmentCredentialsOnly,
                    accountEmail: nil,
                    accountLabel: "Environment credentials",
                    detectedEnvironmentVariables: envKeys,
                    rawDetail: "Environment credentials detected (\(envKeys.joined(separator: ", "))); not signed in with Google OAuth."
                )
            }
            return AntigravityAccountStatus(
                state: .signedOut,
                detectedEnvironmentVariables: [],
                rawDetail: "Not signed in to Google Antigravity."
            )
        }
    }

    public nonisolated static func detectedEnvironmentCredentialKeys(in environment: [String: String]) -> [String] {
        environmentCredentialKeys.filter { key in
            guard let value = environment[key]?.trimmingCharacters(in: .whitespacesAndNewlines) else {
                return false
            }
            return !value.isEmpty
        }
    }

    public nonisolated static func parseLoginStatusOutput(
        exitCode: Int32,
        output: String,
        detectedEnvKeys: [String]
    ) -> AntigravityAccountStatus {
        let trimmed = output.trimmingCharacters(in: .whitespacesAndNewlines)
        if exitCode == 0 {
            var email: String?
            var label: String? = "Google OAuth"
            if let emailRange = trimmed.range(of: #"[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}"#, options: .regularExpression) {
                email = String(trimmed[emailRange])
            }
            if let open = trimmed.lastIndex(of: "("),
               let close = trimmed.lastIndex(of: ")"),
               open < close {
                let inner = trimmed[trimmed.index(after: open)..<close].trimmingCharacters(in: .whitespacesAndNewlines)
                if !inner.isEmpty {
                    label = inner
                }
            }
            return AntigravityAccountStatus(
                state: .googleOAuth,
                accountEmail: email,
                accountLabel: label,
                detectedEnvironmentVariables: detectedEnvKeys,
                rawDetail: trimmed.isEmpty ? nil : trimmed
            )
        }

        guard exitCode == 1 else {
            return AntigravityAccountStatus(
                state: .unknown, detectedEnvironmentVariables: detectedEnvKeys, rawDetail: trimmed
            )
        }

        if !detectedEnvKeys.isEmpty {
            return AntigravityAccountStatus(
                state: .environmentCredentialsOnly,
                accountEmail: nil,
                accountLabel: "Environment credentials",
                detectedEnvironmentVariables: detectedEnvKeys,
                rawDetail: trimmed.isEmpty ? "Not signed in with Google OAuth." : trimmed
            )
        }

        return AntigravityAccountStatus(
            state: .signedOut,
            accountEmail: nil,
            accountLabel: nil,
            detectedEnvironmentVariables: [],
            rawDetail: trimmed.isEmpty ? "Not signed in." : trimmed
        )
    }

    public nonisolated func signInCommand(
        for installation: AntigravityInstallation,
        noBrowser: Bool = false
    ) -> [String]? {
        guard installation.kind == .officialCLI else { return nil }
        return noBrowser
            ? [installation.executablePath, "login", "--no-browser"]
            : [installation.executablePath, "login"]
    }

    public func signOut(
        for installation: AntigravityInstallation,
        environment: [String: String]? = nil
    ) async throws {
        guard installation.kind == .officialCLI else {
            throw RuntimeError.unsupportedAction(
                "Sign-out for the catalog Antigravity installation uses the ACP logout action."
            )
        }
        let resolvedEnv: [String: String]
        if let environment {
            resolvedEnv = environment
        } else {
            resolvedEnv = await ShellEnvironment.shared.environment()
        }
        let result = try await runSimpleCommand(
            executable: installation.executablePath,
            arguments: ["logout"],
            environment: resolvedEnv,
            timeoutSeconds: 15
        )
        guard result.exitCode == 0 else {
            let detail = result.stderr.isEmpty ? result.stdout : result.stderr
            throw RuntimeError.commandFailed(
                detail.isEmpty ? "agy logout exited with status \(result.exitCode)." : detail
            )
        }
    }

    // MARK: - CLI Quota / Usage

    public func fetchCLIUsage(
        executablePath: String,
        environment: [String: String]? = nil
    ) async throws -> AntigravityUsageSnapshot {
        guard FileManager.default.isExecutableFile(atPath: executablePath) else {
            throw RuntimeError.executableMissing(executablePath)
        }
        let resolvedEnv: [String: String]
        if let environment {
            resolvedEnv = environment
        } else {
            resolvedEnv = await ShellEnvironment.shared.environment()
        }
        let result = try await runSimpleCommand(
            executable: executablePath,
            arguments: ["usage", "--json"],
            environment: resolvedEnv,
            timeoutSeconds: 15
        )
        guard result.exitCode == 0, let data = result.stdout.data(using: .utf8) else {
            let detail = result.stderr.isEmpty ? result.stdout : result.stderr
            throw RuntimeError.commandFailed(
                detail.isEmpty ? "agy usage exited with status \(result.exitCode)." : detail
            )
        }
        return try Self.decodeUsageJSON(data)
    }

    public nonisolated static func decodeUsageJSON(_ data: Data) throws -> AntigravityUsageSnapshot {
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let command = root["command"] as? [String: Any],
              let payload = command["data"] as? [String: Any],
              let rawGroups = payload["groups"] as? [[String: Any]]
        else {
            throw RuntimeError.commandFailed("Unexpected JSON format from agy usage.")
        }

        let isoWithFractional = ISO8601DateFormatter()
        isoWithFractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let isoPlain = ISO8601DateFormatter()
        isoPlain.formatOptions = [.withInternetDateTime]

        let groups: [AntigravityUsageGroup] = rawGroups.compactMap { entry in
            guard let label = (entry["label"] as? String)
                ?? (entry["name"] as? String)
                ?? (entry["displayName"] as? String)
                ?? (entry["display_name"] as? String)
            else { return nil }
            let models = entry["models"] as? [String] ?? []
            let rawBuckets = entry["buckets"] as? [[String: Any]] ?? []
            let buckets: [AntigravityUsageBucket] = rawBuckets.compactMap { bucket in
                guard let window = bucket["window"] as? String,
                      let remaining = (bucket["remaining_fraction"] as? NSNumber)?.doubleValue
                else { return nil }
                let resetTime = bucket["reset_time"] as? String
                let resetDate = resetTime.flatMap { isoWithFractional.date(from: $0) ?? isoPlain.date(from: $0) }
                return AntigravityUsageBucket(
                    window: window,
                    remainingFraction: remaining,
                    resetTime: resetTime,
                    resetAt: resetDate
                )
            }
            return AntigravityUsageGroup(label: label, models: models, buckets: buckets)
        }
        return AntigravityUsageSnapshot(groups: groups)
    }

    // MARK: - Guided Commands

    public nonisolated static let manualInstallShellCommand = "curl -fsSL https://antigravity.google/install.sh | bash"
    public nonisolated static let manualUpdateShellCommand = "agy update"
    public nonisolated static let manualSignInShellCommand = "agy login"
    public nonisolated static let manualSignOutShellCommand = "agy logout"

    // MARK: - Private Helpers

    private func hasCatalogOAuthCredentials(environment: [String: String]) async -> Bool {
        let fm = FileManager.default
        let home = environment["HOME"] ?? fm.homeDirectoryForCurrentUser.path
        let tokenFiles = [
            "\(home)/.gemini/antigravity-acp/acp_token.json",
            "\(home)/.gemini/antigravity-acp/acp_business_token.json",
        ]
        for path in tokenFiles where fm.fileExists(atPath: path) {
            if let data = try? Data(contentsOf: URL(fileURLWithPath: path)), !data.isEmpty {
                return true
            }
        }
        // Check macOS Keychain only when not forced into file storage for isolated testing.
        if environment["AGY_ACP_FORCE_FILE_STORAGE"] == "true" {
            return false
        }
        for account in ["antigravity-acp", "antigravity-acp-business"] {
            let check = try? await runSimpleCommand(
                executable: "/usr/bin/security",
                arguments: ["find-generic-password", "-s", "gemini", "-a", account],
                timeoutSeconds: 4
            )
            if check?.exitCode == 0 {
                return true
            }
        }
        return false
    }

    struct CommandResult: Sendable {
        let exitCode: Int32
        let stdout: String
        let stderr: String
    }

    /// Child processes can fill either pipe before exiting. Drain both as soon
    /// as data arrives, including bytes delivered after the exit notification.
    /// Apply the deadline to EOF too, since a child may pass its pipes on.
    func runSimpleCommand(
        executable: String,
        arguments: [String],
        environment: [String: String]? = nil,
        timeoutSeconds: Double
    ) async throws -> CommandResult {
        enum Event: Sendable {
            case output(Data, isError: Bool)
            case exit(Int32)
            case deadline
        }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        if let environment { process.environment = environment }
        process.standardInput = FileHandle.nullDevice
        let stdout = Pipe()
        let stderr = Pipe()
        process.standardOutput = stdout
        process.standardError = stderr

        let (events, continuation) = AsyncStream<Event>.makeStream()
        for (pipe, isError) in [(stdout, false), (stderr, true)] {
            pipe.fileHandleForReading.readabilityHandler = { handle in
                let bytes = handle.availableData
                if bytes.isEmpty { handle.readabilityHandler = nil }
                continuation.yield(.output(bytes, isError: isError))
            }
        }
        process.terminationHandler = { continuation.yield(.exit($0.terminationStatus)) }
        defer {
            continuation.finish()
            stdout.fileHandleForReading.readabilityHandler = nil
            stderr.fileHandleForReading.readabilityHandler = nil
            if process.isRunning {
                process.terminate()
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.25) {
                    if process.isRunning { kill(process.processIdentifier, SIGKILL) }
                }
            }
        }

        try Task.checkCancellation()
        try process.run()
        try? stdout.fileHandleForWriting.close()
        try? stderr.fileHandleForWriting.close()
        let timer = Task {
            try await Task.sleep(for: .seconds(timeoutSeconds))
            continuation.yield(.deadline)
        }
        defer { timer.cancel() }

        var status: Int32?
        var openPipes = 2
        var output = Data()
        var diagnostics = Data()
        for await event in events {
            try Task.checkCancellation()
            switch event {
            case .output(let bytes, let isError):
                if bytes.isEmpty {
                    openPipes -= 1
                } else if isError {
                    diagnostics.append(bytes)
                    if diagnostics.count > 65_536 { diagnostics = diagnostics.suffix(65_536) }
                } else {
                    output.append(bytes)
                    if output.count > 1_048_576 { output = output.suffix(1_048_576) }
                }
            case .exit(let code):
                status = code
            case .deadline:
                throw RuntimeError.commandFailed("The command timed out after \(timeoutSeconds.formatted()) seconds.")
            }
            if let status, openPipes == 0 {
                return CommandResult(
                    exitCode: status,
                    stdout: String(decoding: output, as: UTF8.self),
                    stderr: String(decoding: diagnostics, as: UTF8.self)
                )
            }
        }
        throw CancellationError()
    }
}
#endif
