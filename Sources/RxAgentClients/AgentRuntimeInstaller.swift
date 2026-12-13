#if os(macOS)
import CryptoKit
import Foundation
import RxAgentProcess

/// Installs native macOS distributions into the managed CLI directory. Older
/// versions use npm. Install and update leave external installations untouched.
public actor AgentRuntimeInstaller {
    public enum Runtime: String, Sendable {
        case claude
        case codex

        public var package: String {
            switch self {
            case .claude: "@anthropic-ai/claude-code"
            case .codex: "@openai/codex"
            }
        }
    }

    public enum InstallError: LocalizedError {
        case npmMissing
        case invalidVersion
        case failed(String)
        case executableMissing

        public var errorDescription: String? {
            switch self {
            case .npmMissing: "This version requires npm. Choose a version with a native macOS download or install Node.js."
            case .invalidVersion: "Enter a version such as 1.2.3, or use latest."
            case .failed(let message): "Installation failed: \(message)"
            case .executableMissing: "The package installed, but its executable was not found."
            }
        }
    }

    /// Native transfers report compressed bytes. Legacy npm installs estimate
    /// progress from unpacked files in the staging directory.
    public struct Progress: Sendable, Equatable {
        public enum Phase: Sendable, Equatable {
            case resolving
            case downloading
            case verifying
            case finalizing
        }

        public var phase: Phase
        public var resolvedVersion: String?
        public var downloadedBytes: Int64
        public var expectedBytes: Int64?
        public var bytesPerSecond: Double?

        public init(
            phase: Phase, resolvedVersion: String? = nil, downloadedBytes: Int64 = 0,
            expectedBytes: Int64? = nil, bytesPerSecond: Double? = nil
        ) {
            self.phase = phase
            self.resolvedVersion = resolvedVersion
            self.downloadedBytes = downloadedBytes
            self.expectedBytes = expectedBytes
            self.bytesPerSecond = bytesPerSecond
        }

        public var fraction: Double? {
            switch phase {
            case .resolving, .verifying: return nil
            case .finalizing: return 1
            case .downloading:
                guard let expectedBytes, expectedBytes > 0 else { return nil }
                return min(Double(downloadedBytes) / Double(expectedBytes), 1)
            }
        }
    }

    public static let shared = AgentRuntimeInstaller()

    public nonisolated static func executablePath(for runtime: Runtime) -> String {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return support.appendingPathComponent("RxCode/agent-runtimes/\(runtime.rawValue)/node_modules/.bin/\(runtime.rawValue)").path
    }

    public func uninstall(_ runtime: Runtime) throws {
        guard inFlight[runtime] == nil else {
            throw InstallError.failed("Wait for installation to finish before removing the runtime.")
        }
        let root = URL(fileURLWithPath: Self.executablePath(for: runtime))
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        if FileManager.default.fileExists(atPath: root.path) {
            try FileManager.default.removeItem(at: root)
        }
    }

    /// Installs in flight, so a second request for the same runtime waits for
    /// the first and receives its live progress updates instead of racing.
    private struct InFlightInstall {
        let version: String
        let task: Task<Void, Error>
        var listeners: [@Sendable (Progress) -> Void]
        var latestProgress: Progress?
    }
    private var inFlight: [Runtime: InFlightInstall] = [:]

    /// Recover incomplete staging or backup directories left behind if the host
    /// terminated mid-install.
    public func recoverInterruptedInstallations() {
        let fm = FileManager.default
        for runtime in [Runtime.claude, .codex] {
            guard inFlight[runtime] == nil else { continue }
            let root = URL(fileURLWithPath: Self.executablePath(for: runtime))
                .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            let parent = root.deletingLastPathComponent()
            guard let items = try? fm.contentsOfDirectory(at: parent, includingPropertiesForKeys: nil) else { continue }
            let stagingPrefix = "\(runtime.rawValue)-staging-"
            let backupPrefix = "\(runtime.rawValue)-backup-"
            for item in items where item.lastPathComponent.hasPrefix(stagingPrefix) {
                try? fm.removeItem(at: item)
            }
            let backups = items.filter { $0.lastPathComponent.hasPrefix(backupPrefix) }
                .sorted { $0.lastPathComponent > $1.lastPathComponent }
            if !fm.fileExists(atPath: root.path), let newest = backups.first {
                try? fm.moveItem(at: newest, to: root)
                for extra in backups.dropFirst() { try? fm.removeItem(at: extra) }
            } else {
                for backup in backups { try? fm.removeItem(at: backup) }
            }
        }
    }

    private func broadcastProgress(_ update: Progress, for runtime: Runtime) {
        inFlight[runtime]?.latestProgress = update
        for listener in inFlight[runtime]?.listeners ?? [] {
            listener(update)
        }
    }

    /// Install a selected release or update the managed copy to `latest`.
    public func install(
        _ runtime: Runtime,
        version: String,
        progress: (@Sendable (Progress) -> Void)? = nil
    ) async throws {
        if let running = inFlight[runtime] {
            guard running.version == version else {
                throw InstallError.failed("Another version is already being installed.")
            }
            if let progress {
                inFlight[runtime]?.listeners.append(progress)
                if let latest = running.latestProgress { progress(latest) }
            }
            try await running.task.value
            return
        }
        recoverInterruptedInstallations()
        let emit: @Sendable (Progress) -> Void = { update in
            Task { await self.broadcastProgress(update, for: runtime) }
        }
        let task = Task {
            try await self.performInstall(runtime, version: version, progress: emit)
        }
        inFlight[runtime] = InFlightInstall(
            version: version,
            task: task,
            listeners: progress.map { [$0] } ?? []
        )
        defer { inFlight[runtime] = nil }
        try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
    }

    private func performInstall(
        _ runtime: Runtime,
        version: String,
        progress: (@Sendable (Progress) -> Void)? = nil
    ) async throws {
        let requested = version.trimmingCharacters(in: .whitespacesAndNewlines)
        guard requested == "latest" || AgentVersionCatalog.isValid(requested) else {
            throw InstallError.invalidVersion
        }
        try Task.checkCancellation()
        progress?(Progress(phase: .resolving))
        let manifest = try await Self.packageManifest(runtime.package, version: requested)
        let resolvedVersion = manifest.version ?? (requested == "latest" ? nil : requested)

        try Task.checkCancellation()
        let root = URL(fileURLWithPath: Self.executablePath(for: runtime))
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let staging = root.deletingLastPathComponent()
            .appendingPathComponent("\(runtime.rawValue)-staging-\(UUID().uuidString)")
        let backup = root.deletingLastPathComponent()
            .appendingPathComponent("\(runtime.rawValue)-backup-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: staging) }

        if let archive = manifest.archive {
            try await installNative(runtime, archive: archive, staging: staging, version: resolvedVersion, progress: progress)
        } else {
            try await installLegacy(runtime, requested: resolvedVersion ?? requested, staging: staging, manifest: manifest, progress: progress)
        }
        try Task.checkCancellation()
        let installedBinary = staging.appendingPathComponent("node_modules/.bin/\(runtime.rawValue)").path
        guard FileManager.default.isExecutableFile(atPath: installedBinary) else {
            throw InstallError.executableMissing
        }
        progress?(Progress(
            phase: .finalizing,
            resolvedVersion: resolvedVersion,
            downloadedBytes: Self.directorySize(staging),
            expectedBytes: manifest.unpackedSize
        ))
        if FileManager.default.fileExists(atPath: root.path) {
            try FileManager.default.moveItem(at: root, to: backup)
        }
        do {
            try FileManager.default.moveItem(at: staging, to: root)
            try? FileManager.default.removeItem(at: backup)
        } catch {
            if FileManager.default.fileExists(atPath: backup.path) {
                try? FileManager.default.moveItem(at: backup, to: root)
            }
            throw error
        }
    }

    private func installNative(
        _ runtime: Runtime, archive: Archive, staging: URL, version: String?,
        progress: (@Sendable (Progress) -> Void)?
    ) async throws {
        let file = staging.appending(path: "download.tgz")
        defer { try? FileManager.default.removeItem(at: file) }
        try await AgentArchiveTransfer.download(archive.url, to: file) { received, expected, speed in
            progress?(Progress(
                phase: .downloading, resolvedVersion: version, downloadedBytes: received,
                expectedBytes: expected, bytesPerSecond: speed
            ))
        }
        progress?(Progress(phase: .verifying, resolvedVersion: version))
        try await Self.unpackNative(runtime, file: file, integrity: archive.integrity, staging: staging)
    }

    static func unpackNative(_ runtime: Runtime, file: URL, integrity: String, staging: URL) async throws {
        let data = try Data(contentsOf: file, options: .mappedIfSafe)
        guard "sha512-" + Data(SHA512.hash(data: data)).base64EncodedString() == integrity else {
            throw InstallError.failed("The package checksum did not match.")
        }
        try Task.checkCancellation()
        let tar = try ManagedProcess.launch(
            executable: "/usr/bin/tar", arguments: ["-xzf", file.path, "-C", staging.path, "package"],
            environment: ["PATH": "/usr/bin:/bin"], workingDirectory: staging.path
        )
        tar.closeStdin()
        let exit = await withTaskCancellationHandler {
            await tar.waitForExit()
        } onCancel: {
            Task { await tar.terminate() }
        }
        try Task.checkCancellation()
        guard exit == 0 else { throw InstallError.failed("Could not unpack the macOS package.") }
        #if arch(arm64)
        let triple = "aarch64-apple-darwin"
        #else
        let triple = "x86_64-apple-darwin"
        #endif
        let vendor = "package/vendor/\(triple)"
        let candidates = runtime == .claude ? ["package/claude"] : ["\(vendor)/bin/codex", "\(vendor)/codex/codex"]
        let root = staging.resolvingSymlinksInPath().appendingPathComponent("package").path + "/"
        guard let binary = candidates.first(where: { candidate in
            let file = staging.appendingPathComponent(candidate).resolvingSymlinksInPath()
            return file.path.hasPrefix(root) && FileManager.default.isExecutableFile(atPath: file.path)
        }) else {
            throw InstallError.executableMissing
        }
        let bin = staging.appendingPathComponent("node_modules/.bin")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: bin.appendingPathComponent(runtime.rawValue).path,
                                                  withDestinationPath: "../../\(binary)")
    }

    private func installLegacy(
        _ runtime: Runtime, requested: String, staging: URL, manifest: PackageManifest,
        progress: (@Sendable (Progress) -> Void)?
    ) async throws {
        let resolvedVersion = manifest.version
        let shellPath = await ShellEnvironment.shared.environment()["PATH"] ?? ""
        let path = [shellPath, "/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", ProcessInfo.processInfo.environment["PATH"] ?? ""]
            .filter { !$0.isEmpty }.joined(separator: ":")
        guard let npm = path.split(separator: ":")
            .map({ URL(fileURLWithPath: String($0)).appendingPathComponent("npm").path })
            .first(where: { FileManager.default.isExecutableFile(atPath: $0) })
        else { throw InstallError.npmMissing }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: npm)
        process.arguments = ["install", "--prefix", staging.path, "--no-audit", "--no-fund", "\(runtime.package)@\(requested)"]
        var environment = ProcessInfo.processInfo.environment
        environment["PATH"] = path
        process.environment = environment
        let output = Pipe()
        process.standardOutput = output
        process.standardError = output
        let (completion, continuation) = AsyncStream<Void>.makeStream()
        process.terminationHandler = { _ in
            continuation.yield()
            continuation.finish()
        }
        try process.run()
        progress?(Progress(phase: .downloading, resolvedVersion: resolvedVersion, expectedBytes: manifest.unpackedSize))
        let started = Date()
        let monitor = Task.detached {
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(300))
                guard !Task.isCancelled else { break }
                let size = Self.directorySize(staging)
                let elapsed = Date().timeIntervalSince(started)
                progress?(Progress(
                    phase: .downloading, resolvedVersion: resolvedVersion, downloadedBytes: size,
                    expectedBytes: manifest.unpackedSize, bytesPerSecond: elapsed > 0 ? Double(size) / elapsed : nil
                ))
            }
        }
        // Cancelling ends npm, which closes its output and ends the wait.
        let running = process
        let data = await withTaskCancellationHandler {
            let data = await Task.detached { output.fileHandleForReading.readDataToEndOfFile() }.value
            for await _ in completion { break }
            return data
        } onCancel: {
            if running.isRunning { running.terminate() }
        }
        monitor.cancel()
        try Task.checkCancellation()
        guard process.terminationStatus == 0 else {
            let message = String(data: data, encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? "npm exited with status \(process.terminationStatus)"
            throw InstallError.failed(String(message.suffix(500)))
        }
    }

    private struct Archive {
        let url: URL
        let integrity: String
    }

    private struct PackageManifest: Sendable {
        let version: String?
        let unpackedSize: Int64?
        let archive: Archive?
    }

    /// Older releases lack a platform package and use the legacy installer.
    private static func packageManifest(_ package: String, version: String) async throws -> PackageManifest {
        guard let root = await registryDocument(package, version: version) else {
            throw InstallError.failed("Could not load the release metadata for \(package)@\(version).")
        }
        var archive: Archive?
        var size = (root.dist?["unpackedSize"] as? NSNumber)?.int64Value
        #if arch(arm64)
        let platform = "darwin-arm64"
        #else
        let platform = "darwin-x64"
        #endif
        if let optional = root.object["optionalDependencies"] as? [String: String],
           let (name, spec) = optional.first(where: { $0.key.hasSuffix(platform) }) {
            guard let target = aliasTarget(name: name, spec: spec),
                  let binary = await registryDocument(target.name, version: target.version),
                  let address = binary.dist?["tarball"] as? String, let url = URL(string: address),
                  url.scheme == "https", url.host == "registry.npmjs.org",
                  let integrity = binary.dist?["integrity"] as? String else {
                throw InstallError.failed("Could not resolve the native macOS download.")
            }
            size = (binary.dist?["unpackedSize"] as? NSNumber)?.int64Value
            archive = Archive(url: url, integrity: integrity)
        }
        return PackageManifest(version: root.object["version"] as? String, unpackedSize: size, archive: archive)
    }

    /// Resolves `npm:@scope/pkg@1.2.3` aliases (used by Codex) to name/version.
    static func aliasTarget(name: String, spec: String) -> (name: String, version: String)? {
        guard spec.hasPrefix("npm:") else { return (name, spec) }
        let target = spec.dropFirst(4)
        guard let at = target.lastIndex(of: "@"), at != target.startIndex else { return nil }
        return (String(target[..<at]), String(target[target.index(after: at)...]))
    }

    private static func registryDocument(
        _ package: String,
        version: String
    ) async -> (object: [String: Any], dist: [String: Any]?)? {
        var allowed = CharacterSet.urlPathAllowed
        allowed.remove(charactersIn: "/")
        guard let name = package.addingPercentEncoding(withAllowedCharacters: allowed),
              let tag = version.addingPercentEncoding(withAllowedCharacters: allowed),
              let url = URL(string: "https://registry.npmjs.org/\(name)/\(tag)")
        else { return nil }
        var request = URLRequest(url: url)
        request.timeoutInterval = 10
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return nil }
        return (object, object["dist"] as? [String: Any])
    }

    private nonisolated static func directorySize(_ url: URL) -> Int64 {
        guard let enumerator = FileManager.default.enumerator(
            at: url,
            includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey]
        ) else { return 0 }
        var total: Int64 = 0
        for case let file as URL in enumerator {
            guard let values = try? file.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey]),
                  values.isRegularFile == true
            else { continue }
            total += Int64(values.fileSize ?? 0)
        }
        return total
    }
}
#endif
