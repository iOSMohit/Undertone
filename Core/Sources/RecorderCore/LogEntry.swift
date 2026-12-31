import Foundation

/// One line of a session's `events.jsonl`. `t` is seconds since the session started, on a clock
/// that keeps running while the phone sleeps and ignores changes to the time of day.
public struct LogEntry: Codable, Equatable, Sendable {
    public enum Kind: String, Codable, Sendable {
        case sessionStarted, sessionStopped
        /// Written on the next launch when the previous session never logged a stop.
        case sessionRecovered
        case firstBuffer
        case segmentOpened, segmentClosed
        case interruptionBegan, interruptionEnded
        /// Logged when the system changes how it wants voice prompts played, which it does while Siri is talking.
        case promptStyleChanged
        case callStarted, callEnded
        case routeChanged, engineConfigChanged, mediaServicesReset
        case engineStarted, engineStartFailed
        case watchdogFired
        case writeFailed
        case appForeground, appBackground
        /// iOS took back the time it gives an app to finish work in the background.
        case backgroundTimeExpired
        case screenLocked, screenUnlocked
        case gap
        case sample
    }

    public var t: Double
    public var kind: Kind
    public var detail: String?
    public var gap: RawGap?
    public var sample: Sample?
    /// Length of audio in a closed segment, or when the first buffer was captured, in seconds.
    public var seconds: Double?
    /// Time of day, on `sessionStarted` and `sessionRecovered`. A session that was cut short can
    /// only be measured by this, because `t` starts again when the phone restarts.
    public var date: Date?
    /// How many phone calls there were, ringing or answered, on `interruptionBegan`.
    public var calls: Int?

    public init(t: Double, kind: Kind, detail: String? = nil, gap: RawGap? = nil,
                sample: Sample? = nil, seconds: Double? = nil, date: Date? = nil, calls: Int? = nil) {
        self.t = t
        self.kind = kind
        self.detail = detail
        self.gap = gap
        self.sample = sample
        self.seconds = seconds
        self.date = date
        self.calls = calls
    }
}

/// A stretch with no usable audio, before a cause has been worked out.
public struct RawGap: Codable, Equatable, Sendable {
    public enum Kind: String, Codable, Sendable {
        /// No buffers arrived.
        case missing
        /// Buffers arrived, but every sample in them was exactly zero.
        case zeros
    }

    public var start: Double
    public var end: Double
    public var kind: Kind
    public var duration: Double { end - start }

    public init(start: Double, end: Double, kind: Kind) {
        self.start = start
        self.end = end
        self.kind = kind
    }
}

/// A periodic reading of the phone's state.
public struct Sample: Codable, Equatable, Sendable {
    /// 0...1, or nil when the system doesn't report it.
    public var battery: Double?
    public var charging: Bool
    /// `phys_footprint`, the number iOS uses for its memory limit.
    public var memoryBytes: UInt64
    public var thermal: String
    public var input: String
    public var recording: Bool

    public init(battery: Double?, charging: Bool, memoryBytes: UInt64, thermal: String,
                input: String, recording: Bool) {
        self.battery = battery
        self.charging = charging
        self.memoryBytes = memoryBytes
        self.thermal = thermal
        self.input = input
        self.recording = recording
    }
}
