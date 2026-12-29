#if os(macOS) || os(Linux)
import Foundation
import RxAgentCore

public enum ACPSteeringOutcome: Sendable, Equatable {
    case injected, declined, unconfirmed
}

enum ACPSteering: Equatable, Sendable {
    case rpc, overlap

    init?(_ result: JSONValue, client: AgentClientID) {
        guard result["protocolVersion"]?.intValue == 1,
              let version = result["agentInfo"]?["version"]?.stringValue,
              let release = version.split(separator: "+").first else { return nil }
        let parts = release.prefix { $0 != "-" }.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3, parts.allSatisfy({ UInt($0).map(String.init) == String($0) }) else { return nil }
        if client == .antigravity, parts.joined(separator: ".").compare("1.5.0", options: .numeric) != .orderedAscending {
            self = .overlap
            return
        }
        guard !release.contains("-"), result["_meta"]?["steering"]?["supported"]?.boolValue == true else { return nil }
        switch result["agentInfo"]?["name"]?.stringValue {
        case "@agentclientprotocol/codex-acp" where parts[0] == "2" && Int(parts[1]) ?? 0 >= 4,
             "@agentclientprotocol/claude-agent-acp" where parts[0] == "0" && Int(parts[1]) ?? 0 >= 65:
            self = .rpc
        default: return nil
        }
    }

    var method: String { self == .rpc ? "_session/steering" : "session/prompt" }

    func params(session: String, text: String, attachments: [AgentAttachment]) -> JSONValue {
        var fields: [String: JSONValue] = ["sessionId": .string(session), "prompt": Self.blocks(text, attachments)]
        if self == .rpc {
            fields["_meta"] = .object(["steering": .object(["idleBehavior": .string("promptRequired")])])
        }
        return .object(fields)
    }

    static func blocks(_ text: String, _ attachments: [AgentAttachment]) -> JSONValue {
        func block(_ value: String) -> JSONValue { .object(["type": .string("text"), "text": .string(value)]) }
        return .array([block(text)] + attachments.map {
            switch $0.kind {
            case .text(let value): return block(value)
            case .file(let url): return block(url.path)
            case .image(let data, let mime):
                return .object(["type": .string("image"), "mimeType": .string(mime),
                                "data": .string(data.base64EncodedString())])
            }
        })
    }
}
#endif
