#if os(macOS) || os(Linux)
import Foundation

/// A spawned agent child process: its pipes, its descendant bookkeeping, and
/// its shutdown cascade.
///
/// RxCode duplicated this logic three times — once per backend, each with
/// slightly different signal handling. One implementation, used by all three
/// clients, is the main structural win of the extraction.
public actor ManagedProcess {
    public nonisolated let pid: pid_t
    /// Session id captured at spawn, while the root is definitely alive.
    /// `getsid` on a reaped pid returns -1, so it cannot be read later.
    public let sid: pid_t

    private let stdinHandle: FileHandle
    private let inputLock = NSLock()
    private let maximumLineBytes: Int?
    private let stdoutHandle: FileHandle
    private let stderrHandle: FileHandle

    private var stderrBuffer = ""
    private var trackedDescendants: Set<pid_t> = []
    private var descendantTracker: Task<Void, Never>?
    private var hasTerminated = false
    private var hasCleanedUp = false
    private var exitContinuations: [CheckedContinuation<Int32, Never>] = []
    private var exitStatus: Int32?

    // MARK: - Launch

    public static func launch(
        executable: String,
        arguments: [String],
        environment: [String: String],
        workingDirectory: String,
        watchParentLifetime: Bool = true,
        maximumLineBytes: Int? = nil
    ) throws -> ManagedProcess {
        let stdin = Pipe()
        let stdout = Pipe()
        let stderr = Pipe()
        #if os(macOS)
        // A provider may close stdin while a permission response is in flight.
        guard fcntl(stdin.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        #endif

        let pid = try ProcessSpawner.spawnInNewSession(
            executable: executable,
            arguments: arguments,
            environment: environment,
            workingDirectory: workingDirectory,
            stdinReadFD: stdin.fileHandleForReading.fileDescriptor,
            stdoutWriteFD: stdout.fileHandleForWriting.fileDescriptor,
            stderrWriteFD: stderr.fileHandleForWriting.fileDescriptor,
            closeInChild: [
                stdin.fileHandleForWriting.fileDescriptor,
                stdout.fileHandleForReading.fileDescriptor,
                stderr.fileHandleForReading.fileDescriptor,
            ]
        )

        // The parent must release the child's ends or EOF never propagates.
        try? stdin.fileHandleForReading.close()
        try? stdout.fileHandleForWriting.close()
        try? stderr.fileHandleForWriting.close()

        if watchParentLifetime {
            _ = try? ProcessLifetimeWatcher.watch(child: pid)
        }

        let process = ManagedProcess(
            pid: pid,
            stdinHandle: stdin.fileHandleForWriting,
            stdoutHandle: stdout.fileHandleForReading,
            stderrHandle: stderr.fileHandleForReading,
            maximumLineBytes: maximumLineBytes
        )
        process.startExitWatcher()
        Task { await process.start() }
        return process
    }

    private init(
        pid: pid_t,
        stdinHandle: FileHandle,
        stdoutHandle: FileHandle,
        stderrHandle: FileHandle,
        maximumLineBytes: Int?
    ) {
        self.pid = pid
        self.sid = getsid(pid)
        self.stdinHandle = stdinHandle
        self.maximumLineBytes = maximumLineBytes
        self.stdoutHandle = stdoutHandle
        self.stderrHandle = stderrHandle
    }

    private func start() {
        guard !hasCleanedUp else { return }
        startDescendantTracker()
        startStderrReader()
    }

    // MARK: - I/O

    /// Lines from the child's stdout. Call once — the underlying handle has a
    /// single readability handler.
    public nonisolated func stdoutLines() -> AsyncStream<String> {
        LineReader.lines(from: stdoutHandle, maximumLineBytes: maximumLineBytes) { [pid] in
            ProcessSpawner.signal(SIGKILL, pgid: pid, escapees: [])
        }
    }

    /// JSON-RPC requests and concurrent replies share stdin. Keep a multi-write
    /// frame together and keep its descriptor valid until the last byte is sent.
    public nonisolated func write(jsonLine object: Any) throws {
        try inputLock.withLock { try LineReader.writeJSONLine(object, to: stdinHandle) }
    }

    public nonisolated func write(line: String) throws {
        try inputLock.withLock { try LineReader.writeLine(line, to: stdinHandle) }
    }

    /// Close stdin so a CLI reading `--input-format stream-json` knows the turn
    /// is over and can flush and exit.
    public nonisolated func closeStdin() {
        inputLock.withLock { try? stdinHandle.close() }
    }

    public func collectedStderr() -> String {
        stderrBuffer.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func startStderrReader() {
        stderrHandle.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard !data.isEmpty else {
                handle.readabilityHandler = nil
                return
            }
            let text = String(decoding: data, as: UTF8.self)
            Task { await self?.appendStderr(text) }
        }
    }

    private func appendStderr(_ text: String) {
        // Bound the buffer: a chatty child shouldn't be able to grow this without limit.
        stderrBuffer += text
        if stderrBuffer.count > 64_000 {
            stderrBuffer = String(stderrBuffer.suffix(32_000))
        }
    }

    // MARK: - Exit

    /// `waitpid` blocks until the child exits, so it must run on a dedicated
    /// OS thread rather than the cooperative pool or a shared dispatch queue.
    /// On Linux, `libdispatch` uses a small fixed-size worker pool, so parking
    /// indefinite `waitpid` calls on `blockingQueue` starves exit notifications,
    /// stdout readers, and descendant snapshots when several processes run at once.
    private nonisolated func startExitWatcher() {
        let pid = pid
        Self.detachBlockingThread { [weak self] in
            var status: Int32 = 0
            var result: pid_t = 0
            repeat {
                result = waitpid(pid, &status, 0)
            } while result < 0 && errno == EINTR
            Task { await self?.recordExit(status: status) }
        }
    }

    /// Spawn a dedicated detached OS thread for indefinite blocking POSIX calls
    /// (`waitpid`, pipe reads) that must never occupy the bounded dispatch pool.
    static func detachBlockingThread(_ work: @escaping @Sendable () -> Void) {
        Thread.detachNewThread(work)
    }

    /// Somewhere to park short-lived, bounded blocking POSIX calls (`ps`, one-shot commands).
    static let blockingQueue = DispatchQueue(
        label: "rxagent.process.blocking",
        qos: .utility,
        attributes: .concurrent
    )

    private func recordExit(status: Int32) {
        guard exitStatus == nil else { return }
        let code = (status & 0x7F) == 0 ? (status >> 8) & 0xFF : status & 0x7F
        exitStatus = code
        for continuation in exitContinuations { continuation.resume(returning: code) }
        exitContinuations.removeAll()
        descendantTracker?.cancel()
        descendantTracker = nil
    }

    /// Await the child's exit code.
    public func waitForExit() async -> Int32 {
        if let exitStatus { return exitStatus }
        return await withCheckedContinuation { continuation in
            exitContinuations.append(continuation)
        }
    }

    public var isRunning: Bool { exitStatus == nil }

    // MARK: - Descendant tracking

    /// Poll for descendants and accumulate them.
    ///
    /// The accumulated set is the safety net for a child that exists as a
    /// findable descendant only briefly before detaching itself with
    /// `setsid`/`setpgid` and getting reparented out of reach. 500 ms is short
    /// enough to catch those transient ppid links and cheap enough (~5 ms per
    /// `ps`) not to register on a CPU graph.
    private func startDescendantTracker() {
        let root = pid
        let sid = sid
        descendantTracker = Task.detached { [weak self] in
            while !Task.isCancelled {
                // `descendantPIDs` shells out to `ps` and waits for it, so it
                // runs off the cooperative pool.
                let pids = await ProcessSpawner.descendantPIDsAsync(of: root, sid: sid)
                if !pids.isEmpty {
                    await self?.mergeDescendants(pids)
                }
                try? await Task.sleep(for: .milliseconds(500))
            }
        }
    }

    private func mergeDescendants(_ pids: [pid_t]) {
        trackedDescendants.formUnion(pids)
    }

    /// Live descendants: everything ever seen, plus a fresh snapshot.
    private func allKnownDescendants() async -> [pid_t] {
        let fresh = await ProcessSpawner.descendantPIDsAsync(of: pid, sid: sid)
        var union = trackedDescendants
        union.formUnion(fresh)
        return ProcessSpawner.liveOnly(union)
    }

    private func recordAndFilterNewLiveDescendants(_ pids: [pid_t]) -> [pid_t] {
        let unseen = pids.filter { !trackedDescendants.contains($0) }
        trackedDescendants.formUnion(pids)
        return ProcessSpawner.liveOnly(unseen)
    }

    // MARK: - Shutdown

    /// User-initiated stop: SIGINT the group, then SIGKILL anything left after
    /// the grace period.
    public func interrupt(graceSeconds: Double = 5.0) {
        signalAndEscalate(first: SIGINT, graceSeconds: graceSeconds)
    }

    /// Turn-finished sweep: SIGTERM, then SIGKILL. Guarantees no subagent
    /// outlives the parent CLI.
    public func terminate(graceSeconds: Double = 1.5) {
        signalAndEscalate(first: SIGTERM, graceSeconds: graceSeconds)
    }

    private func signalAndEscalate(first: Int32, graceSeconds: Double) {
        guard !hasTerminated else { return }
        hasTerminated = true

        let deadline = ContinuousClock.now + .seconds(graceSeconds)
        ProcessSpawner.signal(first, pgid: pid, escapees: ProcessSpawner.liveOnly(trackedDescendants))

        // Strong on purpose: the caller usually drops its last reference right
        // after signalling, and a weak capture would let the SIGKILL fallback
        // silently vanish — leaving a child that ignored the first signal, and
        // just saw stdin close, free to finish its turn in the background.
        Task {
            let fresh = await ProcessSpawner.descendantPIDsAsync(of: self.pid, sid: self.sid)
            let unseen = self.recordAndFilterNewLiveDescendants(fresh)
            for pid in unseen { kill(pid, first) }

            try? await Task.sleep(until: deadline)
            // Re-snapshot: this catches anything that appeared during the grace
            // window, and by now the root may be reaped — the accumulated set is
            // the only way to reach session-escaped, reparented children.
            let remaining = await self.allKnownDescendants()
            ProcessSpawner.signal(SIGKILL, pgid: self.pid, escapees: remaining)
            self.cleanUpHandles()
        }
    }

    private func cleanUpHandles() {
        hasCleanedUp = true
        descendantTracker?.cancel()
        descendantTracker = nil
        stdoutHandle.readabilityHandler = nil
        stderrHandle.readabilityHandler = nil
        closeStdin()
    }
}
#endif
