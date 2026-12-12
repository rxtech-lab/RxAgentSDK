#if os(macOS)
import Foundation
import Synchronization
import Testing
@testable import RxAgentClients

@Suite("ACP client registry", .serialized)
struct ACPClientRegistryTests {
    private typealias Failure = ACPClientRegistry.InstallError
    private let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)

    private func registry() -> ACPClientRegistry {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [RegistryFixture.self]
        return ACPClientRegistry(installRoot: root.appending(path: "clients"), sessionConfiguration: config)
    }

    private func binary(_ cmd: String = "./agent") -> ACPRegistryEntry {
        .init(id: "demo", name: "Demo", version: "2.1.0", distribution: .init(binary: [
            ACPRegistryEntry.platform: .init(archive: "https://example.invalid/agent.tgz", cmd: cmd,
                                             args: ["acp"], env: ["DEFAULT": "1"])
        ]))
    }

    private func cleanup() {
        RegistryFixture.data.withLock { $0 = nil }
        try? FileManager.default.removeItem(at: root)
    }

    @Test func cachedRegistryExcludesLegacyAndUnsupportedIDs() async throws {
        defer { cleanup() }
        let entries = ["demo", "antigravity-acp", "../invalid", "demo"].map { id in
            var entry = binary()
            entry.id = id
            return entry
        }
        let data = try JSONEncoder().encode(["agents": entries])
        RegistryFixture.data.withLock { $0 = data }
        let catalog = registry()
        #expect(try await catalog.agents() == [binary()])
        RegistryFixture.data.withLock { $0 = nil }
        #expect(try await registry().agents() == [binary()])
    }

    @Test func binaryProgressUpdateAndRemoval() async throws {
        defer { cleanup() }
        let data = try archive()
        RegistryFixture.data.withLock { $0 = data }
        let catalog = registry()
        let progress = Mutex<[ACPClientRegistry.Progress]>([])
        var installed = try await catalog.install(binary()) { update in
            progress.withLock { $0.append(update) }
        }
        let events = progress.withLock { $0 }
        let transfer = try #require(events.last { $0.phase == .downloading })
        #expect(transfer.downloadedBytes == data.count)
        #expect(transfer.fraction == 1)
        #expect((transfer.bytesPerSecond ?? 0) > 0)
        #expect(events.map(\.phase).suffix(2) == [.extracting, .preparing])
        #expect(await installed.makeClient().isAvailable())
        installed.authMethodID = "login"
        installed.extraEnvironment = ["DEFAULT": "override"]
        installed.extraArguments = ["--test"]
        var latest = binary()
        latest.version = "3.0.0"
        let updated = try await catalog.install(latest, replacing: installed)
        #expect(updated.version == latest.version)
        #expect(updated.id == installed.id)
        #expect(updated.makeClient().authenticationMethodID == "login")
        #expect(updated.makeClient().environmentOverrides["DEFAULT"] == "override")
        #expect(updated.makeClient().resolvedLaunch().arguments == ["acp", "--test"])
        #expect(try JSONDecoder().decode(ACPInstallation.self, from: JSONEncoder().encode(updated)) == updated)
        try await catalog.uninstall(updated)
        #expect(await !installed.makeClient().isAvailable())
        #expect(await !updated.makeClient().isAvailable())
    }

    @Test func failedUpdateLeavesPreviousVersionAvailable() async throws {
        defer { cleanup() }
        let data = try archive()
        RegistryFixture.data.withLock { $0 = data }
        let catalog = registry()
        let installed = try await catalog.install(binary())
        var broken = binary("missing")
        broken.version = "3.0.0"
        await #expect(throws: Failure.missingExecutable) {
            _ = try await catalog.install(broken, replacing: installed)
        }
        #expect(await installed.makeClient().isAvailable())
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.appending(path: "clients/demo").path) == ["2.1.0"])
    }

    @Test func cancelledArchiveTransferDoesNotFallBackToPackage() async throws {
        defer { cleanup() }
        let (events, started) = AsyncStream<Void>.makeStream()
        RegistryFixture.onStart.withLock { $0 = started }
        defer { RegistryFixture.onStart.withLock { $0 = nil } }
        var entry = binary()
        entry.distribution.npx = .init(package: "example", env: ["PATH": root.path])
        let catalog = registry()
        let download = Task {
            defer { started.finish() }
            return try await catalog.install(entry)
        }
        for await _ in events { break }
        download.cancel()
        await #expect(throws: CancellationError.self) { try await download.value }
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.appending(path: "clients/demo").path).isEmpty)
    }

    @Test func rejectUnsafeLocationsAndUnavailableVersions() async throws {
        defer { cleanup() }
        let catalog = registry()
        await #expect(throws: Failure.invalidArchive) { _ = try await catalog.install(binary("../agent")) }
        await #expect(throws: Failure.invalidRelease) { _ = try await catalog.install(binary(), version: "..") }
        await #expect(throws: Failure.unavailableVersion) { _ = try await catalog.install(binary(), version: "1.0.0") }
        let external = ACPInstallation(registryID: "demo", name: "External", launch: .binary(path: "/usr/bin/true", args: []))
        try FileManager.default.createDirectory(at: root.appending(path: "clients/demo"), withIntermediateDirectories: true)
        await #expect(throws: Failure.invalidArchive) { try await catalog.uninstall(external) }
    }

    @Test(arguments: ["npx", "uvx"])
    func exactPackageReleasesAreProbed(_ runner: String) async throws {
        defer { cleanup() }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let tool = root.appending(path: runner)
        let log = root.appending(path: "handshake")
        try #"""
        #!/usr/bin/python3
        import sys, json, os
        request = json.loads(sys.stdin.readline())
        with open(os.environ["LOG"], "w") as f:
            f.write(request["method"] + " " + " ".join(sys.argv[1:]))
        print(json.dumps({"jsonrpc":"2.0","id":request["id"],"result":{"protocolVersion":1}}), flush=True)
        """#.write(to: tool, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: tool.path)
        var entry = binary()
        let env = ["PATH": root.path, "LOG": log.path]
        if runner == "npx" {
            entry.distribution.npx = .init(package: "@vendor/agent@2.1.0", args: ["acp"], env: env)
        } else {
            entry.distribution.uvx = .init(package: "demo-agent==2.1.0", args: ["acp"], env: env)
        }
        let installed = try await registry().install(entry, version: "1.0.2")
        #expect(installed.version == "1.0.2")
        let invocation = try String(contentsOf: log, encoding: .utf8)
        #expect(invocation == (runner == "npx" ? "initialize -y @vendor/agent@1.0.2 acp" : "initialize demo-agent@1.0.2 acp"))
    }

    private func archive() throws -> Data {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try "#!/bin/sh\nexit 0\n".write(to: root.appending(path: "agent"), atomically: true, encoding: .utf8)
        let tar = Process()
        let file = root.appending(path: "agent.tgz")
        tar.executableURL = URL(filePath: "/usr/bin/tar")
        tar.arguments = ["-czf", file.path, "-C", root.path, "agent"]
        try tar.run()
        tar.waitUntilExit()
        try #require(tar.terminationStatus == 0)
        return try Data(contentsOf: file)
    }
}

private final class RegistryFixture: URLProtocol, @unchecked Sendable {
    static let data = Mutex<Data?>(nil)
    static let onStart = Mutex<AsyncStream<Void>.Continuation?>(nil)

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        if let started = Self.onStart.withLock({ $0 }) {
            started.yield()
            return
        }
        guard let payload = Self.data.withLock({ $0 }) else {
            client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
            return
        }
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1",
                                       headerFields: ["Content-Length": String(payload.count)])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: payload)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
#endif
