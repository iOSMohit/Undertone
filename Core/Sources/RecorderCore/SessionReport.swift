import Foundation

public struct BatteryUse: Equatable, Sendable {
    public let percentPerHour: Double
    /// Plus or minus, from the size of the steps iOS reports the level in.
    public let uncertainty: Double
    public let hours: Double
}

public struct MemoryUse: Equatable, Sendable {
    public let startMB: Double
    public let peakMB: Double
    public let endMB: Double
    /// Slope of a straight-line fit, leaving out the first five minutes. Nil under 30 minutes.
    public let growthMBPerHour: Double?
}

/// Everything here is computed from a session's log, so it can be recomputed later.
public struct SessionReport: Sendable {
    public let startedAt: Date?
    public let device: String?
    /// From the first captured buffer to the end of the session. If audio was late or never came,
    /// from the moment the session started.
    public let elapsed: Double
    public let gaps: [Gap]
    public let battery: BatteryUse?
    public let batteryNote: String?
    public let memory: MemoryUse?
    public let lockedSeconds: Double
    public let endedUnexpectedly: Bool
    /// The last line logged before the app was terminated.
    public let lastSignOfLife: Double?
    /// Lines of the log that couldn't be read, so the report may be missing something.
    public let skippedLines: Int
    public let samples: [(t: Double, sample: Sample)]
    /// Audio in finished files, measured from the files themselves when they were given. Includes
    /// runs of zeros, because those are written too.
    public let writtenSeconds: Double
    public let zeroSeconds: Double
    /// Finished files, and how many of them can't be opened or are shorter than what was written.
    /// Nil if the files weren't checked.
    public let fileCheck: (files: Int, damaged: Int)?

    public var lost: Double { gaps.reduce(0) { $0 + $1.duration } }
    public var captured: Double { max(0, elapsed - lost) }
    /// What the files hold beyond what the gap list predicts. Near zero when the gap list is complete.
    public var unaccounted: Double { elapsed - lost + zeroSeconds - writtenSeconds }

    /// An encoder works in blocks, so a good file can differ this much from what was written to it.
    static let fileTolerance = 0.25

    /// `fileLengths` is the real length in seconds of each audio file that could be opened, by name.
    /// `startedAt` is only used if the log doesn't say when the session started.
    public init(entries: [LogEntry], startedAt: Date? = nil, fileLengths: [String: Double]? = nil,
                skippedLines: Int = 0) {
        let start = entries.first { $0.kind == .sessionStarted }
        device = start?.detail
        self.startedAt = start?.date ?? startedAt
        self.skippedLines = skippedLines
        let first = entries.first { $0.kind == .firstBuffer }?.seconds
        let last = entries.map(\.t).max() ?? 0
        let end = entries.last { $0.kind.endsSession }?.t ?? last
        // A late start is in the gap list, so it has to be in the length too.
        let startedOnTime = first.flatMap { $0 <= GapDetector.startupTolerance ? $0 : nil }
        elapsed = max(0, end - (startedOnTime ?? 0))

        var raw = entries.compactMap(\.gap)
        endedUnexpectedly = entries.contains { $0.kind == .sessionRecovered }
        if endedUnexpectedly {
            raw = Self.addingLostSegment(to: raw, entries: entries, end: end)
            lastSignOfLife = entries.last { $0.kind != .sessionRecovered }?.t
        } else {
            lastSignOfLife = nil
        }
        gaps = CauseResolver.resolve(raw, entries: entries)
        zeroSeconds = raw.filter { $0.kind == .zeros }.reduce(0) { $0 + $1.duration }
        let closed = entries.filter { $0.kind == .segmentClosed }
        if let fileLengths {
            let lengths = closed.map { fileLengths[$0.detail ?? ""] ?? 0 }
            writtenSeconds = lengths.reduce(0, +)
            let damaged = zip(closed, lengths).filter { entry, length in
                length == 0 || length < (entry.seconds ?? 0) - Self.fileTolerance
            }
            fileCheck = (closed.count, damaged.count)
        } else {
            writtenSeconds = closed.compactMap(\.seconds).reduce(0, +)
            fileCheck = nil
        }

        samples = entries.compactMap { entry in entry.sample.map { (entry.t, $0) } }
        (battery, batteryNote) = Self.batteryUse(samples)
        memory = Self.memoryUse(samples)
        lockedSeconds = Self.lockedTime(entries, until: lastSignOfLife ?? end)
    }

    private static func lockedTime(_ entries: [LogEntry], until end: Double) -> Double {
        var locked = 0.0, lockedAt: Double?
        for entry in entries {
            if entry.kind == .screenLocked, lockedAt == nil { lockedAt = entry.t }
            if entry.kind == .screenUnlocked, let from = lockedAt { locked += entry.t - from; lockedAt = nil }
        }
        if let lockedAt { locked += max(0, end - lockedAt) }
        return locked
    }

    /// An .m4a that was never closed can't be played, so everything in it counts as lost.
    private static func addingLostSegment(to raw: [RawGap], entries: [LogEntry], end: Double) -> [RawGap] {
        guard entries.contains(where: { $0.kind == .segmentOpened }) else {
            return [RawGap(start: 0, end: end, kind: .missing)]
        }
        guard let opened = entries.last(where: { $0.kind == .segmentOpened }),
              !entries.contains(where: { $0.kind == .segmentClosed && $0.detail == opened.detail }) else {
            // Nothing was open: the app died while it was already paused.
            guard let closed = entries.last(where: { $0.kind == .segmentClosed }), end > closed.t else { return raw }
            return raw + [RawGap(start: closed.t, end: end, kind: .missing)]
        }
        return raw.filter { $0.start < opened.t } + [RawGap(start: opened.t, end: end, kind: .missing)]
    }

    static func batteryUse(_ samples: [(t: Double, sample: Sample)]) -> (BatteryUse?, String?) {
        if samples.contains(where: { $0.sample.charging }) {
            return (nil, "The phone was charging during this session, so battery use can't be measured.")
        }
        let levels = samples.compactMap { s in s.sample.battery.map { (t: s.t, level: $0 * 100) } }
        guard let first = levels.first, let last = levels.last, last.t > first.t else {
            return (nil, "No battery readings.")
        }
        var changes: [(t: Double, level: Double)] = []
        for (previous, next) in zip(levels, levels.dropFirst()) where abs(next.level - previous.level) > 0.01 {
            changes.append(next)
        }
        // Between two changes the drop is known exactly. Only the time of each change is
        // uncertain, by up to one sampling interval each.
        if let from = changes.first, let to = changes.last, to.t > from.t {
            let hours = (to.t - from.t) / 3600
            let rate = (from.level - to.level) / hours
            return (BatteryUse(percentPerHour: rate, uncertainty: abs(rate) * (2 * Sample.interval / (to.t - from.t)), hours: hours), nil)
        }
        let hours = (last.t - first.t) / 3600
        guard changes.count == 1 else {
            return (nil, "The reported level never changed, so the session was too short to measure battery use.")
        }
        // One step says how much, but not how fast, unless there was plenty of time around it.
        guard hours >= 1 else {
            return (nil, "The session was too short to measure battery use.")
        }
        let drop = first.level - last.level
        return (BatteryUse(percentPerHour: drop / hours, uncertainty: abs(drop) / hours, hours: hours),
                "Only one change in level was seen, so this is a rough estimate.")
    }

    static func memoryUse(_ samples: [(t: Double, sample: Sample)]) -> MemoryUse? {
        let points = samples.map { (t: $0.t, mb: $0.sample.memoryMB) }
        guard let first = points.first, let last = points.last else { return nil }
        let settled = points.filter { $0.t - first.t >= 300 }
        var growth: Double?
        if let from = settled.first, last.t - from.t >= 1800 {
            let n = Double(settled.count)
            let meanT = settled.reduce(0) { $0 + $1.t } / n
            let meanMB = settled.reduce(0) { $0 + $1.mb } / n
            let covariance = settled.reduce(0) { $0 + ($1.t - meanT) * ($1.mb - meanMB) }
            let variance = settled.reduce(0) { $0 + ($1.t - meanT) * ($1.t - meanT) }
            growth = covariance / variance * 3600
        }
        return MemoryUse(startMB: first.mb, peakMB: points.map(\.mb).max() ?? first.mb,
                         endMB: last.mb, growthMBPerHour: growth)
    }
}
