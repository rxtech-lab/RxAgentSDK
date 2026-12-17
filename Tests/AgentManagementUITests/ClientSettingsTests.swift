#if os(macOS)
import AppKit
import RxAgentClients
import SwiftUI
import Testing
@testable import AgentManagementUI

@Suite("Client settings")
@MainActor
struct ClientSettingsTests {
    private func model() -> AgentClientManager {
        let store = ACPClientStore(file: URL.temporaryDirectory.appending(path: UUID().uuidString + "/clients.json"))
        let model = AgentClientManager(store: store)
        model.loaded = true
        model.native = [
            .claude: .init(executablePath: "/usr/local/bin/claude", version: "2.1.42", isManaged: false),
            .codex: .init(executablePath: "/usr/local/bin/codex", version: "0.99.0", isManaged: true),
        ]
        model.antigravity = .init(kind: .officialCLI, executablePath: "/usr/local/bin/agy",
                                  arguments: ["acp"], version: "1.5.29", source: .path)
        model.latest = ["codex": "0.100.0"]
        model.signedIn = ["claude", "codex"]
        model.catalog = [
            .init(id: "gemini", name: "Gemini CLI", version: "0.26.0", description: "Google’s command-line coding assistant.",
                  distribution: .init(npx: .init(package: "@google/gemini-cli"))),
            .init(id: "opencode", name: "OpenCode", version: "1.2.0",
                  distribution: .init(npx: .init(package: "opencode-ai"))),
            .init(id: "qwen", name: "Qwen Code", version: "0.8.3", description: "Work with Qwen models from the terminal.",
                  distribution: .init(npx: .init(package: "@qwen-code/qwen-code"))),
            .init(id: "other", name: "Unsupported", version: "1.0.0")
        ]
        model.profiles = [
            .init(installation: .init(registryID: "opencode", version: "1.2.0", name: "OpenCode",
                                      launch: .npx(package: "opencode-ai@1.2.0", args: ["acp"]))),
            .init(installation: .init(name: "Local Assistant", launch: .custom(command: "/tmp/acp", args: [])), enabled: false)
        ]
        return model
    }

    @Test func catalogueAndActionsRespectInstallState() throws {
        let model = model()
        #expect(model.available.map(\.name) == ["Gemini CLI", "Qwen Code"])
        #expect(model.runtimes.compactMap(\.update) == ["0.100.0"])
        #expect(!model.runtimes[0].removable)
        #expect(model.runtimes[0].canSignOut)
        #expect(!model.runtimes[2].canSignOut)
        #expect(model.installed[0].canInstall)
        #expect(!model.installed[1].canInstall)
        #expect(try model.configuredACPClients().map(\.displayName) == ["Google Antigravity", "OpenCode"])
    }

    @Test func cancelledLoginProbePreservesLastKnownAccount() async throws {
        let manager = model()
        let directory = manager.store.file.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let binary = directory.appending(path: "codex")
        let marker = directory.appending(path: "codex.started")
        try """
        #!/bin/sh
        case "$*" in
          --version) echo 'codex-cli 0.100.0' ;;
          'login status')
            if [ -f "$0.started" ]; then exit 1; fi
            : > "$0.started"
            exec /bin/sleep 10 ;;
          *) exit 2 ;;
        esac
        """.write(to: binary, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: binary.path)

        let previous = manager.nativeInstallation(for: .codex)
        manager.accountIdentities["codex"] = "work@example.com"
        let probe = Task { await manager.discover(.codex, binaryPath: binary.path) }
        defer { probe.cancel() }
        let deadline = ContinuousClock.now + .seconds(5)
        while !FileManager.default.fileExists(atPath: marker.path), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(FileManager.default.fileExists(atPath: marker.path))
        probe.cancel()
        await probe.value
        #expect(manager.nativeInstallation(for: .codex) == previous)
        #expect(manager.readiness(for: .codex).state == .ready)
        #expect(manager.activeAccountIdentity(for: .codex) == "work@example.com")

        // A completed negative result must still invalidate the previous login.
        await manager.discover(.codex, binaryPath: binary.path)
        #expect(manager.readiness(for: .codex).state == .authRequired)
        #expect(manager.activeAccountIdentity(for: .codex) == nil)
    }

    @Test func signInRequiresNoDefaultLoginAndNoSavedAccount() {
        let manager = model()
        #expect(!manager.shouldOfferSignIn(for: manager.runtimes[1]))
        manager.signedIn.remove("codex")
        #expect(manager.shouldOfferSignIn(for: manager.runtimes[1]))
        let work = ClientAccount(name: "Work")
        manager.nativeAccounts["codex"] = NativeAccounts(accounts: [work])
        #expect(!manager.shouldOfferSignIn(for: manager.runtimes[1]))
        manager.nativeAccounts["codex"]?.activeID = work.id
        manager.expiredAccounts.insert(work.id)
        #expect(!manager.shouldOfferSignIn(for: manager.runtimes[1]))
        #expect(manager.shouldOfferSignIn(for: manager.runtimes[2]))
        manager.signedIn.insert("agy")
        #expect(!manager.shouldOfferSignIn(for: manager.runtimes[2]))
        #expect(manager.shouldOfferSignIn(for: manager.installed[0]))
    }

    @Test func completedInstallAndRemovalPersistAcrossManagers() async throws {
        let model = model()
        defer { try? FileManager.default.removeItem(at: model.store.file.deletingLastPathComponent()) }
        let custom = model.profiles[1]
        model.profiles = []
        try model.save(custom)
        let reopened = AgentClientManager(store: model.store)
        #expect(reopened.profiles == [custom])
        try await reopened.remove(try #require(reopened.installed.first))
        #expect(try model.store.load().isEmpty)
    }

    @Test func accountSwitchSurvivesRelaunchAndTargetsOnlyItsClient() throws {
        let manager = model()
        defer { try? FileManager.default.removeItem(at: manager.store.file.deletingLastPathComponent()) }
        let codex = manager.runtimes[1]
        let work = ClientAccount(name: "Work")
        let personal = ClientAccount(name: "Personal")
        try manager.recordNativeLogin(work, for: codex, signingOut: false)
        try manager.recordNativeLogin(personal, for: codex, signingOut: false)
        #expect(!manager.accountNameAvailable(" work ", for: codex))
        #expect(!manager.accountNameAvailable("Default", for: codex))
        #expect(!manager.accountNameAvailable("  ", for: codex))
        #expect(manager.accountNameAvailable("Work", for: manager.runtimes[0]))
        #expect(manager.activeAccount(for: .codex) == personal)
        let initial = manager.revision
        try manager.selectAccount(work.id, for: .codex)
        #expect(manager.revision == initial + 1)
        #expect(throws: ClientError.self) { try manager.selectAccount(personal.id, for: .claudeCode) }
        #expect(throws: ClientError.self) { try manager.selectAccount(personal.id, for: .antigravity) }
        let restored = AgentClientManager(store: manager.store)
        #expect(restored.accounts(for: .codex) == [work, personal])
        #expect(restored.activeAccount(for: .codex) == work)
        let clients = try restored.configuredClients()
        #expect(clients.first { $0.id == .codex }?.sessionScope == manager.store.accountDirectory(for: work).standardizedFileURL.path)
        #expect(clients.first { $0.id == .claudeCode }?.sessionScope == nil)
        try restored.recordNativeLogin(personal, for: codex, signingOut: true)
        #expect(restored.activeAccount(for: .codex) == work)
        try restored.selectAccount(nil, for: .codex)
        #expect(try restored.configuredClients().first { $0.id == .codex }?.sessionScope == nil)
        #expect(AgentClientManager(store: manager.store).accounts(for: .codex) == [work])
    }

    @Test func namedACPAccountsReachChatAndPreserveTheOriginalLogin() throws {
        let manager = model()
        defer { try? FileManager.default.removeItem(at: manager.store.file.deletingLastPathComponent()) }
        var profile = manager.profiles[0]
        let work = ClientAccount(name: "Work")
        profile.recordSignIn(method: .init(id: "original", name: "Original"), supportsLogout: false)
        profile.recordSignIn(method: .init(id: "oauth", name: "Browser"), supportsLogout: true, account: work)
        try manager.save(profile)
        let id = manager.installed[0].clientID
        #expect(try manager.configuredACPClients().last?.sessionScope == manager.store.accountDirectory(for: work).standardizedFileURL.path)
        #expect(try manager.accountRow(manager.installed[0], account: work).canSignOut)
        #expect(try !manager.accountRow(manager.installed[0], account: nil).canSignOut)
        try manager.selectAccount(nil, for: id)
        #expect(try manager.configuredACPClients().last?.authenticationMethodID == "original")
        let restored = AgentClientManager(store: manager.store)
        try restored.selectAccount(work.id, for: id)
        #expect(try restored.configuredACPClients().first?.authenticationMethodID == "oauth")
    }

    @Test func transferDisplaysNumericProgressAndSpeed() {
        let transfer = ClientTransfer(AgentRuntimeInstaller.Progress(
            phase: .downloading, downloadedBytes: 42_000_000, expectedBytes: 100_000_000, bytesPerSecond: 10_000_000
        ))
        #expect(transfer.fraction == 0.42)
        #expect(transfer.details.contains("/s"))
    }

    @Test func readinessAndStrictClientLookupNeverFallbackToAnotherACPClient() throws {
        let manager = model()
        #expect(manager.readiness(for: .claudeCode).state == .ready)
        #expect(manager.readiness(for: .codex).updateVersion == "0.100.0")
        #expect(manager.readiness(for: .antigravity).state == .authRequired)
        #expect(manager.readiness(for: .acp("opencode")).state == .ready)
        #expect(manager.readiness(for: .acp("missing-client")).state == .notInstalled)
        #expect(try manager.client(for: .acp("opencode"))?.displayName == "OpenCode")
        #expect(try manager.client(for: .acp("missing-client")) == nil)
        let disabledID = manager.installed[1].clientID
        #expect(manager.readiness(for: disabledID).state == .disabled)
        #expect(try manager.client(for: disabledID) == nil)
    }

    /// Opt into AppKit captures with RXAGENT_SCREENSHOT_DIR. Every screen runs
    /// against an isolated in-memory catalog without invoking installed CLIs.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["RXAGENT_SCREENSHOT_DIR"] != nil))
    func captureSettings() async throws {
        let directory = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["RXAGENT_SCREENSHOT_DIR"]))
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let manager = model()
        let work = ClientAccount(name: "Work")
        let personal = ClientAccount(name: "Personal")
        manager.nativeAccounts["codex"] = NativeAccounts(accounts: [personal, work], activeID: work.id)
        let codex = manager.runtimes[1]
        let agy = manager.runtimes[2]
        let openCode = manager.installed[0]
        let profile = try #require(openCode.profile)
        let options = try await profile.installation.makeClient().authenticationOptions(version: openCode.version)
        let apiFirst = ACPAuthenticationOptions(
            methods: options.methods.sorted { $0.id == "rxcode-opencode-api-key" && $1.id != $0.id },
            supportsLogout: options.supportsLogout
        )
        try await capture(directory, "clients", 740, 588,
            AgentClientSettingsView(manager: manager, refreshOnAppear: false))
        try await capture(directory, "accounts", 550, 448,
            ClientAccountsSheet(manager: manager, row: codex))
        try await capture(directory, "add-account", 520, 410,
            ClientAccountSheet(manager: manager, row: codex, signingOut: false, adding: true) { _ in })
        try await capture(directory, "update", 520, 364,
            ClientInstallSheet(manager: manager, row: codex, updating: true) { _ in })
        try await capture(directory, "sign-in", 520, 448,
            ClientAccountSheet(manager: manager, row: openCode, signingOut: false, options: apiFirst) { _ in })
        try await capture(directory, "sign-out", 520, 410,
            ClientAccountSheet(manager: manager, row: codex, signingOut: true, account: work) { _ in })
        try await capture(directory, "antigravity", 520, 410,
            ClientAccountSheet(manager: manager, row: agy, signingOut: false) { _ in })
        try await capture(directory, "custom", 520, 462, ClientEditorSheet(manager: manager, profile: nil) { _ in })
        let activity = ClientActivity()
        activity.run("Downloading…") { try await Task.sleep(for: .seconds(30)) }
        defer { activity.task?.cancel() }
        activity.transfer = ClientTransfer(AgentRuntimeInstaller.Progress(
            phase: .downloading, downloadedBytes: 72_000_000, expectedBytes: 120_000_000, bytesPerSecond: 8_000_000
        ))
        try await capture(directory, "progress", 520, 364,
            ClientInstallSheet(manager: manager, row: codex, updating: true) { _ in }.clientActivity(activity))
        manager.native = [:]
        manager.antigravity = nil
        try await capture(directory, "catalog", 740, 588,
            AgentClientSettingsView(manager: manager, showCatalog: true, refreshOnAppear: false))
        try await capture(directory, "install", 520, 364, ClientInstallSheet(
            manager: manager, row: manager.available[0], updating: false, versions: ["0.26.0", "0.25.0"]
        ) { _ in })
    }

    private func capture(_ directory: URL, _ name: String, _ width: CGFloat, _ height: CGFloat,
                         _ content: some View) async throws {
        _ = NSApplication.shared
        let size = NSSize(width: width, height: height)
        let view = NSHostingView(rootView: content.frame(width: width, height: height)
            .background(Color(nsColor: .windowBackgroundColor)).environment(\.colorScheme, .light))
        let window = NSWindow(contentRect: NSRect(origin: .init(x: 100, y: 100), size: size),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: .aqua)
        window.isReleasedWhenClosed = false
        window.contentView = view
        window.orderFrontRegardless()
        defer { window.close() }
        try await Task.sleep(for: .milliseconds(250))
        view.layoutSubtreeIfNeeded()
        #expect(view.bounds.size == size)
        let bitmap = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: bitmap)
        let data = try #require(bitmap.representation(using: .png, properties: [:]))
        try data.write(to: directory.appending(path: name + ".png"))
    }
}
#endif
