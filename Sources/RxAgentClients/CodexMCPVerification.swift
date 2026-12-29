#if os(macOS) || os(Linux)
import Foundation
import RxAgentCore
import RxAgentProcess

/// Pre-submission MCP isolation and readiness verification policy for ``CodexClient``.
public struct CodexMCPVerificationPolicy: Sendable, Equatable {
    public static let computerUsePluginID = "unified-computer-use@openai-bundled"
    public static let computerUseServerName = "cua_repl"

    /// Name of the MCP server that must report `connected` before `turn/start`.
    /// When `nil`, every active MCP server is rejected (except optional computer-use).
    public var requiredBridgeName: String?
    /// Whether the bundled computer-use plugin server is permitted to stay active.
    public var allowsComputerUsePlugin: Bool
    /// When `true`, disables Codex Apps and remote plugins via `-c` launch overrides.
    public var disableRemoteFeatures: Bool
    /// When `true`, disables every non-computer-use plugin in thread config overrides.
    public var computerUsePluginOnly: Bool
    /// Interval between inventory polls while the required bridge is starting.
    public var retryDelay: Duration
    /// Maximum polling retries before failing verification.
    public var maxRetries: Int

    public init(
        requiredBridgeName: String? = "rxcode-ide",
        allowsComputerUsePlugin: Bool = false,
        disableRemoteFeatures: Bool = true,
        computerUsePluginOnly: Bool = false,
        retryDelay: Duration = .milliseconds(250),
        maxRetries: Int = 80
    ) {
        self.requiredBridgeName = requiredBridgeName
        self.allowsComputerUsePlugin = allowsComputerUsePlugin
        self.disableRemoteFeatures = disableRemoteFeatures
        self.computerUsePluginOnly = computerUsePluginOnly
        self.retryDelay = retryDelay
        self.maxRetries = maxRetries
    }
}

/// Paginated `mcpServerStatus/list` state machine used to verify MCP isolation
/// before a Codex turn submits `turn/start`.
public struct CodexMCPInventoryVerifier: Sendable {
    public enum Step: Equatable, Sendable {
        case nextPage(String)
        case retry
        case ready
    }

    public struct VerificationError: LocalizedError, Equatable, Sendable {
        public let message: String
        public var errorDescription: String? { message }
        public init(_ message: String) { self.message = message }
    }

    public let requiredBridgeName: String?
    public let allowsComputerUsePlugin: Bool
    public let maxRetries: Int

    private var hasConnectedBridge = false
    private var hasPendingBridge = false
    private var seenCursors = Set<String>()
    public private(set) var retries = 0

    public init(
        requiredBridgeName: String? = "rxcode-ide",
        allowsComputerUsePlugin: Bool = false,
        maxRetries: Int = 80
    ) {
        self.requiredBridgeName = requiredBridgeName
        self.allowsComputerUsePlugin = allowsComputerUsePlugin
        self.maxRetries = maxRetries
    }

    public init(policy: CodexMCPVerificationPolicy) {
        self.init(
            requiredBridgeName: policy.requiredBridgeName,
            allowsComputerUsePlugin: policy.allowsComputerUsePlugin,
            maxRetries: policy.maxRetries
        )
    }

    public mutating func advance(after page: JSONValue) throws -> Step {
        guard let servers = page["data"]?.arrayValue else {
            throw VerificationError("Missing MCP server inventory.")
        }
        for server in servers {
            let name = server["name"]?.stringValue ?? "(unknown)"
            let status = server["runtimeStatus"]?.stringValue ?? "unknown"
            let pluginID = server["pluginId"]?.stringValue
            if allowsComputerUsePlugin,
               name == CodexMCPVerificationPolicy.computerUseServerName,
               pluginID == CodexMCPVerificationPolicy.computerUsePluginID {
                continue
            }
            let isBridge = requiredBridgeName != nil && name == requiredBridgeName && pluginID == nil
            if isBridge, status == "connected" {
                hasConnectedBridge = true
            } else if isBridge, status == "starting" || status == "notStarted" {
                hasPendingBridge = true
            } else if isBridge, status == "failed" {
                throw VerificationError("Codex could not connect to the required MCP bridge '\(name)'.")
            } else if status != "disabled" {
                throw VerificationError("Unexpected MCP connection state for \(name): \(status).")
            }
        }

        if let cursor = page["nextCursor"], !cursor.isNull {
            guard let value = cursor.stringValue, !value.isEmpty, seenCursors.insert(value).inserted else {
                throw VerificationError("Invalid or repeated MCP inventory cursor.")
            }
            return .nextPage(value)
        }

        if let bridgeName = requiredBridgeName, !hasConnectedBridge {
            if hasPendingBridge {
                guard retries < maxRetries else {
                    throw VerificationError("Timed out waiting for MCP bridge '\(bridgeName)' to connect.")
                }
                retries += 1
                hasPendingBridge = false
                seenCursors.removeAll()
                return .retry
            }
            throw VerificationError("Required MCP bridge '\(bridgeName)' is unavailable.")
        }
        return .ready
    }

    /// Build isolated thread `config` overrides from `config/read`'s `config` object
    /// and any per-plugin MCP server overrides discovered from `plugin/installed` + `plugin/read`.
    public static func isolatedThreadConfig(
        from config: JSONValue?,
        requiredBridgeName: String?,
        allowsComputerUsePlugin: Bool = false,
        computerUsePluginOnly: Bool = false,
        pluginMCPOverrides: [String: JSONValue] = [:]
    ) -> [String: JSONValue]? {
        guard config?.objectValue != nil else { return nil }
        let effective = config?["mcp_servers"]?.objectValue ?? [:]
        if let bridgeName = requiredBridgeName,
           effective[bridgeName]?["command"]?.stringValue == nil,
           effective[bridgeName]?["url"]?.stringValue == nil {
            return nil
        }
        var servers: [String: JSONValue] = [:]
        for (name, value) in effective {
            guard let entry = value.objectValue else { return nil }
            var fields = entry.filter { !$0.value.isNull }
            if requiredBridgeName == nil || name != requiredBridgeName {
                fields["enabled"] = .bool(false)
            }
            servers[name] = .object(fields)
        }
        var overrides: [String: JSONValue] = ["mcp_servers": .object(servers)]
        let computerUsePolicy: JSONValue = allowsComputerUsePlugin
            ? .object(["default_tools_approval_mode": .string("prompt")])
            : .object(["enabled": .bool(false)])
        var filtered: [String: JSONValue] = [:]
        for (id, value) in config?["plugins"]?.objectValue ?? [:] {
            if computerUsePluginOnly && id != CodexMCPVerificationPolicy.computerUsePluginID {
                filtered[id] = .object(["enabled": .bool(false)])
            } else if id == CodexMCPVerificationPolicy.computerUsePluginID {
                var fields = withoutNulls(value).objectValue ?? [:]
                fields["mcp_servers"] = .object([
                    CodexMCPVerificationPolicy.computerUseServerName: computerUsePolicy,
                ])
                filtered[id] = .object(fields)
            } else {
                filtered[id] = withoutNulls(value)
            }
        }
        for (id, value) in pluginMCPOverrides {
            if value["enabled"] == .bool(false) {
                filtered[id] = .object(["enabled": .bool(false)])
            } else if var existing = filtered[id]?.objectValue,
                      let patch = value.objectValue {
                for (key, patchValue) in patch {
                    existing[key] = withoutNulls(patchValue)
                }
                filtered[id] = .object(existing)
            } else {
                filtered[id] = withoutNulls(value)
            }
        }
        if !filtered.isEmpty {
            overrides["plugins"] = .object(filtered)
        }
        return overrides
    }

    static func withoutNulls(_ value: JSONValue) -> JSONValue {
        if let object = value.objectValue {
            return .object(object.filter { !$0.value.isNull }.mapValues(withoutNulls))
        }
        return value
    }

    /// Query `plugin/installed` and `plugin/read` over an active Codex JSON-RPC connection
    /// to build per-plugin `mcp_servers` isolation overrides before `thread/start`.
    static func discoverPluginMCPOverrides(
        connection: JSONRPCConnection,
        cwd: String,
        config: JSONValue?,
        policy: CodexMCPVerificationPolicy
    ) async throws -> [String: JSONValue] {
        guard config?["features"]?["plugins"]?.boolValue != false else { return [:] }
        try Task.checkCancellation()
        let installed = try await connection.request("plugin/installed", params: .object([
            "cwds": .array([.string(cwd)]),
        ]))
        guard let marketplaces = installed["marketplaces"]?.arrayValue else {
            return [:]
        }
        if let loadErrors = installed["marketplaceLoadErrors"]?.arrayValue, !loadErrors.isEmpty {
            throw VerificationError("Codex could not enumerate its installed plugins.")
        }

        let computerUsePolicy: JSONValue = policy.allowsComputerUsePlugin
            ? .object(["default_tools_approval_mode": .string("prompt")])
            : .object(["enabled": .bool(false)])

        var overrides: [String: JSONValue] = [:]
        for marketplace in marketplaces {
            for plugin in marketplace["plugins"]?.arrayValue ?? []
            where plugin["enabled"]?.boolValue == true {
                try Task.checkCancellation()
                guard let pluginID = plugin["id"]?.stringValue,
                      let name = plugin["name"]?.stringValue else {
                    throw VerificationError("An enabled Codex plugin has no identifier.")
                }
                if policy.computerUsePluginOnly, pluginID != CodexMCPVerificationPolicy.computerUsePluginID {
                    overrides[pluginID] = .object(["enabled": .bool(false)])
                    continue
                }
                var params: [String: JSONValue] = ["pluginName": .string(name)]
                if let path = marketplace["path"]?.stringValue {
                    params["marketplacePath"] = .string(path)
                } else if let remoteName = marketplace["name"], !remoteName.isNull {
                    params["remoteMarketplaceName"] = remoteName
                }
                let detail = try await connection.request("plugin/read", params: .object(params))
                guard let servers = detail["plugin"]?["mcpServers"]?.arrayValue else {
                    throw VerificationError("Could not read MCP server declarations for \(pluginID).")
                }
                var serverPolicy: [String: JSONValue] = [:]
                for server in servers {
                    guard let serverName = server.stringValue else {
                        throw VerificationError("Invalid MCP declaration in \(pluginID).")
                    }
                    let isAllowedComputerUse = pluginID == CodexMCPVerificationPolicy.computerUsePluginID
                        && serverName == CodexMCPVerificationPolicy.computerUseServerName
                    serverPolicy[serverName] = isAllowedComputerUse
                        ? computerUsePolicy
                        : .object(["enabled": .bool(false)])
                }
                if !serverPolicy.isEmpty {
                    overrides[pluginID] = .object(["mcp_servers": .object(serverPolicy)])
                }
            }
        }
        return overrides
    }

    /// Verify MCP inventory over an active Codex JSON-RPC connection before `turn/start`.
    static func verify(
        connection: JSONRPCConnection,
        threadID: String,
        policy: CodexMCPVerificationPolicy
    ) async throws {
        var verifier = CodexMCPInventoryVerifier(policy: policy)
        var cursor: String?
        while true {
            try Task.checkCancellation()
            var params: [String: JSONValue] = [
                "threadId": .string(threadID),
                "detail": .string("toolsAndAuthOnly"),
            ]
            if let cursor { params["cursor"] = .string(cursor) }
            let page = try await connection.request("mcpServerStatus/list", params: .object(params))
            switch try verifier.advance(after: page) {
            case .nextPage(let next):
                cursor = next
            case .retry:
                cursor = nil
                try await Task.sleep(for: policy.retryDelay)
            case .ready:
                return
            }
        }
    }
}
#endif
