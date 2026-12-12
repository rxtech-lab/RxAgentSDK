#if os(macOS)
import AppKit
import RxAgentClients
import RxAgentProcess
import SwiftUI

/// Runs one account action. A terminal replaces the form until the process
/// exits, so a cancelled or failed login never marks the profile as signed in.
@MainActor
struct ClientAccountSheet: View {
    let manager: AgentClientManager
    let row: ClientRow
    let signingOut: Bool
    let account: ClientAccount?
    let adding: Bool
    let completion: (String) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var activity = ClientActivity()
    @State private var newAccountID = UUID()
    @State private var accountName = ""
    @State private var options: ACPAuthenticationOptions?
    @State private var selection: String?
    @State private var values: [String: String] = [:]
    @State private var noBrowser = false
    @State private var terminal: ACPTerminalCommand?
    @State private var loadError: String?
    @State private var retry = 0

    init(manager: AgentClientManager, row: ClientRow, signingOut: Bool,
         account: ClientAccount? = nil, adding: Bool = false,
         options: ACPAuthenticationOptions? = nil, completion: @escaping (String) -> Void) {
        self.manager = manager
        self.row = row
        self.signingOut = signingOut
        self.account = account
        self.adding = adding
        self.completion = completion
        _options = State(initialValue: options)
        _selection = State(initialValue: options?.methods.first?.id)
    }

    // Discovery and interactive authentication must use the same directory,
    // even if the user changes the label before starting sign-in.
    private var target: ClientAccount? {
        guard adding else { return account }
        return ClientAccount(id: newAccountID, name: accountName.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    private var title: String {
        if adding { return "Add Account" }
        return signingOut ? "Sign out of \(row.name)" : "Sign in to \(row.name)"
    }

    private var method: ACPAuthMethod? {
        options?.methods.first { $0.id == selection }
    }

    private var credentials: [String: String] {
        guard case .envVar(let variables, _) = method?.kind else { return [:] }
        var result = [String: String]()
        for variable in variables {
            let value = (values[variable.name] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if !value.isEmpty { result[variable.name] = value }
        }
        return result
    }

    private var canSubmit: Bool {
        guard row.isInstalled else { return false }
        if signingOut { return row.canSignOut }
        if adding && (!row.supportsProfiles || !manager.accountNameAvailable(accountName, for: row)) { return false }
        guard row.kind == .acp else { return true }
        guard let method else { return false }
        if case .envVar(let variables, _) = method.kind {
            let provided = credentials
            return !provided.isEmpty && variables.allSatisfy { $0.optional || provided[$0.name] != nil }
        }
        return true
    }

    private var actionLabel: String {
        if signingOut { return "Sign Out" }
        if case .envVar = method?.kind { return "Save Credentials" }
        return "Sign In"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 12) {
                ClientIcon(row: row)
                VStack(alignment: .leading, spacing: 3) {
                    Text(title).font(.title2.weight(.semibold))
                    if adding {
                        Text(row.name).font(.callout).foregroundStyle(.secondary)
                    } else if row.supportsProfiles {
                        Text(account?.name ?? "Default").font(.callout).foregroundStyle(.secondary)
                    } else if let version = row.version {
                        Text("Version \(version)").font(.callout).foregroundStyle(.secondary)
                    }
                }
            }
            .padding(22)
            Divider()
            if let terminal {
                ClientTerminal(command: terminal, onExit: terminalExited)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 15) {
                        if adding {
                            accountForm
                            Divider()
                        }
                        if signingOut { signOutDetails } else { signInDetails }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(22)
                }
                .scrollBounceBehavior(.basedOnSize)
            }
            Divider()
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                if terminal == nil {
                    Button(actionLabel, role: signingOut ? .destructive : nil) {
                        activity.run(signingOut ? "Signing out…" : "Signing in…") {
                            try await perform()
                        }
                    }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!canSubmit)
                }
            }
            .padding(18)
        }
        .frame(width: terminal == nil ? 520 : 760)
        .frame(minHeight: sheetHeight, idealHeight: sheetHeight,
               maxHeight: .infinity, alignment: .topLeading)
        .interactiveDismissDisabled(terminal != nil)
        .clientActivity(activity)
        .task(id: retry) { await discoverMethods() }
    }

    private var sheetHeight: CGFloat {
        if terminal != nil { return 530 }
        return adding && row.kind == .acp ? 550 : 410
    }

    private var accountForm: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Account name").font(.headline)
            TextField("Work or Personal", text: $accountName)
                .textFieldStyle(.roundedBorder).controlSize(.large)
                .accessibilityLabel("Account name")
            if !accountName.isEmpty && !manager.accountNameAvailable(accountName, for: row) {
                Text("Choose a unique name of up to 64 characters. Default is reserved.")
                    .font(.callout).foregroundStyle(.orange)
            } else {
                Text("This name appears in the account menu. Signing in switches \(row.name) to this account.")
                    .font(.callout).foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder private var signOutDetails: some View {
        if row.profile?.hasCredentials == true {
            Text("This removes the saved credentials for \(row.name) from Keychain. The key will still work with your provider.")
        } else if let account {
            Text("This signs out \(account.name) and removes it from the \(row.name) account menu. Your other accounts stay signed in.")
        } else {
            Text("This signs you out of \(row.name) on this Mac. Other apps using the same command-line client may also need to sign in again.")
        }
        Label("Your installed client and conversations will stay on this Mac.", systemImage: "info.circle")
            .font(.callout).foregroundStyle(.secondary)
    }

    @ViewBuilder private var signInDetails: some View {
        switch row.kind {
        case .native(let runtime):
            Label("Continue in your browser", systemImage: "safari")
                .font(.headline)
            Text(runtime == .codex
                 ? "Sign in with your ChatGPT account. Keep this window open until Codex confirms your sign-in."
                 : "Complete sign-in with Claude Code. If it asks for a code, you can enter it in the terminal here.")
                .foregroundStyle(.secondary)
        case .antigravity:
            Label("Use your Google account", systemImage: "person.crop.circle")
                .font(.headline)
            Text("Follow the prompts in the terminal here to connect the Antigravity CLI.")
                .foregroundStyle(.secondary)
            Toggle("Copy the login link instead of opening a browser", isOn: $noBrowser)
            Text(noBrowser ? "agy login --no-browser" : "agy login")
                .font(.system(.callout, design: .monospaced)).foregroundStyle(.secondary)
            if manager.environmentOnly {
                Text("Your environment provides credentials. Google sign-in is still available.")
                    .font(.callout).foregroundStyle(.secondary)
            }
        case .acp:
            if let options {
                if options.methods.isEmpty {
                    Text("This client doesn’t offer a sign-in method. Check its command-line settings for account options.")
                } else {
                    Picker("Sign-in method", selection: $selection) {
                        ForEach(options.methods) { item in
                            Text(item.name).tag(Optional(item.id))
                        }
                    }
                    .pickerStyle(.radioGroup)
                    .onChange(of: selection) { values.removeAll() }
                    if let method {
                        Divider()
                        if let description = method.description, !description.isEmpty {
                            Text(description).foregroundStyle(.secondary)
                        }
                        switch method.kind {
                        case .agent:
                            Label("Follow the prompts from your client to finish signing in.", systemImage: "person.badge.key")
                        case .terminal:
                            Label("An interactive terminal will open here.", systemImage: "terminal")
                        case .envVar(let variables, let link):
                            credentialsForm(variables, link: link)
                        }
                    }
                }
            } else if let loadError {
                Text(loadError).foregroundStyle(.secondary)
                Button("Try Again") { retry += 1 }
            } else {
                HStack {
                    ProgressView().controlSize(.small)
                    Text("Looking for sign-in methods…").foregroundStyle(.secondary)
                }
            }
        }
    }

    private func credentialsForm(_ variables: [ACPAuthMethod.EnvVar], link: String?) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(variables, id: \.name) { variable in
                let value = Binding(get: { values[variable.name] ?? "" }, set: { values[variable.name] = $0 })
                let label = (variable.label ?? variable.name) + (variable.optional ? " (optional)" : "")
                VStack(alignment: .leading, spacing: 5) {
                    Text(label).font(.headline)
                    if variable.secret {
                        SecureField(variable.name, text: value).accessibilityLabel(label)
                    } else {
                        TextField(variable.name, text: value).accessibilityLabel(label)
                    }
                }
                .textFieldStyle(.roundedBorder)
            }
            HStack {
                Label("Saved in Keychain on this Mac.", systemImage: "lock")
                    .foregroundStyle(.secondary)
                Spacer()
                if let link, let url = URL(string: link), url.scheme == "https", url.host != nil {
                    Link("Get credentials", destination: url)
                }
            }
            .font(.callout)
        }
    }

    private func discoverMethods() async {
        guard !signingOut, options == nil, let profile = row.profile else { return }
        loadError = nil
        do {
            let client = try manager.store.makeClient(for: profile, account: target)
            let available = try await client.authenticationOptions(version: row.version)
            try Task.checkCancellation()
            let previous = adding ? nil : (profile.terminalMethodID ?? profile.authMethodID)
            selection = available.methods.first { $0.id == previous }?.id ?? available.methods.first?.id
            options = available
        } catch {
            if !Task.isCancelled { loadError = error.localizedDescription }
        }
    }

    private func perform() async throws {
        switch row.kind {
        case .native(let runtime):
            guard let path = row.path else { throw NativeAgentRuntime.AuthError.notInstalled }
            let api = NativeAgentRuntime(runtime, binaryPath: path,
                                         accountDirectory: target.map(manager.store.accountDirectory(for:)))
            if signingOut {
                try await api.signOut()
            } else {
                do {
                    try await api.signIn { url in await MainActor.run { NSWorkspace.shared.open(url) } }
                } catch NativeAgentRuntime.AuthError.terminalRequired where runtime == .claude {
                    try await openTerminal(path, arguments: ["auth", "login"], environment: api.environment())
                    return
                }
            }
        case .antigravity:
            guard let cli = manager.antigravity, cli.executablePath == row.path else {
                throw NativeAgentRuntime.AuthError.notInstalled
            }
            if signingOut {
                try await AntigravityRuntime.shared.signOut(for: cli)
            } else {
                guard let argv = AntigravityRuntime.shared.signInCommand(for: cli, noBrowser: noBrowser),
                      let executable = argv.first else { throw ACPAuthenticationError.methodUnavailable }
                try await openTerminal(executable, arguments: Array(argv.dropFirst()),
                                       environment: ShellEnvironment.shared.environment())
                return
            }
        case .acp:
            guard let profile = row.profile else { throw ACPAuthenticationError.methodUnavailable }
            let client = try manager.store.makeClient(for: profile, account: target)
            if signingOut {
                if !profile.hasCredentials, let command = try await client.signOut(
                    methodID: profile.terminalMethodID ?? profile.authMethodID, version: row.version
                ) {
                    try Task.checkCancellation()
                    terminal = command
                    return
                }
            } else {
                guard let method else { throw ACPAuthenticationError.methodUnavailable }
                switch method.kind {
                case .agent: try await client.authenticate(methodID: method.id)
                case .terminal:
                    let command = try await client.terminalLogin(for: method, version: row.version)
                    try Task.checkCancellation()
                    terminal = command
                    return
                case .envVar: break
                }
            }
        }
        try await finish()
    }

    private func openTerminal(_ path: String, arguments: [String], environment: [String: String]) throws {
        try Task.checkCancellation()
        terminal = ACPTerminalCommand(executable: path, arguments: arguments, environment: environment)
    }

    private func terminalExited(_ status: Int32) {
        terminal = nil
        guard status == 0 else {
            activity.failure = status < 0 ? "The terminal command stopped unexpectedly."
                : "The terminal command exited with status \(status). Try again."
            return
        }
        activity.run("Checking account…") { try await finish() }
    }

    private func finish() async throws {
        try Task.checkCancellation()
        let label = target.map { "\(row.name) · \($0.name)" } ?? row.name
        var message = signingOut ? "Signed out of \(label)." : "Signed in to \(label)."
        switch row.kind {
        case .native(let runtime):
            let api = NativeAgentRuntime(runtime, binaryPath: row.path,
                                         accountDirectory: target.map(manager.store.accountDirectory(for:)))
            try await verify(api.isSignedIn())
            try manager.recordNativeLogin(target, for: row, signingOut: signingOut)
        case .antigravity:
            await manager.discoverAntigravity()
            try verify(manager.signedIn.contains(row.id))
            manager.revision += 1
        case .acp:
            guard var profile = manager.profiles.first(where: { $0.id == row.profile?.id }) else {
                throw ACPAuthenticationError.methodUnavailable
            }
            profile.recordSignIn(method: signingOut ? nil : method,
                                 supportsLogout: !signingOut && options?.supportsLogout == true,
                                 account: target)
            try manager.save(profile, credentials: signingOut ? [:] : credentials)
            if !signingOut && profile.hasCredentials { message = "Saved credentials for \(label)." }
        }
        completion(message)
        dismiss()
    }

    private func verify(_ isSignedIn: Bool) throws {
        try Task.checkCancellation()
        if !signingOut && !isSignedIn {
            throw ClientError("\(row.name) couldn’t confirm your sign-in. Finish the login prompts and try again.")
        }
        if signingOut && isSignedIn {
            throw ClientError("\(row.name) still reports an active account. Check the client’s environment credentials.")
        }
    }
}
#endif
