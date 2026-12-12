#if os(macOS)
import Foundation
import RxAgentCore
import Testing
@testable import RxAgentClients

@Suite("Google Antigravity factory and runtime")
struct AntigravityTests {
    private func fixture(_ script: String, run: (URL) async throws -> Void) async throws {
        let directory = URL.temporaryDirectory.appending(path: "agy fixture \(UUID())")
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: directory) }
        let cli = directory.appending(path: "agy")
        try ("#!/bin/sh\nset -eu\n" + script + "\n").write(to: cli, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: cli.path)
        try await run(cli)
    }

    @Test("Discovers an external agy and verifies account changes and the updated version")
    func officialCLI() async throws {
        try await fixture("""
        case "$*" in
          --version)
            if [ -f "$0.updated" ]; then echo 'agy 1.6.0'; else echo 'agy 1.5.1'; fi ;;
          'login --status')
            if [ -f "$0.out" ]; then echo 'Not signed in' >&2; exit 1; fi
            echo 'Signed in as test@example.test (Google OAuth)' ;;
          logout) : > "$0.out" ;;
          update) : > "$0.updated" ;;
          *) exit 2 ;;
        esac
        """) { cli in
            let runtime = AntigravityRuntime()
            let environment = ["PATH": cli.deletingLastPathComponent().path]
            let found = await runtime.discoverOfficialCLI(environment: environment)
            let installation = try #require(found)
            try #require(installation.executablePath == cli.standardizedFileURL.path)
            #expect(installation.version == "1.5.1")
            #expect(runtime.signInCommand(for: installation) == [cli.path, "login"])
            #expect(runtime.signInCommand(for: installation, noBrowser: true) == [cli.path, "login", "--no-browser"])
            let current = await runtime.accountStatus(for: installation, environment: environment)
            #expect(current.accountEmail == "test@example.test")
            #expect(current.state == .googleOAuth)
            try await runtime.signOut(for: installation, environment: environment)
            let afterLogout = await runtime.accountStatus(for: installation, environment: environment)
            #expect(afterLogout.state == .signedOut)
            let updated = try await runtime.updateOfficialCLI(executablePath: cli.path)
            #expect(updated.version == "1.6.0")
            #expect(updated.executablePath == cli.path)
            #expect(updated.source == .path)
        }
    }

    @Test("Failed native updates leave an external installation intact")
    func failedExternalUpdate() async throws {
        try await fixture("""
        echo 'Use the package manager' >&2
        exit 2
        """) { cli in
            let runtime = AntigravityRuntime()
            let original = try Data(contentsOf: cli)
            try #require(!AntigravityRuntime.canReplaceCLI(at: cli.path))
            do {
                _ = try await runtime.updateOfficialCLI(executablePath: cli.path)
                Issue.record("Expected the update to fail")
            } catch AntigravityRuntime.RuntimeError.commandFailed(let message) {
                #expect(message.contains("Use the package manager"))
            }
            #expect(try Data(contentsOf: cli) == original)
        }
    }

    @Test("Cancellation interrupts an in-flight agy update")
    func cancelOfficialUpdate() async throws {
        try await fixture("""
        : > "$0.started"
        exec /bin/sleep 10
        """) { cli in
            let runtime = AntigravityRuntime()
            let task = Task { try await runtime.updateOfficialCLI(executablePath: cli.path) }
            defer { task.cancel() }
            let marker = cli.path + ".started"
            let deadline = ContinuousClock.now + .seconds(3)
            while !FileManager.default.fileExists(atPath: marker), ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            try #require(FileManager.default.fileExists(atPath: marker))
            task.cancel()
            await #expect(throws: CancellationError.self) { try await task.value }
            #expect(ContinuousClock.now < deadline + .seconds(2))
        }
    }

    @Test("Builds default official agy acp client with readTextFile disabled")
    func buildsDefaultClient() throws {
        let factory = AntigravityFactory()
        let client = try factory.makeClient(
            configuration: AgentClientConfiguration(clientID: .antigravity)
        )

        #expect(client.id == .antigravity)
        #expect(client.displayName == "Google Antigravity")
        #expect(client.provider == .acp)
        #expect(client.capabilities.contains(.modelSelection))
        #expect(client.capabilities.contains(.thinking))
        #expect(client.capabilities.contains(.planMode))

        let acpClient = try #require(client as? ACPClient)
        #expect(acpClient.readTextFileCapability == false)
        #expect(acpClient.writeTextFileCapability == false)
        let launch = acpClient.resolvedLaunch()
        #expect(launch.executable == "/usr/bin/env")
        #expect(launch.arguments == ["agy", "acp"])
    }

    @Test("Supports executable and argument overrides for catalog installations")
    func supportsCatalogOverrides() throws {
        let factory = AntigravityFactory()
        let config = AgentClientConfiguration(
            clientID: .antigravity,
            extraBody: [
                "executablePath": .string("/opt/catalog/agy_acp_server.par"),
                "arguments": .array([]),
            ]
        )
        let client = try factory.makeClient(configuration: config)
        let acpClient = try #require(client as? ACPClient)
        let launch = acpClient.resolvedLaunch()
        #expect(launch.executable == "/opt/catalog/agy_acp_server.par")
        #expect(launch.arguments.isEmpty)
    }

    @Test("Rejects a configuration for another client")
    func rejectsMismatchedConfiguration() {
        #expect(throws: AgentClientRegistryError.configurationMismatch(
            expected: .antigravity,
            actual: .codex
        )) {
            try AntigravityFactory().makeClient(
                configuration: AgentClientConfiguration(clientID: .codex)
            )
        }
    }

    @Test("Parses version strings and release manifests")
    func parsesVersionAndManifest() throws {
        #expect(AntigravityRuntime.parseVersionString("1.5.29\n") == "1.5.29")
        #expect(AntigravityRuntime.parseVersionString("agy version 1.6.0-beta.1") == "1.6.0-beta.1")
        #expect(AntigravityRuntime.parseVersionString("no version") == nil)

        let manifestJSON = """
        {
          "version": "1.5.29",
          "url": "https://example.test/agy.tar.gz",
          "sha512": "ABCDEF0123456789"
        }
        """
        let manifest = try AntigravityRuntime.decodeManifest(Data(manifestJSON.utf8))
        #expect(manifest.version == "1.5.29")
        #expect(manifest.url.absoluteString == "https://example.test/agy.tar.gz")
        #expect(manifest.sha512 == "abcdef0123456789")
    }

    @Test("Distinguishes Google OAuth from environment credentials and signed-out states")
    func parsesAccountStatus() {
        let oauth = AntigravityRuntime.parseLoginStatusOutput(
            exitCode: 0,
            output: "Signed in as dev@example.com (Google OAuth).",
            detectedEnvKeys: []
        )
        #expect(oauth.state == .googleOAuth)
        #expect(oauth.isSignedInWithGoogle)
        #expect(oauth.accountEmail == "dev@example.com")
        #expect(oauth.accountLabel == "Google OAuth")

        let envOnly = AntigravityRuntime.parseLoginStatusOutput(
            exitCode: 1,
            output: "Error: not signed in; run 'agy login' to sign in",
            detectedEnvKeys: ["GEMINI_API_KEY"]
        )
        #expect(envOnly.state == .environmentCredentialsOnly)
        #expect(!envOnly.isSignedInWithGoogle)
        #expect(envOnly.hasEnvironmentCredentials)
        #expect(envOnly.detectedEnvironmentVariables == ["GEMINI_API_KEY"])

        let signedOut = AntigravityRuntime.parseLoginStatusOutput(
            exitCode: 1,
            output: "Error: not signed in",
            detectedEnvKeys: []
        )
        #expect(signedOut.state == .signedOut)
        #expect(signedOut.needsSignIn)
    }

    @Test("Decodes agy usage --json output")
    func decodesUsageJSON() throws {
        let json = """
        {
          "command": {
            "name": "usage",
            "data": {
              "groups": [
                {
                  "label": "Gemini",
                  "models": ["gemini-4-neon"],
                  "buckets": [
                    {
                      "window": "5h",
                      "remaining_fraction": 0.75,
                      "reset_time": "2026-12-11T17:00:00Z"
                    }
                  ]
                }
              ]
            }
          }
        }
        """
        let snapshot = try AntigravityRuntime.decodeUsageJSON(Data(json.utf8))
        #expect(snapshot.groups.count == 1)
        #expect(snapshot.groups[0].label == "Gemini")
        #expect(snapshot.groups[0].buckets.count == 1)
        #expect(snapshot.groups[0].buckets[0].window == "5h")
        #expect(abs(snapshot.groups[0].buckets[0].usedFraction - 0.25) < 0.001)
    }

    @Test("Prefers official CLI over catalog installation when both exist")
    func prefersOfficialInstallation() {
        let runtime = AntigravityRuntime()
        let official = AntigravityInstallation(
            kind: .officialCLI,
            executablePath: "/Users/test/.local/bin/agy",
            arguments: ["acp"],
            version: "1.5.29",
            source: .localBin
        )
        let catalog = AntigravityInstallation(
            kind: .catalogBinary,
            executablePath: "/Users/test/Library/Application Support/RxCode/acp-binaries/antigravity-acp/1.5.2/agy_acp_server.par",
            arguments: [],
            version: "1.5.2",
            source: .catalog
        )
        #expect(runtime.preferredInstallation(official: official, catalog: catalog)?.kind == .officialCLI)
        #expect(runtime.preferredInstallation(official: nil, catalog: catalog)?.kind == .catalogBinary)
    }

    @Test("Decodes live agy 1.5.29 usage JSON with group name field")
    func decodesLiveCLIUsageJSONWithNameField() throws {
        let json = """
        {
          "status": "SUCCESS",
          "command": {
            "name": "usage",
            "data": {
              "groups": [
                {
                  "name": "Gemini Models",
                  "buckets": [
                    {
                      "id": "gemini-weekly",
                      "name": "Weekly Limit Remaining",
                      "window": "weekly",
                      "remaining_fraction": 0.60,
                      "reset_time": "2026-12-13T11:20:38Z"
                    },
                    {
                      "id": "gemini-5h",
                      "name": "Five Hour Limit Remaining",
                      "window": "5h",
                      "remaining_fraction": 0.625,
                      "reset_time": "2026-12-11T14:58:12Z"
                    }
                  ]
                }
              ]
            }
          }
        }
        """
        let snapshot = try AntigravityRuntime.decodeUsageJSON(Data(json.utf8))
        #expect(snapshot.groups.count == 1)
        #expect(snapshot.groups[0].label == "Gemini Models")
        #expect(snapshot.groups[0].buckets.count == 2)
        #expect(snapshot.groups[0].buckets[1].window == "5h")
        #expect(abs(snapshot.groups[0].buckets[1].usedFraction - 0.375) < 0.001)
    }
}
#endif
