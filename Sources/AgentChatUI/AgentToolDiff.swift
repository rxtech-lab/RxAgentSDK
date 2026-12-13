import Foundation
import RxAgentCore

/// One provider-reported hunk. The same rows drive the expanded diff and the
/// collapsed totals, so headers, context, and trailing newlines never count.
nonisolated struct AgentToolDiff: Equatable {
    enum Kind { case added, removed, context, header }

    struct Line: Equatable {
        let kind: Kind
        let text: String
    }

    let path: String?
    let lines: [Line]

    static func changes(in call: AgentToolCall) -> [Self] {
        let input = JSONValue.object(call.input)
        let path = filePath(input)
        // Codex fileChange, or a MultiEdit with optional per-edit ACP paths.
        for key in ["changes", "edits"] {
            let hunks = input[key]?.arrayValue?.compactMap { change($0, path: filePath($0) ?? path) }
            if let hunks, !hunks.isEmpty { return hunks }
        }
        if let hunk = change(input, path: path) { return [hunk] }
        if call.category == .fileModification, let content = input["content"]?.stringValue {
            return [Self(path: path, lines: rows(content).map { Line(kind: .added, text: $0) })]
        }
        if ["patch", "apply_patch"].contains(call.name.lowercased()),
           let patch = (input["patchText"] ?? input["patch"] ?? input["input"])?.stringValue {
            return patchChanges(patch, path: path)
        }
        return []
    }

    static func filePath(_ value: JSONValue) -> String? {
        (value["file_path"] ?? value["filePath"] ?? value["path"])?.stringValue
    }

    private static func change(_ entry: JSONValue, path: String?) -> Self? {
        if let diff = entry["diff"]?.stringValue, !diff.isEmpty {
            let kind = (entry["kind"]?["type"] ?? entry["kind"])?.stringValue
            return Self(path: path, lines: unified(rows(diff), kind: kind))
        }
        guard let old = (entry["old_string"] ?? entry["oldString"])?.stringValue,
              let new = (entry["new_string"] ?? entry["newString"])?.stringValue else { return nil }
        return Self(path: path, lines: compare(rows(old), rows(new)))
    }

    private static func rows(_ text: String) -> [String] {
        guard !text.isEmpty else { return [] }
        var lines = text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
        if lines.last?.isEmpty == true { lines.removeLast() }
        return lines.map(String.init)
    }

    private static func unified(_ lines: [String], kind: String? = nil) -> [Line] {
        // Codex can send unmarked contents instead of a patch for added files.
        if !lines.contains(where: { $0.hasPrefix("+") || $0.hasPrefix("-") || $0.hasPrefix("@@") }) {
            return lines.map { Line(kind: kind == "delete" ? .removed : .added, text: $0) }
        }
        var inHunk = false
        return lines.map { raw in
            if raw.hasPrefix("diff --git ") { inHunk = false }
            if raw.hasPrefix("@@") {
                inHunk = true
                return Line(kind: .header, text: raw)
            }
            if !inHunk, raw.hasPrefix("+++") || raw.hasPrefix("---") {
                return Line(kind: .header, text: raw)
            }
            switch raw.first {
            case "+": return Line(kind: .added, text: String(raw.dropFirst()))
            case "-": return Line(kind: .removed, text: String(raw.dropFirst()))
            case " ": return Line(kind: .context, text: String(raw.dropFirst()))
            default: return Line(kind: .context, text: raw)
            }
        }
    }

    /// The SDK's patch tool uses a single envelope for multiple files.
    private static func patchChanges(_ patch: String, path: String?) -> [Self] {
        let lines = rows(patch)
        let markers = ["*** Update File: ", "*** Add File: ", "*** Delete File: "]
        var changes: [Self] = []
        var current: String?
        var body: [String] = []
        func flush() {
            guard let current else { return }
            changes.append(Self(path: current, lines: unified(body)))
            body = []
        }
        for line in lines {
            if let marker = markers.first(where: { line.hasPrefix($0) }) {
                flush()
                current = String(line.dropFirst(marker.count))
            } else if !line.hasPrefix("*** ") {
                body.append(line)
            }
        }
        flush()
        return changes.isEmpty ? [Self(path: path, lines: unified(lines))] : changes
    }

    /// Trim shared edges before diffing (ACP may supply the entire file), then
    /// bound worst-case work for large rewrites by treating the middle as replaced.
    private static func compare(_ old: [String], _ new: [String]) -> [Line] {
        let prefix = zip(old, new).prefix(while: ==).count
        let before = old.dropFirst(prefix), after = new.dropFirst(prefix)
        let suffix = zip(before.reversed(), after.reversed()).prefix(while: ==).count
        let a = Array(before.dropLast(suffix)), b = Array(after.dropLast(suffix))
        guard !a.isEmpty || !b.isEmpty else { return [] }

        var lines = old.prefix(prefix).suffix(3).map { Line(kind: .context, text: $0) }
        if a.isEmpty || b.isEmpty || a.count * b.count > 1_000_000 {
            lines += a.map { Line(kind: .removed, text: $0) }
            lines += b.map { Line(kind: .added, text: $0) }
        } else {
            var removed = Set<Int>(), added = Set<Int>()
            for change in b.difference(from: a) {
                switch change {
                case .remove(let offset, _, _): removed.insert(offset)
                case .insert(let offset, _, _): added.insert(offset)
                }
            }
            var i = 0, j = 0
            while i < a.count || j < b.count {
                if removed.contains(i) {
                    lines.append(Line(kind: .removed, text: a[i]))
                    i += 1
                } else if added.contains(j) {
                    lines.append(Line(kind: .added, text: b[j]))
                    j += 1
                } else {
                    lines.append(Line(kind: .context, text: a[i]))
                    i += 1
                    j += 1
                }
            }
        }
        lines += old.suffix(suffix).prefix(3).map { Line(kind: .context, text: $0) }
        return lines
    }
}

/// Count successful applications only. Failed and pending edits still expose
/// their proposed changes in the individual call.
nonisolated struct AgentToolChanges: Equatable {
    private(set) var paths = Set<String>()
    private(set) var added = 0
    private(set) var removed = 0

    init(_ calls: [AgentToolCall]) {
        for call in calls where call.isComplete && !call.isError {
            for diff in AgentToolDiff.changes(in: call) {
                guard let path = diff.path, !path.isEmpty else { continue }
                let additions = diff.lines.count { $0.kind == .added }
                let deletions = diff.lines.count { $0.kind == .removed }
                guard additions + deletions > 0 else { continue }
                paths.insert(path)
                added += additions
                removed += deletions
            }
        }
    }
}
