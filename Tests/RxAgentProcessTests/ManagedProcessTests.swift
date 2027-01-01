#if os(macOS) || os(Linux)
#if os(Linux)
import Glibc
#endif
import Foundation
import Testing
@testable import RxAgentProcess

@Suite("ManagedProcess")
struct ManagedProcessTests {
    @Test("A failed JSON-RPC reply stops a peer that keeps stdout open")
    func brokenReplyPipe() async throws {
        let child = try ManagedProcess.launch(
            executable: "/bin/sh", arguments: ["-c", """
                exec 0<&-
                echo '{"id":1,"method":"session/request_permission"}'
                exec /bin/sleep 8
                """],
            environment: [:], workingDirectory: "/")
        let connection = JSONRPCConnection(process: child)
        await connection.start(onRequest: { _, _ in .success(.null) })
        #expect(await child.waitForExit() != 0)
        await connection.close()
    }

    @Test("Large fragmented lines preserve UTF-8, empty lines and the final partial line")
    func fragmentedLines() async throws {
        let pipe = Pipe()
        let large = String(repeating: "A", count: 1024 * 1024 - 1) + "🌙"
        let lines = LineReader.lines(from: pipe.fileHandleForReading, maximumLineBytes: large.utf8.count)
        let output = Data((large + "\n\nnext\nlast").utf8)
        let writer = pipe.fileHandleForWriting
        for start in stride(from: 0, to: output.count, by: 16 * 1024) {
            try writer.write(contentsOf: output[start..<min(start + 16 * 1024, output.count)])
        }
        try writer.close()
        var received: [String] = []
        for await line in lines { received.append(line) }
        #expect(received == [large, "", "next", "last"])
    }

    @Test("A supervised process cannot grow an unterminated line past the host limit")
    func lineLimit() async throws {
        let child = try ManagedProcess.launch(
            executable: "/bin/sh", arguments: ["-c", "printf 'ok\\n1234567'; sleep 5"],
            environment: ["PATH": "/usr/bin:/bin"], workingDirectory: "/",
            maximumLineBytes: 5)
        var received: [String] = []
        for await line in child.stdoutLines() { received.append(line) }
        #expect(received == ["ok"])
        #expect(await child.waitForExit() != 0)
    }


    @Test("Agent children start with SIGCHLD unblocked even on a masked worker")
    func childSignalMask() async throws {
        // Keep mask changes on one thread, with no suspension until restored.
        let process = try { () throws -> ManagedProcess in
            var blocked = sigset_t()
            sigemptyset(&blocked)
            sigaddset(&blocked, SIGCHLD)
            var previous = sigset_t()
            try #require(pthread_sigmask(SIG_BLOCK, &blocked, &previous) == 0)
            defer { pthread_sigmask(SIG_SETMASK, &previous, nil) }

            #if os(Linux)
            let process = try ManagedProcess.launch(
                executable: "/bin/sh",
                arguments: ["-c", """
                    while read -r key value; do
                        if [ "$key" = SigBlk: ]; then
                            [ "$value" = 0000000000000000 ]
                            exit $?
                        fi
                    done < /proc/self/status
                    exit 2
                    """],
                environment: ProcessInfo.processInfo.environment,
                workingDirectory: FileManager.default.temporaryDirectory.path
            )
            #else
            let process = try ManagedProcess.launch(
                executable: "/usr/bin/python3",
                arguments: ["-I", "-c", """
                    import signal, sys
                    sys.exit(int(signal.SIGCHLD in signal.pthread_sigmask(signal.SIG_BLOCK, [])))
                    """],
                environment: ProcessInfo.processInfo.environment,
                workingDirectory: FileManager.default.temporaryDirectory.path
            )
            #endif
            var current = sigset_t()
            #expect(pthread_sigmask(SIG_SETMASK, nil, &current) == 0)
            #expect(sigismember(&current, SIGCHLD) == 1)
            return process
        }()
        #expect(await process.waitForExit() == 0)
    }

    #if os(Linux)
    @Test("A broken pipe throws without changing the parent signal disposition")
    func closedPipe() throws {
        let pipe = Pipe()
        try pipe.fileHandleForReading.close()
        #expect(throws: POSIXError(.EPIPE)) {
            try LineReader.writeLine("test", to: pipe.fileHandleForWriting)
        }
    }

    @Test("A nonexistent job directory aborts the spawn")
    func missingDirectory() {
        #expect(throws: ProcessSpawnError.self) {
            _ = try ManagedProcess.launch(executable: "/bin/true", arguments: [],
                                          environment: [:], workingDirectory: "/missing-\(UUID())")
        }
    }
    #endif

    @Test("Spawns, streams stdout lines, and exits")
    func spawnAndRead() async throws {
        let process = try ManagedProcess.launch(
            executable: "/bin/sh",
            arguments: ["-c", "echo one; echo two; echo three"],
            environment: ProcessInfo.processInfo.environment,
            workingDirectory: "/tmp"
        )

        var lines: [String] = []
        for await line in process.stdoutLines() { lines.append(line) }

        #expect(lines == ["one", "two", "three"])
        #expect(await process.waitForExit() == 0)
    }

    @Test("Output written before subscription is drained through the unterminated final line")
    func finishedBeforeSubscription() async throws {
        let child = try ManagedProcess.launch(
            executable: "/bin/sh", arguments: ["-c", "printf 'first\\nlast'"],
            environment: [:], workingDirectory: FileManager.default.temporaryDirectory.path
        )
        #expect(await child.waitForExit() == 0)
        var lines: [String] = []
        for await line in child.stdoutLines() { lines.append(line) }
        #expect(lines == ["first", "last"])
    }

    @Test("Runs in the requested working directory")
    func workingDirectory() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appending(path: "rxagent-cwd-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let process = try ManagedProcess.launch(
            executable: "/bin/sh",
            arguments: ["-c", "pwd"],
            environment: ProcessInfo.processInfo.environment,
            workingDirectory: directory.path
        )

        var lines: [String] = []
        for await line in process.stdoutLines() { lines.append(line) }
        // /tmp is a symlink to /private/tmp on macOS.
        #expect(lines.first?.hasSuffix(directory.lastPathComponent) == true)
    }

    @Test("Echoes stdin back through stdout")
    func stdinRoundTrip() async throws {
        let process = try ManagedProcess.launch(
            executable: "/bin/cat",
            arguments: [],
            environment: ProcessInfo.processInfo.environment,
            workingDirectory: "/tmp"
        )

        try process.write(line: "hello")
        try process.write(line: "world")
        process.closeStdin()

        var lines: [String] = []
        for await line in process.stdoutLines() { lines.append(line) }
        #expect(lines == ["hello", "world"])
    }

    @Test("Captures stderr")
    func stderrCapture() async throws {
        let process = try ManagedProcess.launch(
            executable: "/bin/sh",
            arguments: ["-c", "echo boom 1>&2; echo fine"],
            environment: ProcessInfo.processInfo.environment,
            workingDirectory: "/tmp"
        )

        for await _ in process.stdoutLines() {}
        _ = await process.waitForExit()
        try? await Task.sleep(for: .milliseconds(200))
        #expect(await process.collectedStderr().contains("boom"))
    }

    @Test("Reports a non-zero exit code")
    func exitCode() async throws {
        let process = try ManagedProcess.launch(
            executable: "/bin/sh",
            arguments: ["-c", "exit 3"],
            environment: ProcessInfo.processInfo.environment,
            workingDirectory: "/tmp"
        )
        for await _ in process.stdoutLines() {}
        #expect(await process.waitForExit() == 3)
    }

    @Test("The child leads its own session, so killpg reaches its children")
    func newSession() async throws {
        let process = try ManagedProcess.launch(
            executable: "/bin/sh",
            arguments: ["-c", "sleep 30"],
            environment: ProcessInfo.processInfo.environment,
            workingDirectory: "/tmp"
        )
        // POSIX_SPAWN_SETSID makes sid == pgid == pid.
        #expect(await process.sid == process.pid)

        await process.terminate(graceSeconds: 0.2)
        let deadline = ContinuousClock.now + .seconds(3)
        while await process.isRunning, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(50))
        }
        #expect(await process.isRunning == false)
    }

    @Test("Many concurrent long-running processes do not starve exit watching or stdout streaming")
    func concurrentProcessesDoNotStarve() async throws {
        var longLived: [ManagedProcess] = []
        var readers: [Task<Void, Never>] = []
        do {
            for _ in 0..<12 {
                let proc = try ManagedProcess.launch(
                    executable: "/bin/sh",
                    arguments: ["-c", "sleep 30"],
                    environment: ProcessInfo.processInfo.environment,
                    workingDirectory: "/tmp"
                )
                longLived.append(proc)
                readers.append(Task {
                    for await _ in proc.stdoutLines() {}
                })
            }

            let probe = try ManagedProcess.launch(
                executable: "/bin/sh",
                arguments: ["-c", "echo ok"],
                environment: ProcessInfo.processInfo.environment,
                workingDirectory: "/tmp"
            )
            var lines: [String] = []
            for await line in probe.stdoutLines() { lines.append(line) }
            #expect(lines == ["ok"])
            #expect(await probe.waitForExit() == 0)
            #expect(await probe.isRunning == false)
        } catch {
            for proc in longLived { await proc.terminate(graceSeconds: 0.1) }
            for task in readers { task.cancel() }
            throw error
        }
        for proc in longLived { await proc.terminate(graceSeconds: 0.1) }
        for proc in longLived { _ = await proc.waitForExit() }
        for task in readers { task.cancel() }
    }

    @Test("interrupt stops a long-running child")
    func interrupt() async throws {
        let process = try ManagedProcess.launch(
            executable: "/bin/sh",
            arguments: ["-c", "sleep 30"],
            environment: ProcessInfo.processInfo.environment,
            workingDirectory: "/tmp"
        )
        await process.interrupt(graceSeconds: 0.2)
        let code = await process.waitForExit()
        #expect(code != 0)
    }

    @Test("SIGKILL still follows when the caller drops the process right after interrupting")
    func escalationSurvivesRelease() async throws {
        // Ignored signals survive exec, so neither the shell nor `sleep` will
        // die of the SIGINT — only the SIGKILL fallback can end it.
        var process: ManagedProcess? = try ManagedProcess.launch(
            executable: "/bin/sh",
            arguments: ["-c", "trap '' INT; sleep 30"],
            environment: ProcessInfo.processInfo.environment,
            workingDirectory: "/tmp"
        )
        let pid = process!.pid
        try? await Task.sleep(for: .milliseconds(100))
        await process?.interrupt(graceSeconds: 0.2)
        process = nil

        let deadline = ContinuousClock.now + .seconds(3)
        while kill(pid, 0) == 0, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(50))
        }
        #expect(kill(pid, 0) != 0)
    }
}

@Suite("ShellEnvironment")
struct ShellEnvironmentTests {

    @Test("Resolves a PATH that includes standard tool directories")
    func resolvesPath() async {
        let path = await ShellEnvironment.shared.resolvedPath()
        #expect(!path.isEmpty)
        #expect(path.contains("/usr/bin") || path.contains("/usr/local/bin") || path.contains("/opt/homebrew/bin"))
    }

    @Test("Finds a binary that exists and not one that doesn't")
    func findsBinaries() async {
        let found = await ShellEnvironment.shared.findBinary(named: "ls")
        #expect(found != nil)
        let missing = await ShellEnvironment.shared.findBinary(named: "definitely-not-a-real-binary-xyz")
        #expect(missing == nil)
    }
}
#endif
