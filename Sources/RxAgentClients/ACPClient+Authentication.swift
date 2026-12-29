#if os(macOS) || os(Linux)
import Foundation
import RxAgentCore
import RxAgentProcess

public enum ACPAuthenticationError: LocalizedError, Equatable {
    case methodUnavailable
    case logoutUnsupported
    case invalidResponse
    case timedOut
    case rejected(String)

    public var errorDescription: String? {
        switch self {
        case .methodUnavailable: "This sign-in method is no longer available."
        case .logoutUnsupported: "This ACP client does not support sign-out."
        case .invalidResponse: "The ACP client returned an invalid initialization response."
        case .timedOut: "The ACP client did not respond in time."
        case .rejected(let message): message
        }
    }
}

public extension ACPClient {
    /// Starts the configured release and verifies its handshake without creating
    /// a chat or requiring the user to sign in.
    func probeInitialization(timeout: Duration = .seconds(90)) async throws {
        try await withAuthenticationConnection(timeout: timeout) { _, _ in () }
    }

    /// Discover sign-in methods on demand. Cursor and OpenCode use their CLI
    /// even when the ACP adapter reports no usable methods.
    func authenticationOptions(
        version: String? = nil,
        timeout: Duration = .seconds(90)
    ) async throws -> ACPAuthenticationOptions {
        if isCursor {
            return ACPAuthenticationOptions(methods: [
                ACPAuthMethod(
                    id: "cursor_login", name: "Cursor Login",
                    description: "Sign in through the Cursor CLI in your browser.",
                    kind: .terminal(command: "cursor-agent", args: ["login"], env: [:])
                )
            ], supportsLogout: true)
        }
        if isOpenCode {
            return ACPAuthenticationOptions(methods: [
                ACPAuthMethod(
                    id: Self.openCodeAccountID, name: "OpenCode Account",
                    description: "Connect your subscription in your browser.",
                    kind: .terminal(command: "opencode", args: ACPAuthenticationCommands.openCodeAccountAuthArguments(version: version), env: [:])
                ),
                ACPAuthMethod(
                    id: "rxcode-opencode-api-key", name: "OpenCode API Key",
                    kind: .envVar(vars: [.init(name: "OPENCODE_API_KEY", label: "API key")], link: "https://opencode.ai/auth")
                ),
                ACPAuthMethod(
                    id: "opencode-login", name: "Other Providers",
                    description: "Choose a provider in the terminal.",
                    kind: .terminal(command: "opencode", args: ["auth", "login"], env: [:])
                )
            ], supportsLogout: true)
        }
        return try await withAuthenticationConnection(timeout: timeout) { _, options in options }
    }

    /// Execute an agent-driven flow. Save the method ID on the configured
    /// client for agents that require another handshake when starting a chat.
    func authenticate(methodID: String, timeout: Duration = .seconds(300)) async throws {
        try await withAuthenticationConnection(timeout: timeout) { connection, options in
            guard options.methods.contains(where: { $0.id == methodID && $0.kind == .agent })
            else { throw ACPAuthenticationError.methodUnavailable }
            _ = try await connection.request("authenticate", params: .object(["methodId": .string(methodID)]))
        }
        await runtime.endAll()
    }

    /// Prepare an interactive command for the host to run after user selection.
    func terminalLogin(for method: ACPAuthMethod, version: String? = nil) async throws -> ACPTerminalCommand {
        guard case let .terminal(command, args, env) = method.kind else {
            throw ACPAuthenticationError.methodUnavailable
        }
        let (executable, arguments) = resolvedLaunch()
        var argv = ACPAuthenticationCommands.terminalLoginCommand(
            executable: executable, launchArgs: arguments, extraArgs: [], command: command, args: args
        )
        if isOpenCode && method.id == Self.openCodeAccountID && args == ["auth", "login", "opencode"] {
            argv = ACPAuthenticationCommands.openCodeAccountAuthCommand(argv: argv, version: version)
        }
        return try await terminalCommand(argv, extraEnvironment: env)
    }

    /// Returns nil on successful RPC logout. For CLI accounts, run the returned
    /// command and wait for its success before clearing the host's sign-in state.
    /// Environment credentials are managed separately by their owner.
    func signOut(
        methodID: String? = nil,
        version: String? = nil,
        timeout: Duration = .seconds(90)
    ) async throws -> ACPTerminalCommand? {
        let (executable, arguments) = resolvedLaunch()
        if isCursor {
            let argv = ACPAuthenticationCommands.terminalLoginCommand(
                executable: executable, launchArgs: arguments, extraArgs: [],
                command: "cursor-agent", args: ["logout"]
            )
            return try await terminalCommand(argv)
        }
        if isOpenCode {
            var argv = ACPAuthenticationCommands.openCodeLogoutCommand(executable: executable, launchArgs: arguments)
            if methodID == Self.openCodeAccountID {
                argv = ACPAuthenticationCommands.terminalLoginCommand(
                    executable: executable, launchArgs: arguments, extraArgs: [], command: "opencode",
                    args: ACPAuthenticationCommands.openCodeAccountAuthArguments(version: version, action: "logout")
                )
                argv = ACPAuthenticationCommands.openCodeAccountAuthCommand(argv: argv, version: version, action: "logout")
            }
            return try await terminalCommand(argv)
        }
        try await withAuthenticationConnection(timeout: timeout) { connection, options in
            guard options.supportsLogout else { throw ACPAuthenticationError.logoutUnsupported }
            _ = try await connection.request("logout", params: .object([:]))
        }
        await runtime.endAll()
        return nil
    }

    /// Retire cached ACP sessions after changing credentials outside the agent
    /// (e.g. when a terminal flow completes).
    func endAllSessions() async {
        await runtime.endAll()
    }
}

private extension ACPClient {
    static let openCodeAccountID = "rxcode-opencode-account"

    var commandName: String? {
        switch launch {
        case .binary(let path, _), .custom(let path, _): URL(fileURLWithPath: path).lastPathComponent
        case .npx, .uvx: nil
        }
    }

    var isCursor: Bool { id == .acp("cursor") || commandName == "cursor-agent" }
    var isOpenCode: Bool { id == .acp("opencode") || commandName == "opencode" }

    func terminalCommand(_ argv: [String], extraEnvironment: [String: String] = [:]) async throws -> ACPTerminalCommand {
        guard let executable = argv.first, !executable.isEmpty else { throw ACPAuthenticationError.methodUnavailable }
        let environment = await launchEnvironment(extra: extraEnvironment)
        // Commands without an absolute path must resolve against the CLI's PATH,
        // including package manager directories missing in GUI applications.
        return ACPTerminalCommand(
            executable: executable.hasPrefix("/") ? executable : "/usr/bin/env",
            arguments: executable.hasPrefix("/") ? Array(argv.dropFirst()) : argv,
            environment: ACPAuthenticationCommands.interactiveAuthEnvironment(environment)
        )
    }

    /// A fresh peer cannot disrupt an active chat. This peer never accepts file
    /// or terminal callbacks, and is torn down on success, failure or timeout.
    func withAuthenticationConnection<T: Sendable>(
        timeout: Duration,
        operation: @escaping @Sendable (JSONRPCConnection, ACPAuthenticationOptions) async throws -> T
    ) async throws -> T {
        let (executable, arguments) = resolvedLaunch()
        let environment = await launchEnvironment()
        try Task.checkCancellation()
        let process = try ManagedProcess.launch(
            executable: executable, arguments: arguments, environment: environment,
            workingDirectory: sessionScope ?? NSHomeDirectory()
        )
        let connection = JSONRPCConnection(process: process)
        await connection.start()
        do {
            let value = try await withThrowingTaskGroup(of: T.self) { group in
                group.addTask {
                    let result = try await connection.request("initialize", params: .object([
                        "protocolVersion": .number(1),
                        "clientCapabilities": .object([
                            "_meta": .object(["terminal-auth": .bool(true)]),
                            "terminal": .bool(false)
                        ])
                    ]))
                    guard result.objectValue != nil else { throw ACPAuthenticationError.invalidResponse }
                    return try await operation(connection, ACPAuthenticationOptions(
                        methods: ACPAuthMethod.parse(initializeResult: result),
                        supportsLogout: ACPAuthMethod.supportsLogout(initializeResult: result)
                    ))
                }
                group.addTask {
                    try await Task.sleep(for: timeout)
                    throw ACPAuthenticationError.timedOut
                }
                defer { group.cancelAll() }
                guard let response = try await group.next() else { throw CancellationError() }
                return response
            }
            await connection.close()
            await process.terminate()
            return value
        } catch {
            await connection.close()
            await process.terminate()
            if let rpc = error as? JSONRPCConnection.JSONRPCError {
                throw ACPAuthenticationError.rejected(rpc.message)
            }
            throw error
        }
    }
}
#endif
