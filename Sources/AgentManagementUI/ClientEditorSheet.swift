#if os(macOS)
import RxAgentClients
import SwiftUI

struct ClientEditorSheet: View {
    let manager: AgentClientManager
    let profile: ACPClientProfile?
    let completion: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var name: String
    @State private var command: String
    @State private var arguments: String
    @State private var enabled: Bool
    @State private var activity = ClientActivity()

    init(manager: AgentClientManager, profile: ACPClientProfile?, completion: @escaping (String) -> Void) {
        self.manager = manager
        self.profile = profile
        self.completion = completion
        let item = profile?.installation
        _name = State(initialValue: item?.name ?? "")
        _enabled = State(initialValue: profile?.enabled ?? true)
        if case .custom(let path, let args) = item?.launch {
            _command = State(initialValue: path)
            _arguments = State(initialValue: (args + (item?.extraArguments ?? [])).joined(separator: "\n"))
        } else {
            _command = State(initialValue: "")
            _arguments = State(initialValue: item?.extraArguments.joined(separator: "\n") ?? "")
        }
    }

    private var custom: Bool { profile?.installation.registryID == nil }
    private var trimmedName: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var executable: String { command.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(profile == nil ? "Add Custom Client" : "Edit ACP Client")
                .font(.title2.weight(.semibold)).padding(22)
            Divider()
            Form {
                Section {
                    TextField("Name", text: $name, prompt: Text("My ACP client"))
                    Toggle("Enabled", isOn: $enabled)
                }
                Section {
                    if custom { TextField("Command", text: $command, prompt: Text("/path/to/executable")) }
                    VStack(alignment: .leading) {
                        Text(custom ? "Arguments" : "Additional arguments")
                        TextEditor(text: $arguments).font(.body.monospaced())
                            .frame(minHeight: 72).scrollContentBackground(.hidden)
                    }
                } footer: {
                    Text("Enter one argument per line. Use Sign In for credentials. Changing the command clears the saved sign-in.")
                }
            }
            .formStyle(.grouped)
            Divider()
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button(profile == nil ? "Add Client" : "Save") {
                    activity.run("Saving client…") {
                        try save()
                        completion("Saved \(trimmedName).")
                        dismiss()
                    }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(trimmedName.isEmpty || (custom && executable.isEmpty))
            }
            .padding(18)
        }
        .frame(width: 520)
        .frame(minHeight: 434, idealHeight: 462, maxHeight: .infinity, alignment: .topLeading)
        .clientActivity(activity)
    }

    private func save() throws {
        let args = arguments.split(whereSeparator: \.isNewline).map(String.init)
        let launch = ACPClient.Launch.custom(command: (executable as NSString).expandingTildeInPath, args: args)
        var result = profile ?? ACPClientProfile(installation: .init(name: trimmedName, launch: launch))
        result.installation.name = trimmedName
        result.enabled = enabled
        if custom {
            if result.installation.launch != launch {
                result.clearAccounts()
            }
            result.installation.launch = launch
            result.installation.extraArguments = []
        } else {
            result.installation.extraArguments = args
        }
        try manager.save(result)
    }
}
#endif
