#if os(macOS)
import Foundation
import Synchronization

/// An isolated session delivers download delegate callbacks even when the host
/// has its own URLSession delegate. The caller owns the staging directory.
final class AgentArchiveTransfer: NSObject, URLSessionDownloadDelegate {
    typealias Report = @Sendable (_ bytes: Int64, _ total: Int64?, _ bytesPerSecond: Double?) -> Void

    private let file: URL
    private let report: Report?
    private let started = Date()
    private let lastReport = Mutex(Date.distantPast)
    private let completion: AsyncThrowingStream<Void, Error>.Continuation

    private init(file: URL, report: Report?, completion: AsyncThrowingStream<Void, Error>.Continuation) {
        self.file = file
        self.report = report
        self.completion = completion
    }

    static func download(
        _ url: URL, to file: URL, configuration: URLSessionConfiguration = .default, progress: Report? = nil
    ) async throws {
        try Task.checkCancellation()
        guard url.scheme == "https" else { throw URLError(.unsupportedURL) }
        let (events, completion) = AsyncThrowingStream<Void, Error>.makeStream()
        let delegate = AgentArchiveTransfer(file: file, report: progress, completion: completion)
        let session = URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        session.downloadTask(with: url).resume()
        // Cancelling the consumer ends iteration and cancels this transfer.
        for try await _ in events {}
        try Task.checkCancellation()
    }

    func urlSession(
        _ session: URLSession, task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        completionHandler(request.url?.scheme == "https" ? request : nil)
    }

    func urlSession(
        _ session: URLSession, downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64, totalBytesWritten bytes: Int64, totalBytesExpectedToWrite total: Int64
    ) {
        let now = Date()
        let send = lastReport.withLock { last in
            guard bytes == total || now.timeIntervalSince(last) >= 0.2 else { return false }
            last = now
            return true
        }
        if send { publish(bytes, total: total, at: now) }
    }

    private func publish(_ bytes: Int64, total: Int64, at now: Date) {
        let elapsed = now.timeIntervalSince(started)
        report?(bytes, total > 0 ? total : nil, elapsed > 0 ? Double(bytes) / elapsed : nil)
    }

    func urlSession(
        _ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL
    ) {
        guard (downloadTask.response as? HTTPURLResponse)?.statusCode == 200 else {
            completion.finish(throwing: URLError(.badServerResponse))
            return
        }
        do {
            try FileManager.default.moveItem(at: location, to: file)
            let size = try file.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
            publish(Int64(size), total: downloadTask.response?.expectedContentLength ?? -1, at: Date())
        } catch {
            completion.finish(throwing: error)
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        completion.finish(throwing: error)
    }
}
#endif
