import Foundation

/// A finished audio file, named by its session and not by its full path, because iOS can move the
/// app's folder between launches.
public struct RecordedFile: Codable, Hashable, Sendable {
    public let session: String
    public let name: String

    public init(session: String, name: String) {
        self.session = session
        self.name = name
    }
}

/// What is uploaded: a file and its contents. The server keeps one copy for each `key`. The key is
/// worked out from the file alone, so it stays the same after a retry, a relaunch, or losing the queue.
public struct Chunk: Codable, Hashable, Sendable {
    public let file: RecordedFile
    public let sha256: String
    public var key: String { "\(file.session)/\(sha256)/\(file.name)" }

    public init(file: RecordedFile, sha256: String) {
        self.file = file
        self.sha256 = sha256
    }
}

/// One attempt to upload a chunk. The number tells a late result from the current one.
public struct Transfer: Codable, Hashable, Sendable {
    public let chunk: Chunk
    public let attempt: Int

    public init(chunk: Chunk, attempt: Int) {
        self.chunk = chunk
        self.attempt = attempt
    }
}

public enum UploadOutcome: Equatable, Sendable {
    case stored
    /// Worth trying again. `retryAfter` is in seconds, if the server asked for a wait.
    case failed(String, retryAfter: Double? = nil)
    /// The app was force quit, which says nothing about the server.
    case interrupted
    /// Sending the same file again would get the same answer.
    case rejected(String)
    case fileMissing

    /// Reads the server's answer. It has to send back the hash of what it stored: a Wi-Fi login page
    /// can answer 200 too.
    public init(status: Int, storedHash: String?, retryAfter: String?, expected: Chunk) {
        switch status {
        case 200..<300:
            self = storedHash?.lowercased() == expected.sha256.lowercased()
                ? .stored : .failed("the server didn't confirm the file")
        case 408, 425, 429, 500...:
            self = .failed("server error \(status)", retryAfter: retryAfter.flatMap(Double.init).map { max(0, $0) })
        default:
            self = .rejected("server error \(status)")
        }
    }
}

/// Waits twice as long after each failure, up to a limit.
public struct Backoff: Sendable {
    public var first: Double
    public var longest: Double

    public init(first: Double = 10, longest: Double = 3600) {
        self.first = first
        self.longest = longest
    }

    /// `jitter` is from 0 to 1, and takes off up to half. It stops many phones from all returning at
    /// the same moment after the server has been down.
    public func delay(failures: Int, jitter: Double) -> Double {
        let full = min(longest, first * pow(2, Double(max(0, failures - 1))))
        return full * (1 - jitter / 2)
    }
}

/// Decides what to upload and when to try again. Like `RecoveryPolicy` it only makes decisions, so
/// every rule can be tested without a phone or a network.
///
/// There are no timers. A retry is handed over at once with the earliest time it may start, and iOS
/// keeps that time even if the app is suspended or killed.
public struct UploadQueue: Sendable {
    public enum State: String, Codable, Sendable {
        /// Handed over. It may be uploading, or waiting for a network or for `notBefore`.
        case pending
        case stored
        /// The server refused it. The file stays on the phone, and the user can try again.
        case rejected
    }

    public struct Item: Codable, Equatable, Sendable {
        public let chunk: Chunk
        public fileprivate(set) var state = State.pending
        public fileprivate(set) var attempt = 1
        public fileprivate(set) var failures = 0
        public fileprivate(set) var notBefore: Date?
        /// Whether `notBefore` came from the server, which means it mustn't be cut short.
        public fileprivate(set) var serverAskedToWait = false
        public fileprivate(set) var lastProblem: String?
        /// The attempt that the last launch gave up on, because iOS no longer listed it. Its result may
        /// still be on its way.
        fileprivate var replacedAtLaunch: Int?

        public var transfer: Transfer { Transfer(chunk: chunk, attempt: attempt) }
    }

    public enum Event: Equatable, Sendable {
        case added([Chunk])
        /// Sent once at launch, with the attempts that are still under way.
        case launched(underWay: Set<Transfer>)
        case finished(Transfer, UploadOutcome)
        /// The app was opened, or the user tapped the button, which also tries rejected files. Uploads
        /// that are already `sending` are left alone.
        case retryNow(includingRejected: Bool, sending: Set<Transfer>)
        /// The files were deleted from the phone.
        case removed([Chunk])
    }

    public enum Action: Equatable, Sendable {
        case start(Transfer, notBefore: Date?)
        case cancel(Transfer)
    }

    /// The longest wait a server can ask for.
    static let longestWait = 86_400.0

    public private(set) var items: [Item]
    private let backoff: Backoff
    private let jitter: @Sendable () -> Double

    public init(items: [Item] = [], backoff: Backoff = Backoff(),
                jitter: @escaping @Sendable () -> Double = { .random(in: 0...1) }) {
        self.items = items
        self.backoff = backoff
        self.jitter = jitter
    }

    public mutating func handle(_ event: Event, at now: Date) -> [Action] {
        switch event {
        case .added(let chunks):
            var known = Set(items.map(\.chunk))
            return chunks.filter { known.insert($0).inserted }.map { chunk in
                let item = Item(chunk: chunk)
                items.append(item)
                return .start(item.transfer, notBefore: nil)
            }
        case .launched(let underWay):
            return launched(underWay, now)
        case .finished(let transfer, let outcome):
            guard let index = items.firstIndex(where: { $0.chunk == transfer.chunk }) else { return [] }
            return finished(index, transfer, outcome, now)
        case .retryNow(let includingRejected, let sending):
            return items.indices.flatMap { retryNow($0, includingRejected, sending, now) }
        case .removed(let chunks):
            let gone = Set(chunks)
            let cancelled = items.filter { gone.contains($0.chunk) && $0.state == .pending }
            items.removeAll { gone.contains($0.chunk) }
            return cancelled.map { .cancel($0.transfer) }
        }
    }

    private mutating func launched(_ underWay: Set<Transfer>, _ now: Date) -> [Action] {
        let wanted = Set(items.filter { $0.state == .pending }.map(\.transfer))
        var actions: [Action] = underWay.subtracting(wanted).map { .cancel($0) }
        for index in items.indices where items[index].state == .pending && !underWay.contains(items[index].transfer) {
            // The date was saved using the time of day, which the user can change.
            let latest = now.addingTimeInterval(Self.longestWait)
            let lost = items[index].attempt
            actions.append(start(index, notBefore: items[index].notBefore.map { min($0, latest) }))
            items[index].replacedAtLaunch = lost
        }
        return actions
    }

    private mutating func finished(_ index: Int, _ transfer: Transfer, _ outcome: UploadOutcome, _ now: Date) -> [Action] {
        let current = items[index]
        if outcome == .stored {
            // Any attempt will do, even one that was given up on.
            guard current.state != .stored else { return [] }
            items[index].state = .stored
            items[index].notBefore = nil
            items[index].lastProblem = nil
            return current.state == .pending && current.attempt != transfer.attempt ? [.cancel(current.transfer)] : []
        }
        guard current.state == .pending else { return [] }
        if current.attempt == transfer.attempt { return failed(index, outcome, now) }
        // iOS can report a failure just after a launch has replaced that attempt. It still counts, or
        // every relaunch would skip the wait.
        if current.replacedAtLaunch == transfer.attempt, outcome != .interrupted {
            return [.cancel(current.transfer)] + failed(index, outcome, now)
        }
        // Any other old attempt was given up on deliberately.
        return []
    }

    private mutating func failed(_ index: Int, _ outcome: UploadOutcome, _ now: Date) -> [Action] {
        switch outcome {
        case .stored:
            return []
        case .failed(let problem, let retryAfter):
            items[index].failures += 1
            items[index].lastProblem = problem
            let wait = backoff.delay(failures: items[index].failures, jitter: jitter())
            let asked = min(retryAfter ?? 0, Self.longestWait)
            return [start(index, notBefore: now.addingTimeInterval(max(wait, asked)), serverAsked: asked > wait)]
        case .interrupted:
            return [start(index, notBefore: nil)]
        case .rejected(let problem):
            items[index].state = .rejected
            items[index].notBefore = nil
            items[index].lastProblem = problem
            return []
        case .fileMissing:
            items.remove(at: index)
            return []
        }
    }

    /// Also restarts uploads that were never tried. iOS can hold back what is handed over in the
    /// background, so handing it over while the app is open gives it a better chance.
    private mutating func retryNow(_ index: Int, _ includingRejected: Bool, _ sending: Set<Transfer>, _ now: Date) -> [Action] {
        let item = items[index]
        switch item.state {
        case .stored:
            return []
        case .rejected:
            return includingRejected ? [start(index, notBefore: nil)] : []
        case .pending:
            let mustWait = item.serverAskedToWait && item.notBefore.map { $0 > now } == true
            guard !mustWait, !sending.contains(item.transfer) else { return [] }
            return [.cancel(item.transfer), start(index, notBefore: nil)]
        }
    }

    /// Always a new attempt, so that whatever happened to the last one can be ignored.
    private mutating func start(_ index: Int, notBefore: Date?, serverAsked: Bool? = nil) -> Action {
        items[index].state = .pending
        items[index].attempt += 1
        items[index].replacedAtLaunch = nil
        items[index].serverAskedToWait = notBefore != nil && (serverAsked ?? items[index].serverAskedToWait)
        items[index].notBefore = notBefore
        return .start(items[index].transfer, notBefore: notBefore)
    }
}
