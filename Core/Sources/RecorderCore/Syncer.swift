import Foundation

/// Sends files to a server. The app has two: one for a real server, using iOS background uploads,
/// and a fake one.
public protocol UploadTransport: AnyObject, Sendable {
    /// Called once, before anything else. `finished` also gets the results of uploads that ended
    /// while the app wasn't running. `underWay` is called once, with those that haven't ended.
    func connect(finished: @escaping @Sendable (Transfer, UploadOutcome) -> Void,
                 underWay: @escaping @Sendable (Set<Transfer>) -> Void)
    func start(_ transfer: Transfer, file: URL, notBefore: Date?)
    func cancel(_ transfer: Transfer)
    /// The uploads that have started sending, as far as is known.
    var sending: Set<Transfer> { get }
}

/// What the syncer needs to know about the recordings on this phone.
public struct Recordings: Sendable {
    var all: @Sendable () -> [RecordedFile]
    var url: @Sendable (RecordedFile) -> URL
    var isComplete: @Sendable (URL) -> Bool
    var sha256: @Sendable (URL) throws -> String

    /// `isComplete` is false for a file that is still being written, or was when the app was killed.
    public init(all: @escaping @Sendable () -> [RecordedFile], url: @escaping @Sendable (RecordedFile) -> URL,
                isComplete: @escaping @Sendable (URL) -> Bool, sha256: @escaping @Sendable (URL) throws -> String) {
        self.all = all
        self.url = url
        self.isComplete = isComplete
        self.sha256 = sha256
    }
}

/// Keeps the queue on disk and carries out what `UploadQueue` decides.
///
/// Every change is saved before it is acted on. Losing a change is still safe: at launch the queue is
/// compared with the recordings on the phone and the uploads under way, and the server ignores
/// anything it gets twice.
public final class Syncer: @unchecked Sendable {
    public struct Status: Equatable, Sendable {
        public var stored = 0
        public var pending = 0
        public var rejected = 0
        /// When the next waiting retry may start, if nothing can start before it.
        public var nextTry: Date?
        public var lastProblem: String?
        /// The queue couldn't be read or saved.
        public var storageProblem: String?
    }

    private let store: URL
    private let recordings: Recordings
    private let transport: UploadTransport
    private let backoff: Backoff
    /// Everything below is only touched here, except `published`.
    private let queue = DispatchQueue(label: "sync", qos: .utility)
    /// Nil until it has been read from disk.
    private var uploads: UploadQueue?
    private var stopped = false
    /// Started since launch, so the list of uploads under way may have missed them.
    private var startedHere: Set<Transfer> = []
    /// Whether the uploads under way at launch are known. Until then, trying again could cancel one
    /// that is nearly done.
    private var caughtUp = false
    /// Set if the app was opened before that. True if rejected files should be tried too.
    private var retryWhenCaughtUp: Bool?
    private var storageProblem: String?
    private let lock = NSLock()
    private var published = Status()

    public init(store: URL, recordings: Recordings, transport: UploadTransport, backoff: Backoff = Backoff()) {
        self.store = store
        self.recordings = recordings
        self.transport = transport
        self.backoff = backoff
    }

    public var status: Status { lock.withLock { published } }

    /// Call at every launch. Picks up where the last one stopped, and finds files it never queued.
    public func start() { queue.async { self.load() } }

    /// Call when a recording's file has been closed.
    public func add(_ file: RecordedFile) { queue.async { self.add([file]) } }

    /// Call when the app comes to the screen, or when the user asks.
    public func retryNow(includingRejected: Bool) {
        queue.async {
            if self.uploads == nil { self.load() }
            if self.caughtUp {
                self.handle(.retryNow(includingRejected: includingRejected, sending: self.transport.sending))
            } else {
                self.retryWhenCaughtUp = includingRejected || self.retryWhenCaughtUp == true
            }
        }
    }

    /// Call after a session's files have been deleted.
    public func removeDeletedFiles() { queue.async { self.removeMissing() } }

    /// Cancels everything under way, for example before changing the server.
    public func stop(then done: @escaping @Sendable () -> Void = {}) {
        queue.async {
            self.stopped = true
            for item in self.uploads?.items ?? [] where item.state == .pending { self.transport.cancel(item.transfer) }
            done()
        }
    }

    /// Calls back when everything reported so far has been handled and saved.
    public func whenSaved(_ done: @escaping @Sendable () -> Void) { queue.async(execute: done) }

    // MARK: On the queue

    private func load() {
        guard uploads == nil, !stopped else { return }
        do {
            uploads = UploadQueue(items: try Self.read(store), backoff: backoff)
            storageProblem = nil
        } catch {
            // After a restart nothing can be read until the phone is unlocked. Starting with an empty
            // queue would overwrite the real one, so leave it and try again when the app is opened.
            storageProblem = error.localizedDescription
            publish()
            return
        }
        removeMissing()
        transport.connect(finished: { [weak self] transfer, outcome in
            self?.queue.async { [weak self] in self?.handle(.finished(transfer, outcome)) }
        }, underWay: { [weak self] transfers in
            self?.queue.async { [weak self] in
                guard let self else { return }
                self.handle(.launched(underWay: transfers.union(self.startedHere)))
                // Those that could start at once don't need starting again.
                let fresh = (self.uploads?.items ?? []).filter { $0.notBefore == nil }.map(\.transfer)
                let startedNow = self.startedHere.intersection(fresh)
                self.startedHere = []
                self.caughtUp = true
                guard let includingRejected = self.retryWhenCaughtUp else { return }
                self.retryWhenCaughtUp = nil
                self.handle(.retryNow(includingRejected: includingRejected, sending: self.transport.sending.union(startedNow)))
            }
        })
        add(recordings.all())
    }

    private func add(_ files: [RecordedFile]) {
        guard let uploads else { return }
        let known = Set(uploads.items.map(\.chunk.file))
        let chunks = files.filter { !known.contains($0) }.compactMap { file -> Chunk? in
            let url = recordings.url(file)
            guard recordings.isComplete(url), let hash = try? recordings.sha256(url) else { return nil }
            return Chunk(file: file, sha256: hash)
        }
        if !chunks.isEmpty { handle(.added(chunks)) }
    }

    private func removeMissing() {
        guard let uploads else { return }
        let missing = uploads.items.map(\.chunk).filter { !exists($0) }
        if !missing.isEmpty { handle(.removed(missing)) }
    }

    private func exists(_ chunk: Chunk) -> Bool {
        FileManager.default.fileExists(atPath: recordings.url(chunk.file).path)
    }

    private func handle(_ event: UploadQueue.Event) {
        guard !stopped, uploads != nil else { return }
        let before = uploads?.items
        let actions = uploads?.handle(event, at: Date()) ?? []
        if uploads?.items != before || storageProblem != nil { save() }
        publish()
        for action in actions {
            switch action {
            case .start(let transfer, let notBefore):
                guard exists(transfer.chunk) else {
                    queue.async { self.handle(.finished(transfer, .fileMissing)) }
                    continue
                }
                startedHere.insert(transfer)
                transport.start(transfer, file: recordings.url(transfer.chunk.file), notBefore: notBefore)
            case .cancel(let transfer):
                transport.cancel(transfer)
            }
        }
    }

    private func publish() {
        let items = uploads?.items ?? []
        var status = Status(storageProblem: storageProblem)
        let pending = items.filter { $0.state == .pending }
        status.stored = items.count { $0.state == .stored }
        status.pending = pending.count
        status.rejected = items.count { $0.state == .rejected }
        if pending.allSatisfy({ $0.notBefore != nil }) { status.nextTry = pending.compactMap(\.notBefore).min() }
        status.lastProblem = items.last { $0.lastProblem != nil }?.lastProblem
        lock.withLock { published = status }
    }

    // MARK: On disk

    private func save() {
        guard let items = uploads?.items else { return }
        do {
            try FileManager.default.createDirectory(at: store.deletingLastPathComponent(), withIntermediateDirectories: true)
            // Atomic: after a crash there is either the old queue or the new one, never half of one.
            try JSONEncoder().encode(items).write(to: store, options: .atomic)
            storageProblem = nil
        } catch {
            // Keep uploading. The next change tries again, and a launch finds the files anyway.
            storageProblem = error.localizedDescription
        }
    }

    /// A queue that is damaged is set aside and rebuilt from the recordings. Everything is sent again,
    /// and the server recognises what it has.
    private static func read(_ url: URL) throws -> [UploadQueue.Item] {
        guard FileManager.default.fileExists(atPath: url.path) else { return [] }
        let data = try Data(contentsOf: url)
        if let items = try? JSONDecoder().decode([UploadQueue.Item].self, from: data) { return items }
        let damaged = url.deletingPathExtension().appendingPathExtension("damaged")
        try? FileManager.default.removeItem(at: damaged)
        try FileManager.default.moveItem(at: url, to: damaged)
        return []
    }
}
