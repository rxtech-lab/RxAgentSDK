#if os(macOS) || os(Linux)
import Foundation
import RxAgentCore
import RxAgentProcess

/// Discovery and account operations for the native Claude Code and Codex CLIs.
/// Explicit paths are useful when managing a particular installation. Otherwise
/// discovery and chat search PATH, preferring the managed copy on macOS.
public struct NativeAgentRuntime: Sendable {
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

    public struct Installation: Sendable, Equatable {
        public let executablePath: String
        public let version: String?
        public let isManaged: Bool

        public init(executablePath: String, version: String?, isManaged: Bool) {
            self.executablePath = executablePath
            self.version = version
            self.isManaged = isManaged
        }
    }

    public enum AuthError: LocalizedError, Equatable {
        case notInstalled
        case terminalRequired
        case failed(String)
        case timedOut

        public var errorDescription: String? {
            switch self {
            case .notInstalled: "The selected CLI is not installed."
            case .terminalRequired: "Complete Claude Code sign-in in an interactive terminal."
            case .failed(let reason): reason
            case .timedOut: "The CLI did not respond in time."
            }
        }
    }

    public let runtime: Runtime
    private let binaryPath: String?
    private let accountDirectory: URL?

    public init(_ runtime: Runtime, binaryPath: String? = nil, accountDirectory: URL? = nil) {
        self.runtime = runtime
        self.binaryPath = binaryPath
        self.accountDirectory = accountDirectory
    }

    /// Use this same environment for interactive fallback commands. A nil
    /// directory preserves the CLI's normal login and environment.
    public func environment(overrides: [String: String] = [:]) async throws -> [String: String] {
        var result = await ShellEnvironment.shared.environment(overrides: overrides)
        guard let directory = accountDirectory?.standardizedFileURL else { return result }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        // Environment credentials can take precedence over the selected login.
        switch runtime {
        case .codex:
            result["CODEX_HOME"] = directory.path
            for key in ["OPENAI_API_KEY", "CODEX_API_KEY", "OPENAI_BASE_URL", "CODEX_ACCESS_TOKEN",
                        "OPENAI_ORG_ID", "OPENAI_PROJECT_ID"] {
                result.removeValue(forKey: key)
            }
        case .claude:
            result["CLAUDE_CONFIG_DIR"] = directory.path
            for key in ["ANTHROPIC_API_KEY", "ANTHROPIC_AUTH_TOKEN", "ANTHROPIC_BASE_URL",
                        "CLAUDE_CODE_OAUTH_TOKEN", "CLAUDE_CODE_OAUTH_TOKEN_FILE_DESCRIPTOR",
                        "CLAUDE_CODE_USE_BEDROCK", "CLAUDE_CODE_USE_VERTEX", "CLAUDE_CODE_USE_FOUNDRY",
                        "CLAUDE_CODE_USE_MANTLE", "ANTHROPIC_CUSTOM_HEADERS"] {
                result.removeValue(forKey: key)
            }
        }
        return result
    }

    func executablePath() async -> String? {
        let files = FileManager.default
        if let binaryPath { return files.isExecutableFile(atPath: binaryPath) ? binaryPath : nil }
        if let managed = managedPath, files.isExecutableFile(atPath: managed) { return managed }
        guard let path = await ShellEnvironment.shared.findBinary(named: runtime.rawValue),
              files.isExecutableFile(atPath: path) else { return nil }
        return path
    }

    private var managedPath: String? {
        #if os(macOS)
        AgentRuntimeInstaller.executablePath(for: runtime)
        #else
        nil
        #endif
    }

    public func discover() async -> Installation? {
        guard let executable = await executablePath() else { return nil }
        let output = try? await command(executable, ["--version"])
        return Installation(
            executablePath: executable, version: AgentRuntimeVersion.parse(output),
            isManaged: executable == managedPath
        )
    }

    /// Non-secret account continuity metadata reported by the native CLI.
    public struct AccountIdentity: Sendable, Equatable {
        public let isSignedIn: Bool
        public let identifier: String?
        public let email: String?

        public init(isSignedIn: Bool, identifier: String? = nil, email: String? = nil) {
            self.isSignedIn = isSignedIn
            self.identifier = identifier
            self.email = email
        }
    }

    /// Codex reports its login status through its exit code. Claude prints JSON.
    public func isSignedIn() async -> Bool {
        await accountIdentity().isSignedIn
    }

    /// Reads non-secret account identity metadata without exposing credentials.
    public func accountIdentity() async -> AccountIdentity {
        guard let binary = await executablePath() else { return AccountIdentity(isSignedIn: false) }
        switch runtime {
        case .codex:
            guard let output = try? await command(binary, ["login", "status"]) else {
                return AccountIdentity(isSignedIn: false)
            }
            let email = Self.extractEmail(from: output)
            return AccountIdentity(isSignedIn: true, identifier: email, email: email)
        case .claude:
            guard let output = try? await command(binary, ["auth", "status"]),
                  let json = JSONValue(jsonString: output) else {
                return AccountIdentity(isSignedIn: false)
            }
            let loggedIn = json["loggedIn"]?.boolValue == true
            guard loggedIn else { return AccountIdentity(isSignedIn: false) }
            let email = json["email"]?.stringValue ?? json["account"]?["email"]?.stringValue
            let accountID = json["accountUuid"]?.stringValue
                ?? json["userId"]?.stringValue
                ?? json["orgId"]?.stringValue
                ?? email
            return AccountIdentity(isSignedIn: true, identifier: accountID, email: email)
        }
    }

    private static func extractEmail(from text: String) -> String? {
        let pattern = #"[A-Za-z0-9._%+\-]+@[A-Za-z0-9.\-]+\.[A-Za-z]{2,}"#
        guard let range = text.range(of: pattern, options: .regularExpression) else { return nil }
        return String(text[range]).lowercased()
    }

    /// Codex needs a browser while its app server listens for a callback.
    /// Claude opens its browser itself. If it requests keyboard input, catch
    /// AuthError.terminalRequired and run "claude auth login" in a terminal.
    public func signIn(openURL: @escaping @Sendable (URL) async -> Bool) async throws {
        guard let binary = await executablePath() else { throw AuthError.notInstalled }
        switch runtime {
        case .codex:
            try await codexAccount(binary, openURL: openURL)
        case .claude:
            _ = try await command(binary, ["auth", "login"], timeout: .seconds(90), interactiveLogin: true)
        }
    }

    public func signOut() async throws {
        guard let binary = await executablePath() else { throw AuthError.notInstalled }
        switch runtime {
        case .codex:
            try await codexAccount(binary, openURL: nil)
        case .claude:
            _ = try await command(binary, ["auth", "logout"])
        }
    }

    /// Prompts may not end in a newline. Watch partial chunks and include
    /// stderr during interactive login without exposing its content to the UI.
    func command(
        _ executable: String, _ arguments: [String],
        timeout: Duration = .seconds(15), interactiveLogin: Bool = false
    ) async throws -> String {
        let environment = try await self.environment()
        let process = Process()
        process.executableURL = URL(filePath: executable)
        process.arguments = arguments
        process.environment = environment
        process.standardInput = FileHandle.nullDevice
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = interactiveLogin ? pipe : FileHandle.nullDevice

        enum Event: Sendable {
            case bytes(Data)
            case end
            case exit(Int32)
            case timeout
        }
        let (events, continuation) = AsyncStream<Event>.makeStream()
        pipe.fileHandleForReading.readabilityHandler = { handle in
            let bytes = handle.availableData
            if bytes.isEmpty {
                handle.readabilityHandler = nil
                continuation.yield(.end)
            } else {
                continuation.yield(.bytes(bytes))
            }
        }
        process.terminationHandler = { continuation.yield(.exit($0.terminationStatus)) }
        defer {
            continuation.finish()
            pipe.fileHandleForReading.readabilityHandler = nil
            if process.isRunning { process.terminate() }
        }
        try Task.checkCancellation()
        try process.run()
        try? pipe.fileHandleForWriting.close()
        let deadline = Task {
            try await Task.sleep(for: timeout)
            continuation.yield(.timeout)
        }
        defer { deadline.cancel() }

        var received = Data()
        var eof = false
        var status: Int32?
        for await event in events {
            try Task.checkCancellation()
            switch event {
            case .bytes(let bytes):
                received.append(bytes)
                if received.count > 65_536 { received = received.suffix(65_536) }
                if interactiveLogin {
                    let text = String(decoding: received.suffix(4096), as: UTF8.self).lowercased()
                    let needsCode = (text.contains("code") || text.contains("token")) &&
                        (text.contains("paste") || text.contains("enter") || text.contains("type"))
                    if needsCode || text.contains("press enter") || text.contains("press return") ||
                        text.contains("use arrow keys") {
                        throw AuthError.terminalRequired
                    }
                }
            case .end:
                eof = true
            case .exit(let code):
                status = code
            case .timeout:
                throw interactiveLogin ? AuthError.terminalRequired : AuthError.timedOut
            }
            if let status, eof {
                guard status == 0 else {
                    if interactiveLogin { throw AuthError.terminalRequired }
                    throw AuthError.failed("\(runtime.rawValue) exited with status \(status).")
                }
                return String(decoding: received, as: UTF8.self)
            }
        }
        throw CancellationError()
    }

    private func codexAccount(
        _ executable: String, openURL: (@Sendable (URL) async -> Bool)?
    ) async throws {
        var environment = try await self.environment()
        CodexClient.bypassProxyForLoopback(&environment)
        try Task.checkCancellation()
        let process = try ManagedProcess.launch(
            executable: executable, arguments: CodexClient().launchArguments(), environment: environment,
            workingDirectory: FileManager.default.homeDirectoryForCurrentUser.path
        )
        let connection = JSONRPCConnection(process: process)
        let (completions, continuation) = AsyncStream<JSONValue>.makeStream()
        await connection.start(onNotification: { method, params in
            if method == "account/login/completed" { continuation.yield(params) }
        })
        let monitor = Task {
            _ = await process.waitForExit()
            continuation.finish()
        }
        defer { monitor.cancel() }
        do {
            try await withThrowingTaskGroup(of: Void.self) { group in
                group.addTask {
                    try await Self.performAccountRequest(connection, completions: completions, openURL: openURL)
                }
                group.addTask {
                    try await Task.sleep(for: openURL == nil ? .seconds(30) : .seconds(300))
                    throw AuthError.timedOut
                }
                defer { group.cancelAll() }
                try await group.next()
            }
        } catch {
            await connection.close()
            await process.terminate()
            if let rpcError = error as? JSONRPCConnection.JSONRPCError {
                throw AuthError.failed(rpcError.message)
            }
            throw error
        }
        await connection.close()
        await process.terminate()
    }

    private static func performAccountRequest(
        _ connection: JSONRPCConnection, completions: AsyncStream<JSONValue>,
        openURL: (@Sendable (URL) async -> Bool)?
    ) async throws {
        try await connection.request("initialize", params: .object([
            "clientInfo": .object([
                "name": .string("RxAgentSDK"), "title": .string("RxAgentSDK"), "version": .string("1.0.0"),
            ]),
            "capabilities": .object([:]),
        ]))
        try await connection.notify("initialized", params: .object([:]))
        guard let openURL else {
            try await connection.request("account/logout", params: .null)
            return
        }
        let result = try await connection.request("account/login/start", params: .object([
            "type": .string("chatgpt"), "useHostedLoginSuccessPage": .bool(true), "appBrand": .string("codex"),
        ]))
        guard let loginID = result["loginId"]?.stringValue, !loginID.isEmpty,
              let address = result["authUrl"]?.stringValue, let url = URL(string: address),
              let scheme = url.scheme?.lowercased(), ["https", "http"].contains(scheme), url.host != nil
        else { throw AuthError.failed("Codex did not return a valid sign-in URL.") }
        guard await openURL(url) else { throw AuthError.failed("Could not open the Codex sign-in page.") }
        for await completion in completions where completion["loginId"]?.stringValue == loginID {
            if completion["success"]?.boolValue == true { return }
            throw AuthError.failed(completion["error"]?.stringValue ?? "Codex sign-in was cancelled.")
        }
        try Task.checkCancellation()
        throw AuthError.failed("Codex closed before sign-in completed.")
    }
}
#endif
