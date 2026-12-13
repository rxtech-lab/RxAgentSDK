#if os(macOS)
import Darwin
@preconcurrency import Dispatch
import Foundation
import Synchronization

/// Keeps an independent reader on a private pipe so even SIGKILL of the host
/// process tears down owned agent children and their process groups.
public enum ProcessLifetimeWatcher {
    private static let watchers = Mutex<Set<pid_t>>([])

    public static func isWatcher(_ pid: pid_t) -> Bool {
        watchers.withLock { $0.contains(pid) }
    }

    @discardableResult
    public static func watch(child pid: pid_t) throws -> Process? {
        guard pid > 1, pid != getpid() else { throw POSIXError(.EINVAL) }
        var child = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &child, size) == size else {
            if kill(pid, 0) == -1, errno == ESRCH { return nil }
            throw POSIXError(.ESRCH)
        }
        guard child.pbi_ppid == UInt32(getpid()) else { throw POSIXError(.ECHILD) }

        let lifetime = Pipe()
        let writer = lifetime.fileHandleForWriting
        guard fcntl(writer.fileDescriptor, F_SETNOSIGPIPE, 1) == 0 else { throw POSIXError(.EIO) }
        let watcher = Process()
        watcher.executableURL = URL(fileURLWithPath: "/bin/sh")
        watcher.environment = ["LC_ALL": "C", "TZ": "UTC", "PATH": "/usr/bin:/bin"]
        watcher.standardInput = lifetime
        watcher.standardOutput = FileHandle.nullDevice
        watcher.standardError = FileHandle.nullDevice
        watcher.arguments = ["-c", """
        child=$1
        group=$2
        read -r _ && exit 0
        started=$(/bin/date -r "$3" '+%a %b %e %T %Y') || exit 0
        current=$(/bin/ps -p "$child" -o pgid=,lstart=) || exit 0
        set -- $group $started
        identity="$*"
        set -- $current
        [ "$*" = "$identity" ] || exit 0
        if [ "$group" = "$child" ]; then
            kill -KILL -- "-$child"
        else
            kill -KILL "$child"
        fi
        """, "rxagent-process-watch", String(pid), String(child.pbi_pgid), String(child.pbi_start_tvsec)]

        let exit = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: .global())
        exit.setEventHandler {
            try? writer.write(contentsOf: Data([0x0A]))
            try? writer.close()
        }
        watcher.terminationHandler = { process in
            watchers.withLock { _ = $0.remove(process.processIdentifier) }
            exit.cancel()
        }
        exit.activate()
        do {
            try watchers.withLock { ids in
                try watcher.run()
                ids.insert(watcher.processIdentifier)
            }
        } catch {
            exit.cancel()
            throw error
        }
        return watcher
    }
}
#endif
