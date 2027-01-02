import AVFAudio
import os
import RecorderCore

/// Takes buffers from the engine's tap, writes them to short .m4a files and feeds the gap detector.
///
/// An .m4a can't be played until it is closed, so a crash loses the open file. Five-minute files
/// keep that loss small.
final class SegmentWriter: @unchecked Sendable {
    static let segmentLength = 300.0

    /// What the recorder and the screen read.
    struct Status {
        fileprivate var detector = GapDetector()
        fileprivate(set) var lastArrival: Double?
        fileprivate(set) var lastRealAudio: Double?
        /// In a row.
        fileprivate(set) var failedSaves = 0
        fileprivate(set) var gapCount = 0
        fileprivate(set) var gapSeconds = 0.0

        var zeroRun: Double { detector.currentZeroRun }

        /// `sessionTime` is in seconds since the session started.
        func ongoingGap(at sessionTime: Double) -> Double { detector.ongoingGap(at: sessionTime) }
    }

    private let folder: URL
    private let log: (LogEntry) -> Void
    /// Called with each file that is safe on disk, on whatever thread closed it.
    private let fileFinished: (URL) -> Void
    private let toSessionTime: (Double) -> Double
    private let lock = NSLock()

    private var current = Status()
    private var file: AVAudioFile?
    private var fileName = ""
    private var fileFrames: AVAudioFramePosition = 0
    private var index = 0
    private var finished = false
    /// Audio is only accepted from this engine. Nil while there is none.
    private var currentEngine: Int?
    private var engineCount = 0
    /// A copy of `current` with its own lock, because `lock` is held while writing to disk.
    private let published = OSAllocatedUnfairLock(initialState: Status())

    init(folder: URL, toSessionTime: @escaping (Double) -> Double, log: @escaping (LogEntry) -> Void,
         fileFinished: @escaping (URL) -> Void = { _ in }) {
        self.folder = folder
        self.toSessionTime = toSessionTime
        self.log = log
        self.fileFinished = fileFinished
    }

    var status: Status { published.withLock { $0 } }

    private var sessionTime: Double { toSessionTime(SystemClock.now()) }

    private func publish() {
        let latest = current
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
        let arrival = SystemClock.now()
        let start = time.isHostTimeValid ? SystemClock.continuous(hostTime: time.hostTime) : arrival - duration
        current.lastArrival = arrival

        do {
            try write(buffer)
            current.failedSaves = 0
        } catch {
            // Not passed to the detector, so audio that didn't reach the disk shows up as a gap.
            closeFile()
            current.failedSaves += 1
            if current.failedSaves == 1 {
                log(LogEntry(t: sessionTime, kind: .writeFailed, detail: error.logDescription))
            }
            return
        }
        let isAllZero = Self.isAllZero(buffer)
        if !isAllZero { current.lastRealAudio = arrival }
        let captured = toSessionTime(start)
        if current.detector.firstBufferStart == nil { log(.firstBuffer(at: sessionTime, captured: captured)) }
        record(current.detector.ingest(start: captured, duration: duration, isAllZero: isAllZero))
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
            record(current.detector.finish(at: sessionTime))
            publish()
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
            log(.segmentOpened(at: sessionTime, file: fileName))
        }
        try file?.write(from: buffer)
        fileFrames += AVAudioFramePosition(buffer.frameLength)
    }

    private func closeFile() {
        guard let file else { return }
        let seconds = Double(fileFrames) / file.processingFormat.sampleRate
        // Releasing it isn't enough: this function still holds it, and it can't be played until it is closed.
        file.close()
        self.file = nil
        log(.segmentClosed(at: sessionTime, file: fileName, length: seconds))
        fileFinished(folder.appendingPathComponent(fileName))
    }

    private func record(_ gaps: [RawGap]) {
        for gap in gaps {
            current.gapCount += 1
            current.gapSeconds += gap.duration
            log(.gap(gap, at: sessionTime))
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
}
