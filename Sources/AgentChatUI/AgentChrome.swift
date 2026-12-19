import RxAgentCore
import SwiftUI

/// Visibility of the built-in workspace and agent controls in the composer.
public nonisolated enum AgentToolbarVisibility: Sendable, Hashable {
    /// Only offer options the active client provides.
    case automatic
    /// Also name a single client with no model choices.
    case visible
    case hidden
}

extension EnvironmentValues {
    @Entry public var agentToolbarVisibility: AgentToolbarVisibility = .automatic
}

/// How ``AgentChatView`` groups consecutive calls within a response and across
/// tool-only assistant messages.
public nonisolated enum AgentToolCallCollapse: Sendable, Hashable {
    /// Show each call individually.
    case never
    /// Runs of at least `minimum` calls fold into one disclosure. Visible text,
    /// thinking, and message errors break a run.
    case consecutive(minimum: Int = 2)

    /// The run length that triggers a fold, or nil when folding is off.
    public var minimumRun: Int? {
        switch self {
        case .never: nil
        case .consecutive(let minimum): max(minimum, 1)
        }
    }
}

extension EnvironmentValues {
    @Entry public var agentToolCallCollapse: AgentToolCallCollapse = .consecutive()
}

public extension View {
    /// Fold runs of consecutive tool calls into one collapsed row.
    ///
    /// A long investigation — list, read, search, read again — otherwise
    /// buries the answer under a column of near-identical chips. The host's
    /// row renders the ``AgentTranscriptItem/Kind/transientGroup`` however it
    /// likes. The default row includes file and line counts for applied edits.
    func agentToolCallCollapse(_ mode: AgentToolCallCollapse) -> some View {
        environment(\.agentToolCallCollapse, mode)
    }

    /// Hide the built-in controls when a host supplies its own through ``AgentComposer``.
    func agentToolbar(_ visibility: AgentToolbarVisibility) -> some View {
        environment(\.agentToolbarVisibility, visibility)
    }
}

struct AgentWorkspaceContext: Sendable {
    let branch: String?
    let onChoose: (@MainActor @Sendable () -> Void)?
}

extension EnvironmentValues {
    @Entry var agentWorkspaceContext = AgentWorkspaceContext(branch: nil, onChoose: nil)
}

public extension View {
    /// Supply the current branch and an optional folder chooser. The folder
    /// name and path always come from the agent's working directory.
    func agentWorkspace(
        branch: String? = nil,
        onChoose: (@MainActor @Sendable () -> Void)? = nil
    ) -> some View {
        environment(\.agentWorkspaceContext, AgentWorkspaceContext(branch: branch, onChoose: onChoose))
    }

    /// Supply an optional header rendered at the top of the composer's model
    /// picker popover (for example, an account switcher chip).
    func agentModelPickerHeader<Header: View>(
        @ViewBuilder _ header: @escaping @MainActor (AgentClientID, @escaping @MainActor () -> Void) -> Header
    ) -> some View {
        environment(
            \.agentModelPickerHeader,
            AgentModelPickerHeaderSlot { clientID, dismiss in
                AnyView(header(clientID, dismiss))
            }
        )
    }
}

struct AgentModelPickerHeaderSlot: Sendable {
    let makeHeader: @MainActor @Sendable (AgentClientID, @escaping @MainActor () -> Void) -> AnyView
}

extension EnvironmentValues {
    @Entry var agentModelPickerHeader: AgentModelPickerHeaderSlot? = nil
}
