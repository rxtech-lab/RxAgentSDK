import RxAgentContext
import RxAgentCore
import SwiftUI

/// Project context for a new thread. A root working directory is common for
/// an app launched by Finder, and doesn't name a project.
struct AgentWorkspaceWelcome: View {
    let directory: URL
    @Environment(\.agentTheme) private var theme

    private var path: String {
        #if os(macOS)
        (directory.path as NSString).abbreviatingWithTildeInPath
        #else
        directory.path
        #endif
    }

    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: "folder.fill")
                .font(.system(size: 17, weight: .medium))
                .foregroundStyle(theme.accent)
                .frame(width: 40, height: 40)
                .background(theme.accent.opacity(0.15), in: .rect(cornerRadius: 12))
                .overlay {
                    RoundedRectangle(cornerRadius: 12)
                        .strokeBorder(theme.accent.opacity(0.25))
                }
                .accessibilityHidden(true)

            Group {
                if directory.path == "/" {
                    Text("How can I help you?")
                } else {
                    Text("What should we build in \(directory.lastPathComponent)?")
                }
            }
            .font(.system(size: 24, weight: .semibold))
            .foregroundStyle(theme.assistantText)
            .multilineTextAlignment(.center)
            .lineLimit(2)

            if directory.path != "/" {
                Text(verbatim: path)
                    .font(theme.monoFont)
                    .foregroundStyle(theme.secondaryText)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(path)
            }
        }
        .padding(.horizontal, 24)
        .accessibilityElement(children: .combine)
    }
}

struct AgentComposerOptions: View {
    @Bindable var agent: Agent

    var body: some View {
        AgentComposerModelPicker(agent: agent)
    }
}

struct AgentComposerFooter: View {
    @Bindable var agent: Agent
    @Environment(\.agentTheme) private var theme
    @Environment(\.agentWorkspaceContext) private var workspace

    var body: some View {
        HStack(spacing: 4) {
            if let onChoose = workspace.onChoose {
                Button(action: onChoose) { directoryLabel }
                    .buttonStyle(.plain)
                    .disabled(agent.phase.isBusy || !agent.queuedTurns.isEmpty)
                    .accessibilityLabel("Choose working directory")
                    .accessibilityValue(agent.workingDirectory.path)
                    .accessibilityIdentifier("agent-workspace-picker")
            } else {
                directoryLabel
            }
            if let branch = workspace.branch, !branch.isEmpty {
                Image(systemName: "chevron.compact.right")
                    .font(.system(size: 10, weight: .semibold))
                    .accessibilityHidden(true)
                Label(branch, systemImage: "arrow.triangle.branch")
                    .foregroundStyle(theme.accent)
                    .help(branch)
                    .accessibilityIdentifier("agent-workspace-branch")
            }
            Spacer(minLength: 6)
            if let context = agent.thread.contextWindow {
                Text("\(Int(context.fractionUsed * 100))% context")
                    .monospacedDigit()
                    .padding(.trailing, 6)
            }

            Menu {
                Section("Permission Mode") {
                    ForEach(PermissionMode.allCases, id: \.self) { mode in
                        Button {
                            agent.permissionMode = mode
                        } label: {
                            if mode == agent.permissionMode {
                                Label(mode.displayName, systemImage: "checkmark")
                            } else {
                                Text(mode.displayName)
                            }
                        }
                    }
                }
            } label: {
                Text(agent.permissionMode.displayName)
            }
            .composerMenuStyle()
            .foregroundStyle(theme.accent)
            .tint(theme.accent)
            .layoutPriority(1)
            .accessibilityLabel("Permission mode")
            .accessibilityValue(agent.permissionMode.displayName)
            .accessibilityIdentifier("permission-mode-menu")
            .help("Permission mode for the next turn")
            #if os(iOS)
            .sensoryFeedback(.selection, trigger: agent.permissionMode)
            #endif
        }
        .font(.system(size: 12, weight: .medium))
        .foregroundStyle(theme.secondaryText)
        .lineLimit(1)
        .truncationMode(.middle)
        .padding(.horizontal, 14)
        .frame(maxWidth: .infinity, minHeight: 34)
        .background(theme.toolBorder.opacity(0.15))
    }

    private var directoryLabel: some View {
        Label {
            Text(verbatim: agent.workingDirectory.lastPathComponent)
        } icon: {
            Image(systemName: "folder")
        }
        .help(agent.workingDirectory.path)
    }
}

private extension View {
    func composerMenuStyle() -> some View {
        agentPickerChrome(borderless: true)
            .menuIndicator(.visible)
            .fixedSize()
    }
}
