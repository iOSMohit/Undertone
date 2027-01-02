import Foundation
import RecorderCore

/// Uploads with a background `URLSession`. iOS does the sending in its own process, so it carries on
/// while the app is suspended or after iOS has closed it, and waits by itself for a network.
///
/// The server has to accept `PUT <address>/chunks/<session>/<sha256>/<name>` and answer with the
/// `X-Content-SHA256` of what it stored. Sending the same one again must change nothing.
final class BackgroundUploader: NSObject, UploadTransport, @unchecked Sendable {
    /// Always the same, because iOS uses it to give the uploads back to the app after a relaunch.
    static let sessionID = "com.iosmohit.Undertone.uploads"
    static let hashHeader = "X-Content-SHA256"

    private let server: URL
    private let configuration: URLSessionConfiguration
    /// Called after iOS has delivered everything that happened while the app was away.
    private let caughtUp: @Sendable () -> Void
    private let lock = NSLock()
    private var session: URLSession?
    private var closed: (@Sendable () -> Void)?
    private var tasks: [Transfer: URLSessionTask] = [:]
    private var finished: (@Sendable (Transfer, UploadOutcome) -> Void)?

    /// Only tests pass a configuration.
    init(server: URL, configuration: URLSessionConfiguration = .background(withIdentifier: sessionID),
         caughtUp: @escaping @Sendable () -> Void = {}) {
        self.server = server
        self.configuration = configuration
        self.caughtUp = caughtUp
    }

    func connect(finished: @escaping @Sendable (Transfer, UploadOutcome) -> Void,
                 underWay: @escaping @Sendable (Set<Transfer>) -> Void) {
        // Creating the session starts the delivery of old results, so be ready for them first.
        lock.withLock { self.finished = finished }
        let session = URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
        lock.withLock { self.session = session }
        session.getAllTasks { [self] all in
            var found: Set<Transfer> = []
            // Finished ones too: if they are still listed, their result is on its way.
            for task in all {
                // Left over from another server's address, or from an older version of the app.
                guard let transfer = transfer(of: task) else { task.cancel(); continue }
                found.insert(transfer)
                lock.withLock { tasks[transfer] = task }
            }
            underWay(found)
        }
    }

    func start(_ transfer: Transfer, file: URL, notBefore: Date?) {
        guard let session = lock.withLock({ session }) else { return }
        var request = URLRequest(url: address(of: transfer.chunk))
        request.httpMethod = "PUT"
        request.setValue("audio/mp4", forHTTPHeaderField: "Content-Type")
        request.setValue(transfer.chunk.sha256, forHTTPHeaderField: Self.hashHeader)
        let task = session.uploadTask(with: request, fromFile: file)
        task.taskDescription = (try? JSONEncoder().encode(transfer)).map { String(decoding: $0, as: UTF8.self) }
        // iOS keeps this time too, so a retry doesn't need the app to be running.
        task.earliestBeginDate = notBefore
        if let size = try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize {
            task.countOfBytesClientExpectsToSend = Int64(size) + 1000
        }
        lock.withLock { tasks[transfer] = task }
        task.resume()
    }

    func cancel(_ transfer: Transfer) {
        lock.withLock { tasks.removeValue(forKey: transfer) }?.cancel()
    }

    var sending: Set<Transfer> {
        lock.withLock { Set(tasks.filter { $0.value.state == .running && $0.value.countOfBytesSent > 0 }.keys) }
    }

    /// Call when this uploader is no longer used. Another one can only use the same ID after `done`.
    func close(then done: @escaping @Sendable () -> Void) {
        let session = lock.withLock {
            closed = done
            return self.session
        }
        if let session { session.invalidateAndCancel() } else { done() }
    }

    private func address(of chunk: Chunk) -> URL {
        server.appending(components: "chunks", chunk.file.session, chunk.sha256, chunk.file.name)
    }

    /// Nil if the task isn't one of this uploader's.
    private func transfer(of task: URLSessionTask) -> Transfer? {
        guard let text = task.taskDescription,
              let transfer = try? JSONDecoder().decode(Transfer.self, from: Data(text.utf8)),
              task.originalRequest?.url == address(of: transfer.chunk) else { return nil }
        return transfer
    }

    static func outcome(of error: Error) -> UploadOutcome {
        let error = error as NSError
        let forceQuit = error.domain == NSURLErrorDomain && error.code == NSURLErrorCancelled
            && error.userInfo[NSURLErrorBackgroundTaskCancelledReasonKey] as? Int == NSURLErrorCancelledReasonUserForceQuitApplication
        return forceQuit ? .interrupted : .failed(error.localizedDescription)
    }
}

extension BackgroundUploader: URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let transfer = transfer(of: task) else { return }
        let finished = lock.withLock {
            tasks[transfer] = nil
            return self.finished
        }
        let outcome: UploadOutcome
        if let error {
            outcome = Self.outcome(of: error)
        } else if let response = task.response as? HTTPURLResponse {
            outcome = UploadOutcome(status: response.statusCode,
                                    storedHash: response.value(forHTTPHeaderField: Self.hashHeader),
                                    retryAfter: response.value(forHTTPHeaderField: "Retry-After"), expected: transfer.chunk)
        } else {
            outcome = .failed("no answer from the server")
        }
        finished?(transfer, outcome)
    }

    func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) { caughtUp() }

    func urlSession(_ session: URLSession, didBecomeInvalidWithError error: Error?) {
        lock.withLock { closed }?()
    }
}
