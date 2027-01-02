import AVFAudio
import RecorderCore
import Testing
@testable import Undertone

/// Keeps everything the writer logs.
private final class Log {
    var entries: [LogEntry] = []
    func kinds(_ kind: LogEntry.Kind) -> [LogEntry] { entries.filter { $0.kind == kind } }
}

/// The writer with a real folder. Buffers are placed by the time they were captured, in seconds
/// since the session started.
private struct Setup {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    let log = Log()
    let writer: SegmentWriter
    private let startedAgo: Double
    private let hostStart: Double
    private let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1)!

    init(startedAgo: Double = 0) throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        self.startedAgo = startedAgo
        hostStart = AVAudioTime.seconds(forHostTime: mach_absolute_time())
        let origin = SystemClock.now() - startedAgo
        writer = SegmentWriter(folder: folder, toSessionTime: { $0 - origin }, log: { [log] in log.entries.append($0) })
    }

    func send(at start: Double, length: Double = 0.4, zeros: Bool = false, engine: Int) {
        let frames = AVAudioFrameCount(length * format.sampleRate)
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames)!
        buffer.frameLength = frames
        for i in 0..<Int(frames) { buffer.floatChannelData![0][i] = zeros ? 0 : 0.1 * sin(Float(i) * 0.05) }
        let time = AVAudioTime(hostTime: AVAudioTime.hostTime(forSeconds: hostStart - startedAgo + start))
        writer.handle(buffer, time: time, engine: engine)
    }

    func files() throws -> [String] { try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted() }
    func cleanUp() { try? FileManager.default.removeItem(at: folder) }
}

@Suite struct SegmentWriterTests {
    @Test func aNewFileStartsAfterFiveMinutes() throws {
        let setup = try Setup()
        defer { setup.cleanUp() }
        let engine = setup.writer.beginEngine()
        for i in 0..<31 { setup.send(at: Double(i) * 10, length: 10, engine: engine) }
        setup.writer.closeSegment()

        #expect(setup.log.kinds(.segmentClosed).map(\.seconds) == [300, 10])
        #expect(setup.log.kinds(.segmentClosed).map(\.detail) == ["0001.m4a", "0002.m4a"])
        #expect(setup.log.kinds(.gap).isEmpty)
        let file = try AVAudioFile(forReading: setup.folder.appendingPathComponent("0001.m4a"))
        #expect(abs(Double(file.length) / file.processingFormat.sampleRate - 300) < 0.25)
    }

    @Test func aFileIsReportedOnlyOnceItCanBePlayed() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        var reported: [(name: String, length: AVAudioFramePosition?)] = []
        let writer = SegmentWriter(folder: folder, toSessionTime: { $0 }, log: { _ in }) { url in
            reported.append((url.lastPathComponent, try? AVAudioFile(forReading: url).length))
        }
        let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1)!
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 48_000)!
        buffer.frameLength = 48_000
        writer.handle(buffer, time: AVAudioTime(hostTime: mach_absolute_time()), engine: writer.beginEngine())
        #expect(reported.isEmpty)
        #expect((try? AVAudioFile(forReading: folder.appendingPathComponent("0001.m4a"))) == nil)
        writer.finish()
        #expect(reported.map(\.name) == ["0001.m4a"])
        #expect((reported.first?.length ?? 0) > 40_000)
    }

    @Test func audioThatCannotBeSavedIsAGap() throws {
        let setup = try Setup()
        defer { setup.cleanUp() }
        let first = setup.writer.beginEngine()
        setup.send(at: 0, engine: first)
        setup.writer.closeSegment()

        let away = setup.folder.appendingPathExtension("away")
        try FileManager.default.moveItem(at: setup.folder, to: away)
        let second = setup.writer.beginEngine()
        setup.send(at: 0.4, engine: second)
        setup.send(at: 0.8, engine: second)
        #expect(setup.writer.status.failedSaves == 2)
        #expect(setup.log.kinds(.writeFailed).count == 1)

        try FileManager.default.moveItem(at: away, to: setup.folder)
        setup.send(at: 1.2, engine: second)
        #expect(setup.writer.status.failedSaves == 0)
        let gap = try #require(setup.log.kinds(.gap).first?.gap)
        #expect(gap.kind == .missing && abs(gap.duration - 0.8) < 0.05)
        #expect(setup.writer.status.gapCount == 1)
    }

    @Test func audioFromAnOldEngineIsIgnored() throws {
        let setup = try Setup()
        defer { setup.cleanUp() }
        let old = setup.writer.beginEngine()
        let new = setup.writer.beginEngine()
        setup.send(at: 0, engine: old)
        #expect(setup.log.entries.isEmpty)
        #expect(try setup.files().isEmpty)
        setup.send(at: 0, engine: new)
        #expect(try setup.files() == ["0001.m4a"])
    }

    @Test func aLateBufferDoesNotOpenANewFile() throws {
        let setup = try Setup()
        defer { setup.cleanUp() }
        let engine = setup.writer.beginEngine()
        setup.send(at: 0, engine: engine)
        setup.writer.closeSegment()
        setup.send(at: 0.4, engine: engine)
        #expect(try setup.files() == ["0001.m4a"])
    }

    @Test func aGapStillOpenAtTheEndIsLoggedOnce() throws {
        let setup = try Setup(startedAgo: 10)
        defer { setup.cleanUp() }
        setup.send(at: 0, engine: setup.writer.beginEngine())
        setup.writer.finish()
        setup.writer.finish()
        let gaps = setup.log.kinds(.gap).compactMap(\.gap)
        #expect(gaps.count == 1)
        #expect(abs(try #require(gaps.first).duration - 9.6) < 0.5)
        #expect(setup.log.kinds(.segmentClosed).count == 1)
    }

    @Test func zerosAreSavedButCountAsAGap() throws {
        let setup = try Setup()
        defer { setup.cleanUp() }
        let engine = setup.writer.beginEngine()
        setup.send(at: 0, engine: engine)
        setup.send(at: 0.4, length: 2, zeros: true, engine: engine)
        #expect(abs(setup.writer.status.zeroRun - 2) < 0.05)
        setup.send(at: 2.4, engine: engine)
        setup.writer.closeSegment()
        let gaps = setup.log.kinds(.gap).compactMap(\.gap)
        #expect(gaps.map(\.kind) == [.zeros])
        #expect(abs(try #require(setup.log.kinds(.segmentClosed).first?.seconds) - 2.8) < 0.001)
    }
}
