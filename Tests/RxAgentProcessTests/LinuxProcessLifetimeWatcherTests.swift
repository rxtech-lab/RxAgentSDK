#if os(Linux)
import Foundation
import Glibc
import Testing
@testable import RxAgentProcess

struct LinuxProcessLifetimeWatcherTests {
    @Test("A job stops when its host exits without running cleanup")
    func abruptHostExit() async throws {
        let result = try await #require(processExitsWith: .success, observing: [\.standardOutputContent]) {
            let child = try ManagedProcess.launch(
                executable: "/bin/sleep", arguments: ["10"], environment: [:], workingDirectory: "/"
            )
            try FileHandle.standardOutput.write(contentsOf: Data("\(child.pid)\n".utf8))
            _exit(0)
        }
        let output = String(decoding: result.standardOutputContent, as: UTF8.self)
        let pid = try #require(Int32(output.trimmingCharacters(in: .whitespacesAndNewlines)))
        // Container init may not immediately reap an orphaned zombie.
        for _ in 0..<100 {
            guard let stat = try? String(contentsOfFile: "/proc/\(pid)/stat", encoding: .utf8),
                  !stat.contains(") Z ") else { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        Issue.record("The managed child was still alive two seconds after host exit.")
    }

    @Test("A watcher refuses a process it does not own")
    func rejectsCurrentProcess() {
        #expect(throws: POSIXError(.EINVAL)) {
            try ProcessLifetimeWatcher.watch(child: getpid())
        }
    }
}
#endif
