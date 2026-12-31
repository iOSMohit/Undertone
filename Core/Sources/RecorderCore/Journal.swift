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
        do {
            try write(entry)
            failures = 0
        } catch {
            failures += 1
        }
    }

    private func write(_ entry: LogEntry) throws {
        var data = try encoder.encode(entry)
        data.append(0x0A)
        try handle.write(contentsOf: data)
    }

    public struct Contents: Sendable {
        public let entries: [LogEntry]
        /// Lines that couldn't be read. One is normal after a crash, which can cut off the last line.
        public let skippedLines: Int
    }

    public static func read(_ url: URL) throws -> Contents {
        let lines = try Data(contentsOf: url).split(separator: 0x0A)
        let decoder = JSONDecoder()
        let entries = lines.compactMap { try? decoder.decode(LogEntry.self, from: Data($0)) }
        return Contents(entries: entries, skippedLines: lines.count - entries.count)
    }

    /// Closes the log of a session that never got to log its own end. The session ends now, not at
    /// its last line: nobody knew it had stopped until now, and nothing was recorded in between.
    public static func recoverIfNeeded(_ url: URL, now: Date = Date()) throws {
        if try endsProperly(url) { return }
        let entries = try read(url).entries
        guard let last = entries.last, !entries.contains(where: { $0.kind.endsSession }) else { return }
        let started = entries.first { $0.kind == .sessionStarted }?.date
        let end = max(last.t, started.map { now.timeIntervalSince($0) } ?? last.t)
        let journal = try Journal(url: url)
        // Start on a new line in case the last one was cut off. Blank lines are ignored.
        try journal.handle.write(contentsOf: Data([0x0A]))
        try journal.write(LogEntry(t: end, kind: .sessionRecovered, date: now))
    }

    /// Reads only the end of the log, so checking every session at launch stays quick.
    private static func endsProperly(_ url: URL) throws -> Bool {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let size = try handle.seekToEnd()
        try handle.seek(toOffset: size > 1024 ? size - 1024 : 0)
        guard let line = try handle.readToEnd()?.split(separator: 0x0A).last,
              let entry = try? JSONDecoder().decode(LogEntry.self, from: Data(line)) else { return false }
        return entry.kind.endsSession
    }
}
