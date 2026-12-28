import Foundation

/// Finds gaps by comparing when each buffer was captured with when the previous one ended.
/// It never looks at notifications, so it also catches gaps the system didn't announce.
public struct GapDetector: Sendable {
    /// Smaller differences are timestamp jitter.
    public let missingTolerance: Double
    /// Shorter runs of zeros are normal when the microphone starts.
    public let zeroRunMinimum: Double

    public private(set) var firstBufferStart: Double?
    public private(set) var lastBufferEnd: Double?
    private var zeroRunStart: Double?

    public init(missingTolerance: Double = 0.02, zeroRunMinimum: Double = 1) {
        self.missingTolerance = missingTolerance
        self.zeroRunMinimum = zeroRunMinimum
    }

    /// Length of the run of zeros in progress, if there is one.
    public var currentZeroRun: Double {
        guard let zeroRunStart, let lastBufferEnd else { return 0 }
        return lastBufferEnd - zeroRunStart
    }

    public mutating func ingest(start: Double, duration: Double, isAllZero: Bool) -> [RawGap] {
        var gaps: [RawGap] = []
        if let lastBufferEnd, start - lastBufferEnd > missingTolerance {
            if let zeros = closeZeroRun(at: lastBufferEnd) { gaps.append(zeros) }
            gaps.append(RawGap(start: lastBufferEnd, end: start, kind: .missing))
        }
        if firstBufferStart == nil { firstBufferStart = start }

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
        guard let last = lastBufferEnd else { return [] }
        var gaps: [RawGap] = []
        if let zeros = closeZeroRun(at: last) { gaps.append(zeros) }
        // The last buffer is always a little behind the moment the user taps Stop.
        if end - last > 1 {
            gaps.append(RawGap(start: last, end: end, kind: .missing))
            lastBufferEnd = end
        }
        return gaps
    }

    private mutating func closeZeroRun(at end: Double) -> RawGap? {
        guard let start = zeroRunStart else { return nil }
        zeroRunStart = nil
        guard end - start >= zeroRunMinimum else { return nil }
        return RawGap(start: start, end: end, kind: .zeros)
    }
}
