import Foundation

/// Finds gaps by comparing when each buffer was captured with when the previous one ended.
/// It never looks at notifications, so it also catches gaps the system didn't announce.
public struct GapDetector: Sendable {
    /// Smaller differences are timestamp jitter.
    static let missingTolerance = 0.02
    /// Shorter runs of zeros are normal when the microphone starts.
    static let zeroRunMinimum = 1.0
    /// The microphone always takes a moment to start. Longer than this counts as a gap.
    static let startupTolerance = 1.0
    /// The last buffer is always a little behind the moment the user taps Stop.
    static let endTolerance = 1.0
    /// How much audio the app asks for in each buffer, in seconds.
    public static let bufferLength = 0.4
    /// How long after the last buffer ended the audio counts as missing. Has to be well over
    /// `bufferLength`, because a buffer only arrives once it is full, and a little late.
    static let arrivalTolerance = 1.5

    public private(set) var firstBufferStart: Double?
    public private(set) var lastBufferEnd: Double?
    private var zeroRunStart: Double?

    public init() {}

    /// Length of the run of zeros in progress, if there is one.
    public var currentZeroRun: Double {
        guard let zeroRunStart, let lastBufferEnd else { return 0 }
        return lastBufferEnd - zeroRunStart
    }

    /// How long the audio has been missing or silent right now, or 0 if it's fine. Times are
    /// seconds since the session started.
    public func ongoingGap(at now: Double) -> Double {
        let since = zeroRunStart ?? lastBufferEnd ?? 0
        let missing = now - (lastBufferEnd ?? 0) > Self.arrivalTolerance
        return missing || currentZeroRun >= Self.zeroRunMinimum ? now - since : 0
    }

    public mutating func ingest(start: Double, duration: Double, isAllZero: Bool) -> [RawGap] {
        var gaps: [RawGap] = []
        if let lastBufferEnd, start - lastBufferEnd > Self.missingTolerance {
            if let zeros = closeZeroRun(at: lastBufferEnd) { gaps.append(zeros) }
            gaps.append(RawGap(start: lastBufferEnd, end: start, kind: .missing))
        }
        if firstBufferStart == nil {
            firstBufferStart = start
            if start > Self.startupTolerance { gaps.append(RawGap(start: 0, end: start, kind: .missing)) }
        }

        if isAllZero {
            if zeroRunStart == nil { zeroRunStart = max(start, lastBufferEnd ?? start) }
        } else if let zeros = closeZeroRun(at: lastBufferEnd ?? start) {
            gaps.append(zeros)
        }
        lastBufferEnd = max(lastBufferEnd ?? start, start + duration)
        return gaps
    }

    /// Call when the session ends, so a gap that was still open is counted.
    public mutating func finish(at end: Double) -> [RawGap] {
        guard let last = lastBufferEnd else {
            // Nothing was ever recorded.
            return end > Self.startupTolerance ? [RawGap(start: 0, end: end, kind: .missing)] : []
        }
        var gaps: [RawGap] = []
        if let zeros = closeZeroRun(at: last) { gaps.append(zeros) }
        if end - last > Self.endTolerance {
            gaps.append(RawGap(start: last, end: end, kind: .missing))
            lastBufferEnd = end
        }
        return gaps
    }

    private mutating func closeZeroRun(at end: Double) -> RawGap? {
        guard let start = zeroRunStart else { return nil }
        zeroRunStart = nil
        guard end - start >= Self.zeroRunMinimum else { return nil }
        return RawGap(start: start, end: end, kind: .zeros)
    }
}
