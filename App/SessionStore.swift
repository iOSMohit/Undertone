import AVFAudio
import RecorderCore

struct SessionFolder: Identifiable, Hashable {
    let url: URL
    var id: String { url.lastPathComponent }
    var startedAt: Date? { SessionStore.nameFormat.date(from: id) }
    var log: URL { url.appendingPathComponent("events.jsonl") }

    var audioFiles: [URL] {
        let files = try? FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: nil)
        return (files ?? []).filter { $0.pathExtension == "m4a" }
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

    private static var root: URL {
        URL.documentsDirectory.appendingPathComponent("Sessions", isDirectory: true)
    }

    static func all() -> [SessionFolder] {
        let folders = try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
        return (folders ?? []).map { SessionFolder(url: $0) }
            .filter { $0.startedAt != nil }
            .sorted { $0.id > $1.id }
    }

    static func create() throws -> SessionFolder {
        let url = root.appendingPathComponent(nameFormat.string(from: Date()), isDirectory: true)
        // This is the default, set here because everything depends on it: `.complete` would make the
        // files unwritable as soon as the phone locks.
        try FileManager.default.createDirectory(
            at: url, withIntermediateDirectories: true,
            attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication])
        return SessionFolder(url: url)
    }

    /// Only the newest session can be unfinished, because this runs before another one can start.
    static func recoverUnfinished() {
        if let newest = all().first { Journal.recoverIfNeeded(newest.log) }
    }

    static func delete(_ folder: SessionFolder) {
        try? FileManager.default.removeItem(at: folder.url)
    }

    static func report(for folder: SessionFolder) -> SessionReport {
        // The log only knows what was sent to each file. This is what can be played back.
        var lengths: [String: Double] = [:]
        for url in folder.audioFiles {
            guard let file = try? AVAudioFile(forReading: url) else { continue }
            lengths[url.lastPathComponent] = Double(file.length) / file.processingFormat.sampleRate
        }
        return SessionReport(entries: Journal.read(folder.log), startedAt: folder.startedAt, fileLengths: lengths)
    }

    /// Writes the report files next to the log and returns everything except the audio.
    static func export(_ report: SessionReport, folder: SessionFolder) -> [URL] {
        let files = [("report.md", report.markdown), ("gaps.csv", report.gapsCSV), ("samples.csv", report.samplesCSV)]
        var urls = files.compactMap { name, text -> URL? in
            let url = folder.url.appendingPathComponent(name)
            return (try? Data(text.utf8).write(to: url, options: .atomic)) == nil ? nil : url
        }
        urls.append(folder.log)
        return urls
    }
}
