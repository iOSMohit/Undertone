import Foundation

/// Stands in for a server, inside the app. It can go offline, be slow and fail in different ways.
///
/// Its uploads run in the app itself, so they stop when iOS suspends or kills the app. That makes it
/// good for showing retries and picking up after a relaunch, but not for testing background uploads.
public final class FakeServer: UploadTransport, @unchecked Sendable {
    public enum Mode: String, CaseIterable, Sendable {
        case working, offline, slow, failing
        /// Stores the file, but the answer never arrives. The app has to send it again.
        case losingReplies
        /// Asks the app to wait.
        case busy
        case rejecting
    }

    /// What it has, which is kept on disk so it survives the app being killed.
    public struct Contents: Codable, Equatable, Sendable {
        public fileprivate(set) var keys: Set<String> = []
        /// Files it already had and didn't store again.
        public fileprivate(set) var repeats = 0
    }

    private let storage: URL
    private let sha256: @Sendable (URL) throws -> String
    private let slowness: Double
    private let busyWait: Double
    private let queue = DispatchQueue(label: "fake server", qos: .utility)
    private let lock = NSLock()
    private var currentMode: Mode
    private var contents: Contents
    private var underWay: Set<Transfer> = []
    private var travelling: Set<Transfer> = []
    private var finished: (@Sendable (Transfer, UploadOutcome) -> Void)?

    public init(storage: URL, mode: Mode = .working, slowness: Double = 10, busyWait: Double = 60,
                sha256: @escaping @Sendable (URL) throws -> String) {
        self.storage = storage
        self.sha256 = sha256
        self.slowness = slowness
        self.busyWait = busyWait
        currentMode = mode
        contents = (try? JSONDecoder().decode(Contents.self, from: Data(contentsOf: storage))) ?? Contents()
    }

    public var mode: Mode {
        get { lock.withLock { currentMode } }
        set { lock.withLock { currentMode = newValue } }
    }

    public var stored: Contents { lock.withLock { contents } }

    public func connect(finished: @escaping @Sendable (Transfer, UploadOutcome) -> Void,
                        underWay: @escaping @Sendable (Set<Transfer>) -> Void) {
        underWay(lock.withLock {
            self.finished = finished
            return self.underWay
        })
    }

    public func start(_ transfer: Transfer, file: URL, notBefore: Date?) {
        lock.withLock { _ = underWay.insert(transfer) }
        let wait = max(0, notBefore?.timeIntervalSinceNow ?? 0)
        queue.asyncAfter(deadline: .now() + wait) { [self] in
            let travel = mode == .slow ? slowness : 0
            lock.withLock { if underWay.contains(transfer) { travelling.insert(transfer) } }
            queue.asyncAfter(deadline: .now() + travel) { [self] in arrive(transfer, file) }
        }
    }

    public func cancel(_ transfer: Transfer) {
        lock.withLock { _ = forget(transfer) }
    }

    public var sending: Set<Transfer> { lock.withLock { travelling } }

    /// Returns false if it was already forgotten. Call with the lock held.
    private func forget(_ transfer: Transfer) -> Bool {
        travelling.remove(transfer)
        return underWay.remove(transfer) != nil
    }

    private func arrive(_ transfer: Transfer, _ file: URL) {
        guard lock.withLock({ underWay.contains(transfer) }) else { return }
        let outcome = receive(transfer.chunk, file)
        let report = lock.withLock { forget(transfer) ? finished : nil }
        report?(transfer, outcome)
    }

    private func receive(_ chunk: Chunk, _ file: URL) -> UploadOutcome {
        switch mode {
        case .offline: return .failed("offline")
        case .failing: return answer(503, chunk)
        case .busy: return answer(429, chunk, retryAfter: busyWait)
        case .rejecting: return answer(400, chunk)
        case .working, .slow:
            return store(chunk, file)
        case .losingReplies:
            let outcome = store(chunk, file)
            return outcome == .stored ? .failed("the connection was lost") : outcome
        }
    }

    private func store(_ chunk: Chunk, _ file: URL) -> UploadOutcome {
        guard let hash = try? sha256(file) else { return .fileMissing }
        guard hash == chunk.sha256 else { return answer(422, chunk) }
        lock.withLock {
            if !contents.keys.insert(chunk.key).inserted { contents.repeats += 1 }
            try? FileManager.default.createDirectory(at: storage.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? JSONEncoder().encode(contents).write(to: storage, options: .atomic)
        }
        return answer(200, chunk)
    }

    /// Goes through the same rules as a real server's answer.
    private func answer(_ status: Int, _ chunk: Chunk, retryAfter: Double? = nil) -> UploadOutcome {
        UploadOutcome(status: status, storedHash: chunk.sha256, retryAfter: retryAfter.map { String($0) }, expected: chunk)
    }
}
