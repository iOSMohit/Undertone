import AVFAudio
import RecorderCore
import Testing
@testable import Undertone

/// Records for a few seconds with the real audio system. Needs microphone access, so it is skipped
/// until the app has it in the simulator.
@Suite(.serialized, .enabled(if: AVAudioApplication.shared.recordPermission == .granted))
struct RecorderTests {
    private func wait(for condition: () -> Bool) async throws {
        for _ in 0..<100 where !condition() { try await Task.sleep(for: .milliseconds(100)) }
        #expect(condition())
    }

    @Test func aSessionRecordsSurvivesAnAudioResetAndStops() async throws {
        let recorder = Recorder()
        try await recorder.startSession(alertProblem: "testing")
        let id = try #require(recorder.snapshot.activeSessionID)
        let folder = try #require(SessionStore.all().first { $0.id == id })
        defer { try? SessionStore.delete(folder) }
        func kinds() -> [LogEntry.Kind] { (try? Journal.read(folder.log).entries.map(\.kind)) ?? [] }

        #expect(recorder.snapshot.state == .recording)
        try await wait { kinds().contains(.firstBuffer) }

        NotificationCenter.default.post(name: AVAudioSession.mediaServicesWereResetNotification, object: nil)
        try await wait { kinds().filter { $0 == .segmentOpened }.count == 2 }
        #expect(recorder.snapshot.state == .recording)

        recorder.stop()
        try await wait { recorder.snapshot.state == .idle }
        #expect(recorder.snapshot.activeSessionID == nil && recorder.snapshot.failure == nil)

        let log = kinds()
        #expect(log.first == .sessionStarted && log.last == .sessionStopped)
        #expect(log.contains(.alertFailed) && log.contains(.sample))
        #expect(log.filter { $0 == .engineStarted }.count == 2)
        let report = try SessionStore.report(for: folder)
        #expect(report.fileCheck?.files == 2 && report.fileCheck?.damaged == 0)
        #expect(abs(report.unaccounted) < 0.5)
        // The simulator's microphone may be silent, so there can be other gaps too.
        #expect(report.gaps.contains { $0.cause == .mediaServicesReset })
    }
}
