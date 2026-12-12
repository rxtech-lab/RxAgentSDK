#if os(macOS)
import Foundation
import Testing
@testable import RxAgentClients

@Suite("ACP client profiles")
struct ACPClientStoreTests {
    private let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    private var store: ACPClientStore {
        ACPClientStore(file: root.appending(path: "clients.json"), service: root.lastPathComponent)
    }
    private var fixture: ACPClientProfile {
        ACPClientProfile(installation: ACPInstallation(
            id: "local-agent", name: "Local agent", launch: .custom(command: "/bin/demo", args: ["acp"]),
            environment: ["MODE": "normal"], extraArguments: ["--verbose"], extraEnvironment: ["MODE": "debug"]
        ))
    }

    @Test func roundTripRebuildsTheConfiguredClient() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        #expect(try store.load().isEmpty)
        var profile = fixture
        profile.recordSignIn(method: .init(id: "browser", name: "Browser"), supportsLogout: true)
        try store.save([profile], replacing: [])
        let saved = try store.load()
        #expect(saved == [profile])
        let client = try store.makeClient(for: #require(saved.first))
        #expect(client.id == .acp("local-agent"))
        #expect(client.authenticationMethodID == "browser")
        #expect(client.resolvedLaunch().arguments == ["acp", "--verbose"])
        #expect(client.environmentOverrides["MODE"] == "debug")
        profile.enabled = false
        try store.save([profile], replacing: saved)
        #expect(try store.load().first?.enabled == false)
        try store.save([], replacing: [profile])
        #expect(try store.load().isEmpty)
    }

    @Test func changingMethodsClearsPreviousAuthentication() throws {
        var profile = fixture
        #expect(!profile.hasAccount)
        let key = ACPAuthMethod(id: "key", name: "Key", kind: .envVar(vars: [.init(name: "TOKEN")], link: nil))
        profile.recordSignIn(method: key, supportsLogout: false)
        let original = try #require(profile.credentialID)
        #expect(profile.hasAccount)
        profile.recordSignIn(method: key, supportsLogout: false)
        #expect(profile.credentialID != original)
        profile.recordSignIn(method: .init(id: "cli", name: "CLI", kind: .terminal(
            command: nil, args: ["login"], env: [:]
        )), supportsLogout: true)
        #expect(profile.terminalMethodID == "cli")
        #expect(!profile.hasCredentials)
        #expect(profile.installation.authMethodID == nil)
        profile.recordSignIn(method: .init(id: "oauth", name: "OAuth"), supportsLogout: true)
        #expect(profile.terminalMethodID == nil)
        #expect(profile.installation.authMethodID == "oauth")
        profile.recordSignIn(method: nil, supportsLogout: false)
        #expect(!profile.hasAccount)
        #expect(!profile.supportsLogout)
    }

    @Test func invalidCredentialChangesLeavePreviousProfilesIntact() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let previous = [fixture]
        try store.save(previous, replacing: [])
        var updated = fixture
        updated.recordSignIn(method: .init(id: "key", name: "Key", kind: .envVar(
            vars: [.init(name: "TOKEN")], link: nil
        )), supportsLogout: false)
        #expect(throws: ACPAuthenticationError.methodUnavailable) {
            try store.save([updated], replacing: previous)
        }
        #expect(throws: ACPAuthenticationError.methodUnavailable) {
            try store.save([], replacing: previous, credentials: ["TOKEN": "unused"])
        }
        #expect(try store.load() == previous)
    }

    @Test func damagedFileIsReported() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try Data("[".utf8).write(to: store.file)
        #expect(throws: DecodingError.self) { try store.load() }
    }

    @Test func legacyDefaultAndNamedAccountsStayIndependent() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let installation = try JSONSerialization.jsonObject(with: JSONEncoder().encode(fixture.installation))
        let legacy: [[String: Any]] = [[
            "installation": installation, "enabled": true, "terminalMethodID": "legacy", "supportsLogout": true
        ]]
        try JSONSerialization.data(withJSONObject: legacy).write(to: store.file)
        var profile = try #require(store.load().first)
        #expect(profile.hasDefaultAccount && profile.accounts.isEmpty)
        #expect(profile.terminalMethodID == "legacy")
        let personal = ClientAccount(name: "Personal")
        let work = ClientAccount(name: "Work")
        let unsaved = try store.makeClient(for: profile, account: work)
        #expect(profile.activeAccountID == nil)
        profile.recordSignIn(method: .init(id: "browser", name: "Browser"), supportsLogout: true, account: personal)
        profile.recordSignIn(method: .init(id: "cli", name: "CLI", kind: .terminal(
            command: nil, args: ["login"], env: [:]
        )), supportsLogout: false, account: work)
        try store.save([profile], replacing: store.load())
        profile = try #require(store.load().first)
        #expect(profile.activeAccountID == work.id)
        #expect(profile.terminalMethodID == "cli")
        #expect(!profile.supportsLogout)
        #expect(throws: ACPAuthenticationError.methodUnavailable) { try profile.selectAccount(UUID()) }
        #expect(profile.activeAccountID == work.id)
        let client = try store.makeClient(for: profile)
        #expect(client.sessionScope == unsaved.sessionScope)
        let home = store.accountDirectory(for: work).standardizedFileURL
        let environment = await client.launchEnvironment(extra: ["HOME": "/wrong", "XDG_CONFIG_HOME": "/wrong"])
        #expect(environment["HOME"] == home.path)
        #expect(environment["XDG_CONFIG_HOME"] == home.appending(path: ".config").path)
        #expect(environment["MODE"] == "debug")
        try profile.selectAccount(personal.id)
        let switched = try store.makeClient(for: profile)
        #expect(switched.id == client.id)
        #expect(switched.sessionScope != client.sessionScope)
        #expect(switched.authenticationMethodID == "browser")
        #expect(profile.terminalMethodID == nil)
        #expect(profile.supportsLogout)
        profile.recordSignIn(method: nil, supportsLogout: false, account: work)
        #expect(profile.activeAccountID == personal.id)
        #expect(profile.accounts.map(\.id) == [personal.id])
        profile.recordSignIn(method: nil, supportsLogout: false, account: personal)
        #expect(profile.activeAccountID == nil)
        #expect(profile.terminalMethodID == "legacy")
        #expect(try store.makeClient(for: profile).sessionScope == nil)
        #expect(profile.hasDefaultAccount && profile.supportsLogout)
    }

    @Test func namedCredentialReferencesSurviveSelectionAndRemoval() throws {
        let method = ACPAuthMethod(id: "key", name: "Key", kind: .envVar(vars: [.init(name: "TOKEN")], link: nil))
        var profile = fixture
        profile.recordSignIn(method: method, supportsLogout: false)
        let original = try #require(profile.credentialID)
        let work = ClientAccount(name: "Work")
        profile.recordSignIn(method: method, supportsLogout: false, account: work)
        let key = try #require(profile.credentialID)
        #expect(key != original)
        try profile.selectAccount(nil)
        #expect(profile.credentialID == original)
        profile.recordSignIn(method: nil, supportsLogout: false)
        try profile.selectAccount(work.id)
        #expect(profile.credentialID == key)
        profile.clearAccounts()
        #expect(profile.accounts.isEmpty)
        #expect(!profile.hasAccount)
        #expect(profile.activeAccountID == nil)
    }
}
#endif
