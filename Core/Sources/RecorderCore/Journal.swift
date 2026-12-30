import Foundation

/// Appends a session's log to disk one line at a time, so it survives the app being killed.
public final class Journal: @unchecked Sendable {
    private let handle: FileHandle
    private let lock = NSLock()
    private let encoder = JSONEncoder()
    private var failures = 0

    /// Lines in a row that couldn't be saved.
    public var failedWrites: Int { lock.withLock { failures } }

    public init(url: URL) throws {
        if !FileManager.default.fileExists(atPath: url.path) {
            try Data().write(to: url)
        }
        handle = try FileHandle(forWritingTo: url)
        try handle.seekToEnd()
    }

    deinit { try? handle.close() }

    public func append(_ entry: LogEntry) {
        lock.lock()
        defer { lock.unlock() }
        guard var data = try? encoder.encode(entry) else { return }
        data.append(0x0A)
        do {
            try handle.write(contentsOf: data)
            failures = 0
        } catch {
            failures += 1
        }
    }

    /// Skips a line that was cut off by a crash.
    public static func read(_ url: URL) -> [LogEntry] {
        guard let data = try? Data(contentsOf: url) else { return [] }
        let decoder = JSONDecoder()
        return data.split(separator: 0x0A).compactMap { try? decoder.decode(LogEntry.self, from: Data($0)) }
    }

    /// Closes the log of a session that never got to log its own end. The session ends now, not at
    /// its last line: nobody knew it had stopped until now, and nothing was recorded in between.
    public static func recoverIfNeeded(_ url: URL, now: Date = Date()) {
        let entries = read(url)
        guard let last = entries.last,
              !entries.contains(where: { $0.kind == .sessionStopped || $0.kind == .sessionRecovered }) else { return }
        // Start on a new line in case the last one was cut off. Blank lines are ignored.
        if let handle = try? FileHandle(forWritingTo: url) {
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: Data([0x0A]))
            try? handle.close()
        }
        let started = entries.first { $0.kind == .sessionStarted }?.date
        let end = max(last.t, started.map { now.timeIntervalSince($0) } ?? last.t)
        try? Journal(url: url).append(LogEntry(t: end, kind: .sessionRecovered, date: now))
    }
}
