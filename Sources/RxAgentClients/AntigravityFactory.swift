#if os(macOS) || os(Linux)
import Foundation
import RxAgentCore

/// Registry adapter for Google Antigravity driven through ACP.
///
/// Defaults to Google's official `agy acp` CLI, while allowing executable and
/// argument overrides (either at factory initialization or per configuration
/// via `extraBody["executablePath"]` / `extraBody["arguments"]`) so existing
/// catalog installations (`antigravity-acp` / `agy_acp_server.par`) remain
/// runnable through the same adapter.
public struct AntigravityFactory: AgentClientFactory {
    public let descriptor: AgentClientDescriptor

    public let command: String
    public let arguments: [String]
    public let environment: [String: String]
    public let readTextFileCapability: Bool
    public let writeTextFileCapability: Bool
    private let capabilities: AgentCapabilities

    public init(
        command: String = "agy",
        arguments: [String] = ["acp"],
        environment: [String: String] = [:],
        readTextFileCapability: Bool = false,
        writeTextFileCapability: Bool = false,
        capabilities: AgentCapabilities = .antigravityDefaults
    ) {
        self.command = command
        self.arguments = arguments
        self.environment = environment
        self.readTextFileCapability = readTextFileCapability
        self.writeTextFileCapability = writeTextFileCapability
        self.capabilities = capabilities
        self.descriptor = AgentClientDescriptor(
            id: .antigravity,
            displayName: "Google Antigravity",
            provider: .acp,
            capabilities: capabilities
        )
    }

    public func makeClient(configuration: AgentClientConfiguration) throws -> any AgentClient {
        guard configuration.clientID == descriptor.id else {
            throw AgentClientRegistryError.configurationMismatch(
                expected: descriptor.id,
                actual: configuration.clientID
            )
        }

        let resolvedCommand = configuration.extraBody["executablePath"]?.stringValue
            .flatMap { $0.isEmpty ? nil : $0 } ?? command
        let resolvedArguments: [String]
        if let overrideArgs = configuration.extraBody["arguments"]?.arrayValue {
            resolvedArguments = overrideArgs.compactMap(\.stringValue)
        } else {
            resolvedArguments = arguments
        }

        var mergedEnv = environment
        if let envOverrides = configuration.extraBody["environment"]?.objectValue {
            for (key, value) in envOverrides {
                if let str = value.stringValue {
                    mergedEnv[key] = str
                }
            }
        }

        let readFile = configuration.extraBody["readTextFile"]?.boolValue ?? readTextFileCapability
        let writeFile = configuration.extraBody["writeTextFile"]?.boolValue ?? writeTextFileCapability

        return ACPClient(
            command: resolvedCommand,
            args: resolvedArguments,
            env: mergedEnv,
            displayName: descriptor.displayName,
            id: descriptor.id,
            capabilities: capabilities,
            readTextFileCapability: readFile,
            writeTextFileCapability: writeFile
        )
    }
}
#endif
