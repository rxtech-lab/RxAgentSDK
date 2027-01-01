#if os(macOS) || os(Linux)
import Foundation
#if os(Linux)
import Glibc
import CRxAgentProcess
#endif

public enum LineReader {
    /// Stream newline-delimited lines from a file handle.
    ///
    /// Deliberately *not* `FileHandle.AsyncBytes.lines`. That iterator wedges
    /// when a second concurrent pipe reader is active — the case where one agent
    /// is mid-tool-call while another turn starts — leaving the second process's
    /// output sitting in the pipe, never waking the `for await`. Dispatch's
    /// readability source delivers each chunk on a per-handle queue that shares
    /// no global async state, so concurrent readers don't interfere.
    ///
    /// This is load-bearing, not a style preference. Do not "modernize" it.
    public static func lines(
        from handle: FileHandle, maximumLineBytes: Int? = nil,
        onOverflow: @escaping @Sendable () -> Void = {}
    ) -> AsyncStream<String> {
        AsyncStream { continuation in
            #if os(Linux)
            // A final pipe write can arrive with hangup, without a second
            // readability notification. Drain through EOF on a dedicated OS
            // thread so long-lived streams never starve `blockingQueue`.
            ManagedProcess.detachBlockingThread {
                var buffer = Data()
                defer { continuation.finish() }
                while true {
                    let chunk = handle.availableData
                    guard !chunk.isEmpty else {
                        flush(&buffer, to: continuation)
                        return
                    }
                    if !consume(chunk, buffer: &buffer, to: continuation,
                                limit: maximumLineBytes, onOverflow: onOverflow) { return }
                }
            }
            #else
            // Dispatch serializes this handler on a queue per file handle.
            nonisolated(unsafe) var buffer = Data()
            handle.readabilityHandler = { fileHandle in
                let chunk = fileHandle.availableData
                guard !chunk.isEmpty else {
                    flush(&buffer, to: continuation)
                    fileHandle.readabilityHandler = nil
                    continuation.finish()
                    return
                }
                if !consume(chunk, buffer: &buffer, to: continuation,
                            limit: maximumLineBytes, onOverflow: onOverflow) {
                    fileHandle.readabilityHandler = nil
                    continuation.finish()
                }
            }
            continuation.onTermination = { _ in handle.readabilityHandler = nil }
            #endif
        }
    }

    private static func consume(_ chunk: Data, buffer: inout Data,
                                to continuation: AsyncStream<String>.Continuation,
                                limit: Int?, onOverflow: () -> Void) -> Bool {
        // The buffered prefix has already been scanned. Search only the new
        // bytes, keeping partial UTF-8 sequences intact until the line ends.
        chunk.withUnsafeBytes { bytes in
            guard let base = bytes.baseAddress else { return true }
            var start = 0
            while start < bytes.count {
                let newline = memchr(base + start, 0x0A, bytes.count - start)
                let end = newline.map { base.distance(to: $0) } ?? bytes.count
                if let limit, buffer.count + (end - start) > limit {
                    onOverflow()
                    return false
                }
                buffer.append(contentsOf: bytes[start..<end])
                guard newline != nil else { break }
                let line = String(data: buffer, encoding: .utf8)
                buffer.removeAll(keepingCapacity: true)
                if let line, case .terminated = continuation.yield(line) { return false }
                start = end + 1
            }
            return true
        }
    }

    private static func flush(_ buffer: inout Data, to continuation: AsyncStream<String>.Continuation) {
        if !buffer.isEmpty, let line = String(data: buffer, encoding: .utf8) {
            continuation.yield(line)
        }
        buffer.removeAll(keepingCapacity: false)
    }

    /// Serialize a JSON value and write it as one NDJSON line.
    ///
    /// Uses the throwing `write(contentsOf:)` rather than the legacy `write(_:)`:
    /// the latter raises an Objective-C `NSFileHandleOperationException` on a
    /// broken pipe (the child died before we wrote), which Swift cannot catch
    /// and which would take down the host app instead of surfacing an error.
    public static func writeJSONLine(_ object: Any, to handle: FileHandle) throws {
        let data = try JSONSerialization.data(withJSONObject: object, options: [])
        try writeFrame(data, to: handle)
    }

    public static func writeLine(_ line: String, to handle: FileHandle) throws {
        guard let data = line.data(using: .utf8) else { return }
        try writeFrame(data, to: handle)
    }

    private static func writeFrame(_ bytes: Data, to handle: FileHandle) throws {
        var frame = bytes
        frame.append(0x0A)
        #if os(Linux)
        let result = frame.withUnsafeBytes { rxagent_write(handle.fileDescriptor, $0.baseAddress, $0.count) }
        guard result == 0 else { throw POSIXError(POSIXErrorCode(rawValue: result) ?? .EIO) }
        #else
        try handle.write(contentsOf: frame)
        #endif
    }
}
#endif
