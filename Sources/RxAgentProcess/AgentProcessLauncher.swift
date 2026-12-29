#if os(macOS) || os(Linux)
import Foundation

/// Lets a headless host supervise a turn or wrap its command in a container.
/// The supplied environment is complete. A host must never silently fall back
/// to an unconfined process when isolation fails.
public struct AgentProcessLauncher: Sendable {
    public typealias Launch = @Sendable (String, [String], [String: String], String) throws -> ManagedProcess
    private let start: Launch

    public init(_ start: @escaping Launch) {
        self.start = start
    }

    public func launch(
        executable: String, arguments: [String], environment: [String: String], workingDirectory: String
    ) throws -> ManagedProcess {
        try start(executable, arguments, environment, workingDirectory)
    }

    public static let standard = AgentProcessLauncher { executable, arguments, environment, directory in
        try ManagedProcess.launch(
            executable: executable, arguments: arguments, environment: environment, workingDirectory: directory
        )
    }
}
#endif
