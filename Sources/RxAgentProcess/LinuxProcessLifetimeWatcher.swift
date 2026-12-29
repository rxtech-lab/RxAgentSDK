#if os(Linux)
import CRxAgentProcess
import Foundation
import Glibc

enum ProcessLifetimeWatcher {
    /// Reap the independent watcher when the provider exits normally.
    static func watch(child: pid_t) throws {
        var pid: pid_t = 0
        let result = rxagent_watch(child, &pid)
        guard result == 0 else { throw POSIXError(POSIXErrorCode(rawValue: result) ?? .EIO) }
        guard pid > 0 else { return }
        ManagedProcess.detachBlockingThread { [pid] in
            while waitpid(pid, nil, 0) < 0 && errno == EINTR {}
        }
    }
}
#endif
