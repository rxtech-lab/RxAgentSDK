#if os(macOS)
import RxAgentClients
import SwiftUI

struct ClientInstallSheet: View {
    let manager: AgentClientManager
    let row: ClientRow
    let updating: Bool
    let completion: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var activity = ClientActivity()
    @State private var selection: String
    @State private var versions: [String]
    @State private var loading = false
    @State private var loadError = false

    init(manager: AgentClientManager, row: ClientRow, updating: Bool,
         versions: [String] = [], completion: @escaping (String) -> Void) {
        self.manager = manager
        self.row = row
        self.updating = updating
        self.completion = completion
        _selection = State(initialValue: (updating || row.kind == .acp) ? (row.latest ?? "latest") : "latest")
        _versions = State(initialValue: versions)
    }

    private var action: String { updating ? "Update" : "Install" }
    private var choices: [String] {
        var results = [String]()
        if row.kind != .acp { results.append("latest") }
        if let latest = row.latest { results.append(latest) }
        return results + versions.filter { !results.contains($0) }
    }
    private var subtitle: String {
        if let version = row.version { return "Installed version \(version)" }
        switch row.kind {
        case .native: return "Managed command-line tool"
        case .antigravity: return "Official command-line tool"
        case .acp: return "ACP registry"
        }
    }
    private var source: String {
        switch row.kind {
        case .native(let runtime): return runtime.package
        case .antigravity: return "Google Antigravity CLI"
        case .acp:
            guard let entry = row.entry else { return row.name }
            if selection == entry.version, let binary = entry.distribution.binary?[ACPRegistryEntry.platform],
               let host = URL(string: binary.archive)?.host { return host }
            return entry.distribution.npx?.package ?? entry.distribution.uvx?.package ?? entry.id
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 12) {
                ClientIcon(row: row)
                VStack(alignment: .leading, spacing: 4) {
                    Text("\(action) \(row.name)").font(.title2.weight(.semibold))
                    Text(subtitle)
                        .foregroundStyle(.secondary).font(.callout)
                }
            }
            .padding(22)
            Divider()
            Form {
                Section {
                    LabeledContent("Source", value: source)
                    if row.kind == .antigravity || updating {
                        LabeledContent("Version", value: row.latest ?? versions.first ?? "Latest")
                    } else {
                        Picker("Version", selection: $selection) {
                            ForEach(choices, id: \.self) { version in
                                Text(version == "latest" ? "Latest stable release" : version).tag(version)
                            }
                        }
                        .disabled(choices.count <= 1)
                    }
                } footer: {
                    if loading {
                        HStack { ProgressView().controlSize(.small); Text("Loading releases…") }
                    } else if loadError {
                        HStack {
                            Text("Couldn’t load all published versions.")
                            Button("Retry") { Task { await load() } }.buttonStyle(.link)
                        }
                    }
                }
                Section {
                    switch row.kind {
                    case .native:
                        Label("The managed copy takes priority over installations on your PATH.", systemImage: "folder")
                    case .antigravity:
                        Label(row.path ?? "~/.local/bin/agy", systemImage: "terminal")
                    case .acp:
                        Label("Install only clients you trust. This client can run commands on your Mac.", systemImage: "info.circle")
                    }
                }
                .font(.callout).foregroundStyle(.secondary)
            }
            .formStyle(.grouped)
            Divider()
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button(action) {
                    activity.run("Preparing \(row.name)…") {
                        try await manager.install(row, version: selection, progress: activity.reporter())
                        completion(updating ? "Updated \(row.name)." : "Installed \(row.name).")
                        dismiss()
                    }
                }
                .keyboardShortcut(.defaultAction)
            }
            .padding(18)
        }
        .frame(width: 520)
        .frame(minHeight: 364, idealHeight: 364, maxHeight: .infinity, alignment: .topLeading)
        .clientActivity(activity)
        .task { if versions.isEmpty && !updating { await load() } }
    }

    private func load() async {
        loading = true
        loadError = false
        defer { loading = false }
        do { versions = try await manager.versions(row) }
        catch { if !Task.isCancelled { loadError = true } }
    }
}

struct ClientRemovalSheet: View {
    let manager: AgentClientManager
    let row: ClientRow
    let completion: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var activity = ClientActivity()

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            ClientIcon(row: row)
            Text("Remove \(row.name)?").font(.title2.weight(.semibold))
            Text(row.kind == .acp
                 ? "This removes the client configuration, saved API keys and any managed binary. External commands and package caches stay on disk."
                 : "This removes the installed copy at the location below. It won’t sign you out.")
            if let path = row.path {
                Text(path).font(.callout.monospaced()).foregroundStyle(.secondary).textSelection(.enabled)
            }
            Spacer()
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Remove", role: .destructive) {
                    activity.run("Removing \(row.name)…") {
                        try await manager.remove(row)
                        completion("Removed \(row.name).")
                        dismiss()
                    }
                }
            }
        }
        .padding(22)
        .frame(width: 460)
        .frame(minHeight: 260, idealHeight: 288, maxHeight: .infinity, alignment: .topLeading)
        .clientActivity(activity)
    }
}
#endif
