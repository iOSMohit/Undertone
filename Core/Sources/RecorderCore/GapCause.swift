import Foundation

public enum GapCause: String, Codable, CaseIterable, Sendable {
    case appTerminated = "App was terminated"
    case mediaServicesReset = "Audio system restarted"
    case phoneCall = "Phone call"
    case siri = "Siri (inferred)"
    case otherInterruption = "Other interruption"
    case bluetoothConnected = "Bluetooth connected"
    case bluetoothDisconnected = "Bluetooth disconnected"
    case otherRouteChange = "Other audio route change"
    case writeFailed = "Couldn't write the file"
    case silentMicrophone = "Microphone returned only zeros"
    case engineStalled = "Audio engine stalled"
    case unknown = "Unknown"
}

public struct Gap: Equatable, Sendable {
    public var start: Double
    public var end: Double
    public var cause: GapCause
    /// Everything else that happened during the gap and could have made it longer.
    public var alsoSeen: [GapCause]
    public var evidence: [String]
    public var duration: Double { end - start }
}

/// Route changes are logged as "old > new | reason", where each side is an input port type.
public enum RouteDetail {
    public static func make(old: String, new: String, reason: String) -> String {
        "\(old) > \(new) | \(reason)"
    }

    static func cause(_ detail: String?) -> GapCause? {
        guard let route = detail?.components(separatedBy: " | ").first else { return nil }
        let sides = route.components(separatedBy: " > ")
        guard sides.count == 2, sides[0] != sides[1] else { return nil }
        let was = sides[0].contains("Bluetooth"), now = sides[1].contains("Bluetooth")
        switch (was, now) {
        case (false, true): return .bluetoothConnected
        case (true, false): return .bluetoothDisconnected
        default: return .otherRouteChange
        }
    }
}

public enum CauseResolver {
    /// An event just before a gap can have caused it. One just after the first buffer can't,
    /// apart from the delay in delivering notifications.
    static let lead = 2.0
    static let lag = 0.5

    public static func resolve(_ raw: [RawGap], entries: [LogEntry]) -> [Gap] {
        merge(raw).map { gap in
            let window = (gap.start - lead)...(gap.end + lag)
            let near = entries.filter { window.contains($0.t) }
            var causes: [GapCause] = []
            func add(_ cause: GapCause) { if !causes.contains(cause) { causes.append(cause) } }

            if near.contains(where: { $0.kind == .sessionRecovered }) { add(.appTerminated) }
            if near.contains(where: { $0.kind == .mediaServicesReset }) { add(.mediaServicesReset) }

            let interrupted = near.contains { $0.kind == .interruptionBegan }
            if interrupted {
                if callOverlaps(window, entries) {
                    add(.phoneCall)
                } else if near.contains(where: { $0.kind == .promptStyleChanged && $0.detail != "normal" }) {
                    add(.siri)
                } else {
                    add(.otherInterruption)
                }
            }
            for entry in near where entry.kind == .routeChanged {
                if let cause = RouteDetail.cause(entry.detail) { add(cause) }
            }
            if near.contains(where: { $0.kind == .writeFailed }) { add(.writeFailed) }
            // The watchdog also fires for zeros, but then the engine was still delivering buffers.
            if gap.hasZeros {
                add(.silentMicrophone)
            } else if near.contains(where: { $0.kind == .watchdogFired }) {
                add(.engineStalled)
            }

            let evidence = near
                .filter { ![.sample, .gap, .segmentOpened, .segmentClosed].contains($0.kind) }
                .map { entry in
                    let offset = String(format: "%+.1fs", entry.t - gap.start)
                    return "\(offset) \(entry.kind.rawValue)" + (entry.detail.map { " (\($0))" } ?? "")
                }
            return Gap(start: gap.start, end: gap.end, cause: causes.first ?? .unknown,
                       alsoSeen: Array(causes.dropFirst()), evidence: evidence)
        }
    }

    private struct Merged { var start: Double; var end: Double; var hasZeros: Bool }

    /// A run of zeros that leads straight into missing buffers is one gap to the listener.
    private static func merge(_ raw: [RawGap]) -> [Merged] {
        var out: [Merged] = []
        for gap in raw.sorted(by: { $0.start < $1.start }) {
            if let last = out.last, gap.start - last.end < 0.05 {
                out[out.count - 1].end = max(last.end, gap.end)
                out[out.count - 1].hasZeros = last.hasZeros || gap.kind == .zeros
            } else {
                out.append(Merged(start: gap.start, end: gap.end, hasZeros: gap.kind == .zeros))
            }
        }
        return out
    }

    private static func callOverlaps(_ window: ClosedRange<Double>, _ entries: [LogEntry]) -> Bool {
        var openedAt: Double?
        for entry in entries {
            if entry.kind == .callStarted, openedAt == nil { openedAt = entry.t }
            if entry.kind == .callEnded, let start = openedAt {
                if start <= window.upperBound && entry.t >= window.lowerBound { return true }
                openedAt = nil
            }
        }
        return openedAt.map { $0 <= window.upperBound } ?? false
    }
}
