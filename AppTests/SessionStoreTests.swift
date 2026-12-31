import Foundation
import RecorderCore
import Testing
@testable import Undertone

/// These use the app's real folder, so each test deletes what it makes.
@Suite(.serialized) struct SessionStoreTests {
    private func date(_ day: Int) -> Date { Date(timeIntervalSince1970: 1_000_000_000 + Double(day) * 86_400) }

    @Test func theActiveSessionIsLeftOutWhereverItSorts() throws {
        // As after flying west: the session being recorded has the older name.
        let active = try SessionStore.create(at: date(1)), finished = try SessionStore.create(at: date(2))
        defer { for folder in [active, finished] { try? SessionStore.delete(folder) } }
        let listed = SessionStore.all(except: active.id)
        #expect(listed.contains(finished) && !listed.contains(active))
        #expect(SessionStore.all().contains(active))
    }

    @Test func everyUnfinishedSessionIsRecovered() throws {
        let folders = [try SessionStore.create(at: date(3)), try SessionStore.create(at: date(4))]
        defer { for folder in folders { try? SessionStore.delete(folder) } }
        for folder in folders {
            try Journal(url: folder.log).append(LogEntry(t: 0, kind: .sessionStarted, date: folder.startedAt))
        }
        SessionStore.recoverUnfinished()
        SessionStore.recoverUnfinished()
        for folder in folders {
            #expect(try Journal.read(folder.log).entries.map(\.kind) == [.sessionStarted, .sessionRecovered])
        }
    }

    @Test func aSessionNeverReusesAFolder() throws {
        let folder = try SessionStore.create(at: date(5))
        defer { try? SessionStore.delete(folder) }
        #expect(throws: (any Error).self) { try SessionStore.create(at: date(5)) }
    }

    @Test func aMissingLogIsAnErrorNotAnEmptyReport() throws {
        let folder = try SessionStore.create(at: date(6))
        defer { try? SessionStore.delete(folder) }
        #expect(throws: (any Error).self) { try SessionStore.report(for: folder) }
    }

    @Test func exportsTheReportAndSaysWhenItCannot() throws {
        let folder = try SessionStore.create(at: date(7))
        try Journal(url: folder.log).append(LogEntry(t: 0, kind: .sessionStarted))
        let report = try SessionStore.report(for: folder)
        let files = try SessionStore.export(report, folder: folder)
        #expect(files.map(\.lastPathComponent) == ["report.md", "gaps.csv", "samples.csv", "events.jsonl"])
        #expect(files.allSatisfy { FileManager.default.fileExists(atPath: $0.path) })
        try SessionStore.delete(folder)
        #expect(throws: (any Error).self) { try SessionStore.export(report, folder: folder) }
    }

    @Test func loggedErrorsIncludeTheirMessage() {
        let text = Recorder.StartError.noInput.logDescription
        #expect(text.hasSuffix(": No microphone is available right now."))
    }
}
