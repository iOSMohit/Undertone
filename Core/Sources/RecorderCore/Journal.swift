import Foundation

/// Appends a session's log to disk one line at a time, so it survives the app being killed.
public final class Journal: @unchecked Sendable {
    private let handle: FileHandle
    private let lock = NSLock()
    private let encoder = JSONEncoder()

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
        try? handle.write(contentsOf: data)
    }

    /// Skips a line that was cut off by a crash.
    public static func read(_ url: URL) -> [LogEntry] {
        guard let data = try? Data(contentsOf: url) else { return [] }
        let decoder = JSONDecoder()
        return data.split(separator: 0x0A).compactMap { try? decoder.decode(LogEntry.self, from: Data($0)) }
    }

    /// Closes the log of a session that never got to log its own end.
    public static func recoverIfNeeded(_ url: URL) {
        let entries = read(url)
        guard let last = entries.last,
              !entries.contains(where: { $0.kind == .sessionStopped || $0.kind == .sessionRecovered }) else { return }
        // Start on a new line in case the last one was cut off. Blank lines are ignored.
        if let handle = try? FileHandle(forWritingTo: url) {
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: Data([0x0A]))
            try? handle.close()
        }
        try? Journal(url: url).append(LogEntry(t: last.t, kind: .sessionRecovered,
                                               detail: "last sign of life"))
    }
}
