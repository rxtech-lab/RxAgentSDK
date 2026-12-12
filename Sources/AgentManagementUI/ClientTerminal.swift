#if os(macOS)
import RxAgentClients
import SwiftTerm
import SwiftUI

/// One interactive account command per presentation. The host records a
/// completed sign-in only when the attached process exits successfully.
@MainActor
struct ClientTerminal: NSViewRepresentable {
    let command: ACPTerminalCommand
    let onExit: @MainActor (Int32) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(onExit: onExit) }

    func makeNSView(context: Context) -> Terminal {
        let view = Terminal(frame: CGRect(x: 0, y: 0, width: 720, height: 400))
        view.nativeBackgroundColor = .textBackgroundColor
        view.nativeForegroundColor = .textColor
        view.processDelegate = context.coordinator
        view.command = command
        return view
    }

    func updateNSView(_ view: Terminal, context: Context) {}

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: Terminal, context: Context) -> CGSize? {
        proposal.replacingUnspecifiedDimensions(by: CGSize(width: 720, height: 400))
    }

    static func dismantleNSView(_ view: Terminal, coordinator: Coordinator) {
        coordinator.onExit = nil
        view.command = nil
        view.processDelegate = nil
        if view.process.running { view.terminate() }
    }

    final class Terminal: LocalProcessTerminalView {
        var command: ACPTerminalCommand?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard window != nil, command != nil else { return }
            // Give SwiftUI a layout pass so the PTY starts with the sheet's
            // actual row and column counts and can receive keyboard focus.
            DispatchQueue.main.async { [weak self] in
                guard let self, let window, let command else { return }
                self.command = nil
                var env = ACPAuthenticationCommands.interactiveAuthEnvironment(command.environment)
                env["LC_CTYPE"] = "UTF-8"
                startProcess(
                    executable: command.executable,
                    args: command.arguments,
                    environment: env.map { "\($0.key)=\($0.value)" },
                    currentDirectory: env["HOME"] ?? NSHomeDirectory()
                )
                // SwiftTerm 1.13 has no launch-failure delegate callback.
                guard process.running else {
                    processDelegate?.processTerminated(source: self, exitCode: nil)
                    return
                }
                window.makeFirstResponder(self)
            }
        }
    }

    @MainActor
    final class Coordinator: LocalProcessTerminalViewDelegate {
        var onExit: (@MainActor (Int32) -> Void)?

        init(onExit: @escaping @MainActor (Int32) -> Void) {
            self.onExit = onExit
        }

        nonisolated func sizeChanged(source: LocalProcessTerminalView, newCols: Int, newRows: Int) {}
        nonisolated func setTerminalTitle(source: LocalProcessTerminalView, title: String) {}
        nonisolated func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}

        nonisolated func processTerminated(source: TerminalView, exitCode: Int32?) {
            Task { @MainActor [weak self] in
                guard let self else { return }
                let completion = onExit
                onExit = nil
                completion?(exitCode ?? -1)
            }
        }
    }
}
#endif
