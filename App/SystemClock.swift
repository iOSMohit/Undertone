import AVFAudio

/// Seconds since boot, including time asleep. `mach_absolute_time` stops while the phone sleeps,
/// which would make a gap look shorter than it was.
enum SystemClock {
    static func now() -> Double {
        Double(clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW)) / 1e9
    }

    /// Converts a buffer's capture time, which is on the clock that stops during sleep.
    static func continuous(hostTime: UInt64) -> Double {
        let awake = Double(clock_gettime_nsec_np(CLOCK_UPTIME_RAW)) / 1e9
        return now() - (awake - AVAudioTime.seconds(forHostTime: hostTime))
    }
}
