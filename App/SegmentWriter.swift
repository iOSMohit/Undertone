import AVFAudio
import os
import RecorderCore

/// Takes buffers from the engine's tap, writes them to short .m4a files and feeds the gap detector.
///
/// An .m4a can't be played until it is closed, so a crash loses the open file. Five-minute files
/// keep that loss small.
final class SegmentWriter: @unchecked Sendable {
    static let segmentLength = 300.0

    private let folder: URL
    private let log: (LogEntry.Kind, String?, RawGap?, Double?) -> Void
    private let toSessionTime: (Double) -> Double
    private let lock = NSLock()

    private var detector = GapDetector()
    private var file: AVAudioFile?
    private var fileName = ""
    private var fileFrames: AVAudioFramePosition = 0
    private var index = 0
    private var lastArrival: Double?
    private var gapCount = 0
    private var gapSeconds = 0.0
    /// In a row.
    private var failedSaves = 0
    private var lastRealAudio: Double?
    private var finished = false
    /// Audio is only accepted from this engine. Nil while there is none.
    private var currentEngine: Int?
    private var engineCount = 0
    /// What the screen reads. It has its own lock, because `lock` is held while writing to disk.
    private let published = OSAllocatedUnfairLock(initialState: Published())

    private struct Published {
        var detector = GapDetector()
        var status = Status(zeroRun: 0, gapCount: 0, gapSeconds: 0, failedSaves: 0, ongoingGap: 0)
    }

    init(folder: URL, toSessionTime: @escaping (Double) -> Double,
         log: @escaping (LogEntry.Kind, String?, RawGap?, Double?) -> Void) {
        self.folder = folder
        self.toSessionTime = toSessionTime
        self.log = log
    }

    struct Status {
        var lastArrival: Double?
        var zeroRun: Double
        var gapCount: Int
        var gapSeconds: Double
        var lastRealAudio: Double?
        var failedSaves: Int
        var ongoingGap: Double
    }

    var status: Status {
        let latest = published.withLock { $0 }
        var status = latest.status
        status.ongoingGap = latest.detector.ongoingGap(at: toSessionTime(Clock.now()))
        return status
    }

    private func publish() {
        let latest = Published(detector: detector, status: Status(
            lastArrival: lastArrival, zeroRun: detector.currentZeroRun, gapCount: gapCount, gapSeconds: gapSeconds,
            lastRealAudio: lastRealAudio, failedSaves: failedSaves, ongoingGap: 0))
        published.withLock { $0 = latest }
    }

    /// Returns a number that has to come with every buffer from the new engine.
    func beginEngine() -> Int {
        lock.withLock {
            engineCount += 1
            currentEngine = engineCount
            return engineCount
        }
    }

    /// Runs on the tap's thread, which isn't the realtime audio thread, so it can write to disk.
    func handle(_ buffer: AVAudioPCMBuffer, time: AVAudioTime, engine: Int) {
        lock.lock()
        defer { lock.unlock() }
        guard !finished, engine == currentEngine, buffer.frameLength > 0 else { return }
        defer { publish() }

        let duration = Double(buffer.frameLength) / buffer.format.sampleRate
        let arrival = Clock.now()
        let start = time.isHostTimeValid ? Clock.continuous(hostTime: time.hostTime) : arrival - duration
        lastArrival = arrival

        do {
            try write(buffer)
            failedSaves = 0
        } catch {
            // Not passed to the detector, so audio that didn't reach the disk shows up as a gap.
            closeFile()
            failedSaves += 1
            if failedSaves == 1 { log(.writeFailed, Self.describe(error), nil, nil) }
            return
        }
        let isAllZero = Self.isAllZero(buffer)
        if !isAllZero { lastRealAudio = arrival }
        if detector.firstBufferStart == nil { log(.firstBuffer, nil, nil, toSessionTime(start)) }
        record(detector.ingest(start: toSessionTime(start), duration: duration, isAllZero: isAllZero))
    }

    /// Called whenever the engine goes down, so the file is safe on disk during a long phone call.
    /// A buffer that is still on its way is ignored, because it would open a new file.
    func closeSegment() {
        lock.withLock {
            currentEngine = nil
            closeFile()
        }
    }

    func finish() {
        lock.withLock {
            guard !finished else { return }
            finished = true
            closeFile()
            record(detector.finish(at: toSessionTime(Clock.now())))
        }
    }

    private func write(_ buffer: AVAudioPCMBuffer) throws {
        // The sample rate can change when the audio route does, and a file has only one.
        if let file, file.processingFormat != buffer.format
            || Double(fileFrames) / file.processingFormat.sampleRate >= Self.segmentLength {
            closeFile()
        }
        if file == nil {
            index += 1
            fileName = String(format: "%04d.m4a", index)
            file = try AVAudioFile(
                forWriting: folder.appendingPathComponent(fileName),
                settings: [
                    AVFormatIDKey: kAudioFormatMPEG4AAC,
                    AVSampleRateKey: buffer.format.sampleRate,
                    AVNumberOfChannelsKey: buffer.format.channelCount,
                    AVEncoderAudioQualityKey: AVAudioQuality.medium.rawValue,
                ],
                commonFormat: buffer.format.commonFormat,
                interleaved: buffer.format.isInterleaved)
            fileFrames = 0
            log(.segmentOpened, fileName, nil, nil)
        }
        try file?.write(from: buffer)
        fileFrames += AVAudioFramePosition(buffer.frameLength)
    }

    private func closeFile() {
        guard let file else { return }
        let seconds = Double(fileFrames) / file.processingFormat.sampleRate
        self.file = nil // AVAudioFile finalises the file when it is released.
        log(.segmentClosed, fileName, nil, seconds)
    }

    private func record(_ gaps: [RawGap]) {
        for gap in gaps {
            gapCount += 1
            gapSeconds += gap.duration
            log(.gap, gap.kind.rawValue, gap, nil)
        }
    }

    private static func isAllZero(_ buffer: AVAudioPCMBuffer) -> Bool {
        guard let channels = buffer.floatChannelData else { return false }
        let count = Int(buffer.frameLength) * buffer.stride
        for channel in 0..<(buffer.format.isInterleaved ? 1 : Int(buffer.format.channelCount)) {
            // Real microphone noise ends this loop within a sample or two.
            for i in 0..<count where channels[channel][i] != 0 { return false }
        }
        return true
    }

    static func describe(_ error: Error) -> String {
        let error = error as NSError
        return "\(error.domain) \(error.code)"
    }
}
