#if os(macOS)
import Foundation
import Testing
import RxAgentCore
import RxAgentClients

@Suite("ACP authentication")
struct ACPAuthenticationTests {
    @Test func methodsAndCredentials() throws {
        let response = try #require(JSONValue(jsonString: #"""
        {"authMethods":[
          {"id":"browser","name":"Use browser"},
          {"id":"browser"},
          {"type":"env_var","id":"api","vars":[
             {"name":"API_KEY","label":"Token"},{"name":"API_KEY"},
             {"name":"INVALID="},{"name":"HOST","secret":false,"optional":true}
          ],"link":"https://example.com"},
          {"type":"env_var","id":"legacy","varName":"API_KEY"},
          {"id":"cli","_meta":{"terminal-auth":{"label":"CLI","command":"provider","args":["login"],"env":{"BROWSER":"1"}}}},
          {"type":"terminal","id":"direct","args":["sign-in"]},
          {"type":"unknown","id":"skip"}
        ]}
        """#))
        let methods = ACPAuthMethod.parse(initializeResult: response)
        #expect(methods.map(\.id) == ["browser", "api", "legacy", "cli", "direct"])
        let kinds = Dictionary(uniqueKeysWithValues: methods.map { ($0.id, $0.kind) })
        #expect(kinds["browser"] == .agent)
        #expect(kinds["api"] == .envVar(vars: [
            .init(name: "API_KEY", label: "Token"),
            .init(name: "HOST", secret: false, optional: true)
        ], link: "https://example.com"))
        #expect(kinds["legacy"] == .envVar(vars: [.init(name: "API_KEY")], link: nil))
        #expect(kinds["cli"] == .terminal(command: "provider", args: ["login"], env: ["BROWSER": "1"]))
        #expect(kinds["direct"] == .terminal(command: nil, args: ["sign-in"], env: [:]))
    }

    @Test func terminalFlowsUsePinnedBinary() async throws {
        let client = ACPClient(
            npx: "opencode-ai@1.4.0", args: ["acp"], env: ["CI": "1", "CLIENT_TEST": "1"],
            displayName: "OpenCode", id: .acp("opencode")
        )
        let options = try await client.authenticationOptions(version: "1.4.0")
        #expect(options.supportsLogout)
        let method = try #require(options.methods.first)
        let login = try await client.terminalLogin(for: method, version: "1.4.0")
        #expect(login.executable == "/usr/bin/env")
        #expect(login.arguments == ["npx", "-y", "opencode-ai@1.4.0", "console", "login"])
        #expect(login.environment["CLIENT_TEST"] == "1")
        #expect(login.environment["CI"] == nil)
        let logout = try await client.signOut(methodID: method.id, version: "1.4.0")
        #expect(logout?.arguments == ["npx", "-y", "opencode-ai@1.4.0", "console", "logout"])
        let cursor = ACPClient(binaryFile: URL(filePath: "/test/cursor-agent"), args: ["acp"])
        let cursorOptions = try await cursor.authenticationOptions()
        let cursorLogin = try await cursor.terminalLogin(for: #require(cursorOptions.methods.first))
        #expect(cursorLogin.executable == "/test/cursor-agent")
        #expect(cursorLogin.arguments == ["login"])
        let cursorLogout = try await cursor.signOut()
        #expect(cursorLogout?.executable == "/test/cursor-agent")
        #expect(cursorLogout?.arguments == ["logout"])
    }

    @Test func handshakeAndLogout() async throws {
        let fixture = Fixture()
        defer { fixture.cleanUp() }
        let client = fixture.client()
        try await client.probeInitialization()
        let options = try await client.authenticationOptions()
        #expect(options.methods == [ACPAuthMethod(id: "oauth", name: "oauth")])
        #expect(options.supportsLogout)
        try await client.authenticate(methodID: "oauth")
        let terminal = try await client.signOut()
        #expect(terminal == nil)
        let rows = try fixture.rows()
        #expect(rows.compactMap { $0["method"]?.stringValue } == [
            "initialize", "initialize", "initialize", "authenticate", "initialize", "logout"
        ])
        #expect(rows[0]["params"]?["clientCapabilities"]?["_meta"]?["terminal-auth"] == .bool(true))
        #expect(rows[3]["params"]?["methodId"] == .string("oauth"))
    }

    @Test func rejectUnsupportedActions() async throws {
        let fixture = Fixture()
        defer { fixture.cleanUp() }
        let client = fixture.client("no-logout")
        await #expect(throws: ACPAuthenticationError.logoutUnsupported) {
            _ = try await client.signOut()
        }
        await #expect(throws: ACPAuthenticationError.methodUnavailable) {
            try await client.authenticate(methodID: "expired")
        }
        #expect(try fixture.rows().compactMap { $0["method"]?.stringValue } == ["initialize", "initialize"])
    }

    @Test func timeoutAndCancellation() async throws {
        let fixture = Fixture()
        defer { fixture.cleanUp() }
        let client = fixture.client("wait")
        await #expect(throws: ACPAuthenticationError.timedOut) {
            try await client.probeInitialization(timeout: .milliseconds(300))
        }
        let task = Task { try await client.probeInitialization(timeout: .seconds(10)) }
        try await Task.sleep(for: .milliseconds(200))
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
    }

    @Test(arguments: ["oauth", "stale"])
    func authenticateOnlyWhenRequired(methodID: String) async throws {
        let fixture = Fixture()
        defer { fixture.cleanUp() }
        var client = fixture.client()
        client.authenticationMethodID = methodID
        let thread = AgentThreadID()
        var failed = false
        for await event in client.send(AgentSendRequest(
            threadID: thread, prompt: "hi", workingDirectory: FileManager.default.temporaryDirectory,
            permissions: DenyAllPermissions()
        )) {
            if case .failed = event { failed = true }
        }
        await client.endSession(thread: thread)
        let rows = try fixture.rows()
        #expect(failed == (methodID == "stale"))
        let methods = rows.compactMap { $0["method"]?.stringValue }
        if methodID == "stale" {
            #expect(methods == ["initialize", "session/new"])
        } else {
            #expect(methods == ["initialize", "session/new", "authenticate", "session/new", "session/prompt"])
        }
    }

    private struct Fixture {
        let log = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)

        func rows() throws -> [JSONValue] {
            try String(contentsOf: log, encoding: .utf8).split(separator: "\n").map {
                try JSONDecoder().decode(JSONValue.self, from: Data($0.utf8))
            }
        }

        func cleanUp() { try? FileManager.default.removeItem(at: log) }

        func client(_ mode: String = "normal") -> ACPClient {
            let script = #"""
            import json, sys, time
            signed_in = False
            for line in sys.stdin:
                req = json.loads(line)
                with open(sys.argv[1], 'a') as out:
                    out.write(line)
                if sys.argv[2] == 'wait':
                    time.sleep(20)
                method = req['method']
                response = {'jsonrpc': '2.0', 'id': req['id'], 'result': {}}
                if method == 'initialize':
                    response['result'] = {'authMethods': [{'id': 'oauth'}]}
                    if sys.argv[2] != 'no-logout':
                        response['result']['agentCapabilities'] = {'auth': {'logout': {}}}
                elif method == 'session/new':
                    if signed_in:
                        response['result'] = {'sessionId': 'test-session'}
                    else:
                        del response['result']
                        response['error'] = {'code': -32000, 'message': 'Authentication required'}
                elif method == 'authenticate':
                    signed_in = req['params']['methodId'] == 'oauth'
                elif method == 'session/prompt':
                    response['result'] = {'stopReason': 'end_turn'}
                print(json.dumps(response), flush=True)
            """#
            return ACPClient(command: "/usr/bin/python3", args: ["-c", script, log.path, mode],
                             displayName: "Fixture", id: .acp("fixture"))
        }
    }
}
#endif
