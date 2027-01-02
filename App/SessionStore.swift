import AVFAudio
import RecorderCore
import os

struct SessionFolder: Identifiable, Hashable {
    let url: URL
    var id: String { url.lastPathComponent }
    var startedAt: Date? { SessionStore.nameFormat.date(from: id) }
    var log: URL { url.appendingPathComponent("events.jsonl") }

    func audioFiles() throws -> [URL] {
        try FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "m4a" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }
}

enum SessionStore {
    static let nameFormat: DateFormatter = {
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.dateFormat = "yyyy-MM-dd_HH-mm-ss"
        return format
    }()

    private static let logger = Logger(subsystem: "Undertone", category: "SessionStore")

    private static var root: URL {
        URL.documentsDirectory.appendingPathComponent("Sessions", isDirectory: true)
    }

    /// Newest first, going by the time of day when each one started. That can be wrong after a change
    /// of time zone, so nothing but the order on the screen may depend on it.
    static func all(except activeSessionID: SessionFolder.ID? = nil) -> [SessionFolder] {
        // There is no folder until the first recording.
        let folders = try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
        return (folders ?? []).map { SessionFolder(url: $0) }
            .filter { $0.startedAt != nil && $0.id != activeSessionID }
            .sorted { $0.id > $1.id }
    }

    /// Fails if the folder is already there, so a session can never write over another one.
    static func create(at date: Date = Date()) throws -> SessionFolder {
        let url = root.appendingPathComponent(nameFormat.string(from: date), isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        // This is the default, set here because everything depends on it: `.complete` would make the
        // files unwritable as soon as the phone locks.
        try FileManager.default.createDirectory(
            at: url, withIntermediateDirectories: false,
            attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication])
        return SessionFolder(url: url)
    }

    /// Has to run before a new session starts, because that one is unfinished too.
    static func recoverUnfinished() {
        for folder in all() {
            do {
                try Journal.recoverIfNeeded(folder.log)
            } catch {
                logger.error("Couldn't check \(folder.id, privacy: .public): \(error.logDescription, privacy: .public)")
            }
        }
    }

    static func url(session: SessionFolder.ID, file: String) -> URL {
        root.appendingPathComponent(session, isDirectory: true).appendingPathComponent(file)
    }

    static func delete(_ folder: SessionFolder) throws {
        try FileManager.default.removeItem(at: folder.url)
    }

    static func report(for folder: SessionFolder) throws -> SessionReport {
        let log = try Journal.read(folder.log)
        // The log only knows what was sent to each file. This is what can be played back.
        var lengths: [String: Double] = [:]
        for url in try folder.audioFiles() {
            // One that can't be opened is counted as damaged.
            guard let file = try? AVAudioFile(forReading: url) else { continue }
            lengths[url.lastPathComponent] = Double(file.length) / file.processingFormat.sampleRate
        }
        return SessionReport(entries: log.entries, startedAt: folder.startedAt, fileLengths: lengths,
                             skippedLines: log.skippedLines)
    }

    /// Writes the report files next to the log and returns everything except the audio.
    static func export(_ report: SessionReport, folder: SessionFolder) throws -> [URL] {
        let files = [("report.md", report.markdown), ("gaps.csv", report.gapsCSV), ("samples.csv", report.samplesCSV)]
        var urls = try files.map { name, text in
            let url = folder.url.appendingPathComponent(name)
            try Data(text.utf8).write(to: url, options: .atomic)
            return url
        }
        urls.append(folder.log)
        return urls
    }
}
