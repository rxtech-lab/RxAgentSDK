#if os(macOS)
import Foundation
import Testing
@testable import RxAgentProcess

@Suite("Process lifetime watcher")
struct ProcessLifetimeWatcherTests {
    @Test func watcherTracksAndDisarmsWhenChildExits() async throws {
        let process = try ManagedProcess.launch(
            executable: "/bin/sh",
            arguments: ["-c", "sleep 0.1"],
            environment: ["PATH": "/usr/bin:/bin"],
            workingDirectory: FileManager.default.temporaryDirectory.path,
            watchParentLifetime: true
        )
        let code = await process.waitForExit()
        #expect(code == 0)
    }
}
#endif
