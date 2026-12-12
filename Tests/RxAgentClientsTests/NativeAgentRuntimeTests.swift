#if os(macOS)
import CryptoKit
import Foundation
import Testing
@testable import RxAgentClients

@Suite("Native CLI management")
struct NativeAgentRuntimeTests {
    private struct Fixture {
        let root: URL
        let binary: URL

        init(_ script: String) throws {
            root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            binary = root.appending(path: "cli")
            try script.write(to: binary, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: binary.path)
        }

        func remove() { try? FileManager.default.removeItem(at: root) }
    }

    @Test("CLI version output, prereleases and numeric updates")
    func versions() {
        #expect(AgentRuntimeVersion.parse("codex-cli 0.165.0-beta.2+build.1") == "0.165.0-beta.2+build.1")
        #expect(AgentRuntimeVersion.parse("2.1.310 (Claude Code)\n") == "2.1.310")
        #expect(AgentRuntimeVersion.parse(nil) == nil)
        #expect(AgentRuntimeVersion.isUpdate("0.170.0", for: "codex-cli 0.99.0"))
        #expect(AgentRuntimeVersion.isUpdate("0.165.0", for: "codex-cli 0.165.0-beta.2"))
        #expect(!AgentRuntimeVersion.isUpdate("0.165.0+build.2", for: "0.165.0+build.1"))
        #expect(!AgentRuntimeVersion.isUpdate("0.166.0-beta.1", for: "codex-cli 0.165.0"))
        #expect(!AgentRuntimeVersion.isUpdate("0.165.0", for: "0.166.0"))
        #expect(!AgentRuntimeVersion.isUpdate("0.165.0", for: nil))
    }

    @Test("Malformed versions are rejected before any network or disk changes")
    func invalidVersion() async throws {
        do {
            try await AgentRuntimeInstaller.shared.install(.claude, version: "1.0.0/../bad")
            Issue.record("Invalid version accepted")
        } catch AgentRuntimeInstaller.InstallError.invalidVersion {}
        let alias = AgentRuntimeInstaller.aliasTarget(name: "codex-darwin-arm64", spec: "npm:@openai/codex@1.2.3-darwin-arm64")
        #expect(alias?.name == "@openai/codex")
        #expect(alias?.version == "1.2.3-darwin-arm64")
    }

    @Test("Verify archive before staging, and retain access to native sidecars", arguments: [
        AgentRuntimeInstaller.Runtime.claude, .codex,
    ])
    func archive(runtime: AgentRuntimeInstaller.Runtime) async throws {
        let fixture = try Fixture("#!/bin/sh\nexit 0\n")
        defer { fixture.remove() }
        let root = fixture.root
        #if arch(arm64)
        let triple = "aarch64-apple-darwin"
        #else
        let triple = "x86_64-apple-darwin"
        #endif
        let target = runtime == .claude ? "package/claude" : "package/vendor/\(triple)/bin/codex"
        let binary = root.appending(path: target)
        try FileManager.default.createDirectory(at: binary.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: fixture.binary, to: binary)
        let archive = root.appending(path: "fixture.tgz")
        let tar = Process()
        tar.executableURL = URL(filePath: "/usr/bin/tar")
        tar.arguments = ["-czf", archive.path, "-C", root.path, "package"]
        try tar.run()
        tar.waitUntilExit()
        try #require(tar.terminationStatus == 0)

        let staging = root.appending(path: "staging")
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: false)
        do {
            try await AgentRuntimeInstaller.unpackNative(runtime, file: archive, integrity: "sha512-invalid", staging: staging)
            Issue.record("Tampered archive was extracted")
        } catch AgentRuntimeInstaller.InstallError.failed(let message) {
            #expect(message.contains("checksum"))
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: staging.path).isEmpty)
        let digest = Data(SHA512.hash(data: try Data(contentsOf: archive))).base64EncodedString()
        try await AgentRuntimeInstaller.unpackNative(runtime, file: archive, integrity: "sha512-" + digest, staging: staging)
        let moved = root.appending(path: "installed")
        try FileManager.default.moveItem(at: staging, to: moved)
        let entry = moved.appending(path: "node_modules/.bin/" + runtime.rawValue)
        #expect(FileManager.default.isExecutableFile(atPath: entry.path))
        #expect(entry.resolvingSymlinksInPath().path == moved.appending(path: target).resolvingSymlinksInPath().path)
    }

    @Test("Claude discovery and authentication use the selected binary")
    func claudeAuth() async throws {
        let fixture = try Fixture("""
        #!/bin/sh
        case "$*" in
          --version) echo '2.3.4 (Claude Code)' ;;
          'auth login') echo '{"loggedIn": true}' > "$0.status" ;;
          'auth logout') echo '{"loggedIn": false}' > "$0.status" ;;
          'auth status') cat "$0.status" ;;
          *) exit 1 ;;
        esac
        """)
        defer { fixture.remove() }
        let runtime = NativeAgentRuntime(.claude, binaryPath: fixture.binary.path)
        let installation = try #require(await runtime.discover())
        #expect(!installation.isManaged)
        #expect(installation.version == "2.3.4")
        #expect(await !runtime.isSignedIn())
        try await runtime.signIn { _ in false }
        #expect(await runtime.isSignedIn())
        try await runtime.signOut()
        #expect(await !runtime.isSignedIn())
    }

    @Test("Claude sign-in can hand off a prompt without a newline or a stalled process")
    func terminalFallback() async throws {
        let fixture = try Fixture("""
        #!/bin/sh
        if [ "$1" = prompt ]; then printf 'Paste code here > ' >&2; fi
        exec /bin/sleep 10
        """)
        defer { fixture.remove() }
        let runtime = NativeAgentRuntime(.claude, binaryPath: fixture.binary.path)
        await #expect(throws: NativeAgentRuntime.AuthError.terminalRequired) {
            _ = try await runtime.command(fixture.binary.path, ["prompt"], timeout: .seconds(3), interactiveLogin: true)
        }
        await #expect(throws: NativeAgentRuntime.AuthError.terminalRequired) {
            _ = try await runtime.command(fixture.binary.path, ["wait"], timeout: .milliseconds(100), interactiveLogin: true)
        }
    }

    @Test("Named accounts isolate sign-in and retain unrelated launch overrides")
    func accountEnvironment() async throws {
        let fixture = try Fixture("""
        #!/bin/sh
        case "$CLAUDE_CONFIG_DIR" in
          "${0%/*}/work"|"${0%/*}/personal") ;;
          *) exit 1 ;;
        esac
        case "$*" in
          'auth login') echo '{"loggedIn": true}' > "$CLAUDE_CONFIG_DIR/status" ;;
          'auth logout') echo '{"loggedIn": false}' > "$CLAUDE_CONFIG_DIR/status" ;;
          'auth status') cat "$CLAUDE_CONFIG_DIR/status" ;;
          *) exit 1 ;;
        esac
        """)
        defer { fixture.remove() }
        let work = fixture.root.appending(path: "work")
        let personal = fixture.root.appending(path: "personal")
        let first = NativeAgentRuntime(.claude, binaryPath: fixture.binary.path, accountDirectory: work)
        let second = NativeAgentRuntime(.claude, binaryPath: fixture.binary.path, accountDirectory: personal)
        try await first.signIn { _ in false }
        #expect(await first.isSignedIn())
        #expect(await !second.isSignedIn())
        try await second.signIn { _ in false }
        try await first.signOut()
        #expect(await !first.isSignedIn())
        #expect(await second.isSignedIn())

        let overrides = ["CLAUDE_CONFIG_DIR": "other", "ANTHROPIC_API_KEY": "override",
                         "CLAUDE_CODE_OAUTH_TOKEN": "override", "SAFE_FLAG": "keep"]
        let client = ClaudeCodeClient(accountDirectory: work, environment: overrides)
        let environment = try await client.launchEnvironment()
        #expect(environment["CLAUDE_CONFIG_DIR"] == client.sessionScope)
        #expect(environment["ANTHROPIC_API_KEY"] == nil)
        #expect(environment["CLAUDE_CODE_OAUTH_TOKEN"] == nil)
        #expect(environment["SAFE_FLAG"] == "keep")
        let original = try await ClaudeCodeClient(environment: overrides).launchEnvironment()
        #expect(original["CLAUDE_CONFIG_DIR"] == "other")
        #expect(original["ANTHROPIC_API_KEY"] == "override")

        let codex = CodexClient(accountDirectory: work, environment: [
            "CODEX_HOME": "other", "OPENAI_API_KEY": "override", "CODEX_API_KEY": "override",
        ])
        let scoped = try await codex.launchEnvironment()
        #expect(scoped["CODEX_HOME"] == codex.sessionScope)
        #expect(scoped["OPENAI_API_KEY"] == nil)
        #expect(scoped["CODEX_API_KEY"] == nil)
        let bad = CodexClient(accountDirectory: fixture.binary)
        await #expect(throws: (any Error).self) { _ = try await bad.launchEnvironment() }
    }

    @Test("Codex waits for matching browser completion and uses account/logout")
    func codexAuth() async throws {
        let fixture = try Fixture("""
        #!/usr/bin/python3 -I
        import json, os, pathlib, sys
        directory = pathlib.Path(os.environ['CODEX_HOME'])
        assert directory.parent.resolve() == pathlib.Path(sys.argv[0]).parent.resolve()
        path = directory / 'status'
        if sys.argv[1:] == ['login', 'status']: sys.exit(0 if path.exists() else 1)
        assert sys.argv[1:] == ['app-server', '--listen', 'stdio://']
        def send(message): print(json.dumps(message), flush=True)
        for line in sys.stdin:
            request = json.loads(line)
            method = request['method']
            if method == 'initialized': continue
            if method == 'initialize': send({'id': request['id'], 'result': {}})
            elif method == 'account/login/start':
                assert request['params']['type'] == 'chatgpt'
                send({'id': request['id'], 'result': {'authUrl': 'https://example.com/test', 'loginId': 'expected'}})
                send({'method': 'account/login/completed', 'params': {'loginId': 'wrong', 'success': False}})
                path.touch()
                send({'method': 'account/login/completed', 'params': {'loginId': 'expected', 'success': True}})
            elif method == 'account/logout':
                path.unlink()
                send({'id': request['id'], 'result': None})
            else: raise AssertionError(method)
        """)
        defer { fixture.remove() }
        let runtime = NativeAgentRuntime(.codex, binaryPath: fixture.binary.path, accountDirectory: fixture.root.appending(path: "work"))
        let other = NativeAgentRuntime(.codex, binaryPath: fixture.binary.path, accountDirectory: fixture.root.appending(path: "personal"))
        #expect(await !runtime.isSignedIn())
        try await runtime.signIn { $0.absoluteString == "https://example.com/test" }
        #expect(await runtime.isSignedIn())
        #expect(await !other.isSignedIn())
        try await other.signIn { _ in true }
        try await runtime.signOut()
        #expect(await !runtime.isSignedIn())
        #expect(await other.isSignedIn())
    }
}
#endif
