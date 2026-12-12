#if os(macOS)
import Foundation
import RxAgentCore

/// A release published in the Agent Client Protocol registry.
public struct ACPRegistryEntry: Codable, Hashable, Identifiable, Sendable {
    public struct Package: Codable, Hashable, Sendable {
        public var package: String
        public var args: [String]?
        public var env: [String: String]?

        public init(package: String, args: [String]? = nil, env: [String: String]? = nil) {
            self.package = package
            self.args = args
            self.env = env
        }
    }

    public struct Binary: Codable, Hashable, Sendable {
        public var archive: String
        public var cmd: String
        public var args: [String]?
        public var env: [String: String]?

        public init(archive: String, cmd: String, args: [String]? = nil, env: [String: String]? = nil) {
            self.archive = archive
            self.cmd = cmd
            self.args = args
            self.env = env
        }
    }

    public struct Distribution: Codable, Hashable, Sendable {
        public var npx: Package?
        public var uvx: Package?
        public var binary: [String: Binary]?

        public init(npx: Package? = nil, uvx: Package? = nil, binary: [String: Binary]? = nil) {
            self.npx = npx
            self.uvx = uvx
            self.binary = binary
        }
    }

    public var id: String
    public var name: String
    public var version: String
    public var description: String
    public var icon: String?
    public var distribution: Distribution

    public init(
        id: String, name: String, version: String, description: String = "",
        icon: String? = nil, distribution: Distribution = .init()
    ) {
        self.id = id
        self.name = name
        self.version = version
        self.description = description
        self.icon = icon
        self.distribution = distribution
    }

    #if arch(arm64)
    public static let platform = "darwin-aarch64"
    #else
    public static let platform = "darwin-x86_64"
    #endif

    public var distributionName: String? {
        if distribution.binary?[Self.platform] != nil { return "Binary" }
        switch packageSource {
        case .npm: return "npx"
        case .pypi: return "uvx"
        case nil: return nil
        }
    }

    public var isCompatible: Bool { distributionName != nil }

    /// Pinned registry releases can already carry a package version. Replace it
    /// with the requested release, preserving npm scopes and rejecting options.
    var packageSource: AgentVersionCatalog.Source? {
        if let npm = distribution.npx?.package {
            let name = npm.dropFirst().lastIndex(of: "@").map { String(npm[..<$0]) } ?? npm
            if name.range(of: #"\A(?:@[A-Za-z0-9_][A-Za-z0-9._-]*/)?[A-Za-z0-9][A-Za-z0-9._-]*\z"#,
                          options: .regularExpression) != nil {
                return .npm(name)
            }
        }
        if let python = distribution.uvx?.package {
            let name = python.prefix { $0 != "@" && $0 != "=" }
            if name.range(of: #"\A[A-Za-z0-9][A-Za-z0-9._-]*\z"#, options: .regularExpression) != nil {
                return .pypi(String(name))
            }
        }
        return nil
    }
}

/// Persist this record after an installation succeeds. Hosts that use
/// credentials should keep them in a secure store and merge them at launch.
public struct ACPInstallation: Codable, Hashable, Identifiable, Sendable {
    public var id: String
    public var registryID: String?
    public var version: String?
    public var name: String
    public var launch: ACPClient.Launch
    public var environment: [String: String]
    public var extraArguments: [String]
    public var extraEnvironment: [String: String]
    public var authMethodID: String?
    public var icon: String?

    public init(
        id: String = UUID().uuidString, registryID: String? = nil, version: String? = nil,
        name: String, launch: ACPClient.Launch, environment: [String: String] = [:],
        extraArguments: [String] = [], extraEnvironment: [String: String] = [:],
        authMethodID: String? = nil, icon: String? = nil
    ) {
        self.id = id
        self.registryID = registryID
        self.version = version
        self.name = name
        self.launch = launch
        self.environment = environment
        self.extraArguments = extraArguments
        self.extraEnvironment = extraEnvironment
        self.authMethodID = authMethodID
        self.icon = icon
    }

    public func makeClient() -> ACPClient {
        let clientID = AgentClientID.acp(registryID ?? id)
        let env = environment.merging(extraEnvironment) { _, override in override }
        var client: ACPClient
        switch launch {
        case .binary(let path, let args):
            client = ACPClient(binaryFile: URL(fileURLWithPath: path), args: args + extraArguments,
                               env: env, id: clientID, displayName: name)
        case .custom(let command, let args):
            client = ACPClient(command: command, args: args + extraArguments, env: env,
                               displayName: name, id: clientID)
        case .npx(let package, let args):
            client = ACPClient(npx: package, args: args + extraArguments, env: env,
                               displayName: name, id: clientID)
        case .uvx(let package, let args):
            client = ACPClient(uvx: package, args: args + extraArguments, env: env,
                               displayName: name, id: clientID)
        }
        client.authenticationMethodID = authMethodID
        return client
    }
}
#endif
