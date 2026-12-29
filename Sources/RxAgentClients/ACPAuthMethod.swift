#if os(macOS) || os(Linux)
import Foundation
import RxAgentCore

/// An ACP sign-in option advertised by the agent or its CLI adapter.
public struct ACPAuthMethod: Hashable, Sendable, Identifiable {
    public struct EnvVar: Hashable, Sendable {
        public var name: String
        public var label: String?
        public var secret: Bool
        public var optional: Bool

        public init(name: String, label: String? = nil, secret: Bool = true, optional: Bool = false) {
            self.name = name
            self.label = label
            self.secret = secret
            self.optional = optional
        }
    }

    public enum Kind: Hashable, Sendable {
        /// The agent runs the flow itself when the client calls `authenticate`.
        case agent
        /// The client supplies credentials as environment variables at launch.
        case envVar(vars: [EnvVar], link: String?)
        /// The user signs in interactively by running the agent in a terminal.
        /// `command == nil` means "the agent's own launch command".
        case terminal(command: String?, args: [String], env: [String: String])
    }

    public var id: String
    public var name: String
    public var description: String?
    public var kind: Kind

    public init(id: String, name: String, description: String? = nil, kind: Kind = .agent) {
        self.id = id
        self.name = name
        self.description = description
        self.kind = kind
    }

    /// Parses `authMethods` from an `initialize` result. Unknown method
    /// types are dropped so the UI never offers a flow it can't run.
    public static func parse(initializeResult: JSONValue) -> [ACPAuthMethod] {
        guard let methods = initializeResult["authMethods"]?.arrayValue else { return [] }
        var seen = Set<String>()
        return methods.compactMap(parse(method:)).filter { seen.insert($0.id).inserted }
    }

    /// ACP permits `logout` only when the agent advertises this capability.
    public static func supportsLogout(initializeResult: JSONValue) -> Bool {
        initializeResult["agentCapabilities"]?["auth"]?["logout"]?.objectValue != nil
    }

    static func parse(method value: JSONValue) -> ACPAuthMethod? {
        guard let id = value["id"]?.stringValue, !id.isEmpty else { return nil }
        let name = value["name"]?.stringValue ?? id
        let description = value["description"]?.stringValue

        switch value["type"]?.stringValue ?? "agent" {
        case "agent":
            if let terminal = value["_meta"]?["terminal-auth"], terminal.objectValue != nil {
                return ACPAuthMethod(
                    id: id,
                    name: terminal["label"]?.stringValue ?? name,
                    description: description,
                    kind: .terminal(
                        command: terminal["command"]?.stringValue,
                        args: stringArray(terminal["args"]),
                        env: stringMap(terminal["env"])
                    )
                )
            }
            return ACPAuthMethod(id: id, name: name, description: description)
        case "env_var":
            var names = Set<String>()
            var vars: [EnvVar] = (value["vars"]?.arrayValue ?? []).compactMap { item in
                guard let varName = item["name"]?.stringValue, validName(varName), names.insert(varName).inserted else { return nil }
                return EnvVar(
                    name: varName,
                    label: item["label"]?.stringValue,
                    secret: item["secret"]?.boolValue ?? true,
                    optional: item["optional"]?.boolValue ?? false
                )
            }
            if vars.isEmpty, let varName = value["varName"]?.stringValue, validName(varName) {
                vars = [EnvVar(name: varName)]
            }
            guard !vars.isEmpty else { return nil }
            return ACPAuthMethod(
                id: id, name: name, description: description,
                kind: .envVar(vars: vars, link: value["link"]?.stringValue)
            )
        case "terminal":
            return ACPAuthMethod(
                id: id, name: name, description: description,
                kind: .terminal(command: value["command"]?.stringValue, args: stringArray(value["args"]), env: stringMap(value["env"]))
            )
        default:
            return nil
        }
    }

    private static func validName(_ name: String) -> Bool {
        name.wholeMatch(of: /[A-Za-z_][A-Za-z_0-9]*/) != nil
    }

    private static func stringArray(_ value: JSONValue?) -> [String] {
        value?.arrayValue?.compactMap(\.stringValue) ?? []
    }

    private static func stringMap(_ value: JSONValue?) -> [String: String] {
        (value?.objectValue ?? [:]).filter { validName($0.key) }.compactMapValues(\.stringValue)
    }
}

public struct ACPAuthenticationOptions: Sendable {
    public let methods: [ACPAuthMethod]
    /// True for agent logout requests or an interactive CLI logout.
    /// The host can also remove credentials it supplied through environment variables.
    public let supportsLogout: Bool

    public init(methods: [ACPAuthMethod], supportsLogout: Bool) {
        self.methods = methods
        self.supportsLogout = supportsLogout
    }
}

/// Input for a host-provided interactive terminal. Pass arguments separately and
/// avoid logging or persisting the environment, which may contain credentials.
public struct ACPTerminalCommand: Sendable {
    public let executable: String
    public let arguments: [String]
    public let environment: [String: String]

    public init(executable: String, arguments: [String], environment: [String: String] = [:]) {
        self.executable = executable
        self.arguments = arguments
        self.environment = environment
    }
}
#endif
