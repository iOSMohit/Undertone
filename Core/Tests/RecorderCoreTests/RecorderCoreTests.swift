import Foundation
import Testing
@testable import RecorderCore

/// Feeds steady 0.1 s buffers from `from` to `to`.
private func feed(_ d: inout GapDetector, from: Double, to: Double, zero: Bool = false) -> [RawGap] {
    var out: [RawGap] = []
    let count = Int(((to - from) / 0.1).rounded())
    for i in 0..<count {
        out += d.ingest(start: from + Double(i) * 0.1, duration: 0.1, isAllZero: zero)
    }
    return out
}

@Suite struct GapDetectorTests {
    @Test func steadyAudioHasNoGaps() {
        var d = GapDetector()
        #expect(feed(&d, from: 0, to: 3600).isEmpty)
        #expect(d.finish(at: 3600.3).isEmpty)
    }

    @Test func jitterIsNotAGap() {
        var d = GapDetector()
        var gaps: [RawGap] = []
        for i in 0..<1000 {
            gaps += d.ingest(start: Double(i) * 0.1 + (i % 2 == 0 ? 0.01 : 0), duration: 0.1, isAllZero: false)
        }
        #expect(gaps.isEmpty)
    }

    @Test func measuresMissingAudio() throws {
        var d = GapDetector()
        _ = feed(&d, from: 0, to: 10)
        let gaps = feed(&d, from: 42.5, to: 50)
        let gap = try #require(gaps.first)
        #expect(gaps.count == 1 && gap.kind == .missing)
        #expect(abs(gap.duration - 32.5) < 0.001)
    }

    @Test func findsZerosOnlyWhenTheyLast() throws {
        var d = GapDetector()
        _ = feed(&d, from: 0, to: 0.5, zero: true)
        #expect(feed(&d, from: 0.5, to: 10).isEmpty)
        _ = feed(&d, from: 10, to: 15, zero: true)
        #expect(abs(d.currentZeroRun - 5) < 0.001)
        let gaps = feed(&d, from: 15, to: 16)
        #expect(gaps.count == 1 && gaps[0].kind == .zeros)
        #expect(abs(gaps[0].duration - 5) < 0.001)
    }

    @Test func countsAGapStillOpenAtTheEnd() {
        var d = GapDetector()
        _ = feed(&d, from: 0, to: 10)
        let gaps = d.finish(at: 70)
        #expect(gaps.count == 1 && gaps[0].kind == .missing)
        #expect(abs(gaps[0].duration - 60) < 0.001)
    }
}

@Suite struct CauseTests {
    private func cause(_ gap: RawGap, _ entries: [LogEntry]) -> Gap {
        CauseResolver.resolve([gap], entries: entries)[0]
    }
    private let gap = RawGap(start: 100, end: 160, kind: .missing)

    @Test func phoneCall() {
        let g = cause(gap, [LogEntry(t: 90, kind: .callStarted), LogEntry(t: 100.1, kind: .interruptionBegan),
                            LogEntry(t: 159, kind: .callEnded), LogEntry(t: 159.5, kind: .interruptionEnded)])
        #expect(g.cause == .phoneCall)
    }

    @Test func aCallThatEndedEarlierIsNotBlamed() {
        let g = cause(gap, [LogEntry(t: 10, kind: .callStarted), LogEntry(t: 50, kind: .callEnded),
                            LogEntry(t: 100.1, kind: .interruptionBegan)])
        #expect(g.cause == .otherInterruption)
    }

    @Test func siriNeedsAPromptStyleChange() {
        let g = cause(gap, [LogEntry(t: 100.1, kind: .interruptionBegan),
                            LogEntry(t: 100.6, kind: .promptStyleChanged, detail: "short")])
        #expect(g.cause == .siri)
    }

    @Test func airPods() {
        let on = RouteDetail.make(old: "MicrophoneBuiltIn", new: "BluetoothHFP", reason: "newDeviceAvailable")
        let off = RouteDetail.make(old: "BluetoothHFP", new: "MicrophoneBuiltIn", reason: "oldDeviceUnavailable")
        #expect(cause(gap, [LogEntry(t: 99.9, kind: .routeChanged, detail: on)]).cause == .bluetoothConnected)
        #expect(cause(gap, [LogEntry(t: 99.9, kind: .routeChanged, detail: off)]).cause == .bluetoothDisconnected)
    }

    @Test func callWithAirPodsKeepsBoth() {
        let on = RouteDetail.make(old: "MicrophoneBuiltIn", new: "BluetoothHFP", reason: "newDeviceAvailable")
        let g = cause(gap, [LogEntry(t: 99, kind: .callStarted), LogEntry(t: 100, kind: .interruptionBegan),
                            LogEntry(t: 120, kind: .routeChanged, detail: on)])
        #expect(g.cause == .phoneCall && g.alsoSeen == [.bluetoothConnected])
    }

    @Test func nothingLoggedStaysUnknown() {
        #expect(cause(gap, []).cause == .unknown)
        #expect(cause(gap, [LogEntry(t: 200, kind: .interruptionBegan)]).cause == .unknown)
    }

    @Test func zerosThenRestartIsOneGap() {
        let gaps = CauseResolver.resolve([RawGap(start: 10, end: 20, kind: .zeros), RawGap(start: 20, end: 20.4, kind: .missing)],
                                         entries: [LogEntry(t: 20, kind: .watchdogFired)])
        #expect(gaps.count == 1)
        #expect(gaps[0].cause == .silentMicrophone && gaps[0].alsoSeen == [.engineStalled])
    }
}

@Suite struct ReportTests {
    private func sample(_ t: Double, battery: Double?, mb: Double = 20, charging: Bool = false) -> LogEntry {
        LogEntry(t: t, kind: .sample, sample: Sample(battery: battery, charging: charging,
            memoryBytes: UInt64(mb * 1_048_576), thermal: "nominal", input: "MicrophoneBuiltIn", recording: true))
    }

    @Test func batteryIsMeasuredBetweenLevelChanges() throws {
        // True use is 4% an hour, but iOS only reports 5% steps.
        let entries = (0...300).map { minute -> LogEntry in
            let level = 97 - 4 * Double(minute) / 60
            return sample(Double(minute) * 60, battery: (level / 5).rounded() * 5 / 100)
        }
        let battery = try #require(SessionReport(entries: entries).battery)
        #expect(abs(battery.percentPerHour - 4) < 0.1)
    }

    @Test func noBatteryNumberWhenItCannotBeMeasured() {
        let flat = SessionReport(entries: [sample(0, battery: 0.8), sample(600, battery: 0.8)])
        #expect(flat.battery == nil && flat.batteryNote != nil)
        let charging = SessionReport(entries: [sample(0, battery: 0.8), sample(3600, battery: 0.9, charging: true)])
        #expect(charging.battery == nil)
    }

    @Test func memoryGrowth() throws {
        let entries = (0...120).map { sample(Double($0) * 60, battery: 0.5, mb: 20 + Double($0) / 60 * 3) }
        let memory = try #require(SessionReport(entries: entries).memory)
        #expect(abs(try #require(memory.growthMBPerHour) - 3) < 0.01)
        #expect(abs(memory.peakMB - 26) < 0.01)
    }

    @Test func totalsAddUp() {
        let r = SessionReport(entries: [
            LogEntry(t: 0, kind: .sessionStarted, detail: "iPhone"), LogEntry(t: 0.5, kind: .firstBuffer),
            LogEntry(t: 0.5, kind: .segmentOpened, detail: "1"), LogEntry(t: 10, kind: .screenLocked),
            LogEntry(t: 99, kind: .callStarted), LogEntry(t: 100.5, kind: .interruptionBegan),
            LogEntry(t: 100.5, kind: .segmentClosed, detail: "1", seconds: 100),
            LogEntry(t: 160, kind: .callEnded), LogEntry(t: 160.5, kind: .segmentOpened, detail: "2"),
            LogEntry(t: 160.5, kind: .gap, gap: RawGap(start: 100.5, end: 160.5, kind: .missing)),
            LogEntry(t: 200.5, kind: .segmentClosed, detail: "2", seconds: 40), LogEntry(t: 200.5, kind: .sessionStopped),
        ])
        #expect(r.elapsed == 200 && r.lost == 60 && r.captured == 140)
        #expect(abs(r.unaccounted) < 0.001)
        #expect(r.lockedSeconds == 190.5)
        #expect(r.markdown.contains("| 0:01:40 | 60.00 s | Phone call |  |"))
    }

    @Test func terminationLosesOnlyTheOpenSegment() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        do {
            let journal = try Journal(url: url)
            for e in [LogEntry(t: 0, kind: .sessionStarted), LogEntry(t: 0, kind: .firstBuffer),
                      LogEntry(t: 0, kind: .segmentOpened, detail: "1"),
                      LogEntry(t: 300, kind: .segmentClosed, detail: "1", seconds: 300),
                      LogEntry(t: 300, kind: .segmentOpened, detail: "2"), sample(420, battery: 0.5)] { journal.append(e) }
        }
        let handle = try FileHandle(forWritingTo: url)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data("{\"t\":43".utf8)) // cut off mid-write
        try handle.close()

        Journal.recoverIfNeeded(url)
        Journal.recoverIfNeeded(url) // must not add a second ending
        let entries = Journal.read(url)
        #expect(entries.filter { $0.kind == .sessionRecovered }.count == 1)
        let r = SessionReport(entries: entries)
        #expect(r.endedUnexpectedly && r.captured == 300 && r.lost == 120)
        #expect(r.gaps.map(\.cause) == [.appTerminated])
    }
}
