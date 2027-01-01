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

    @Test func noAudioAtAllIsAGap() {
        var d = GapDetector()
        #expect(d.finish(at: 60) == [RawGap(start: 0, end: 60, kind: .missing)])
    }

    @Test func onlyASlowStartIsAGap() {
        var normal = GapDetector(), slow = GapDetector()
        #expect(normal.ingest(start: 0.08, duration: 0.4, isAllZero: false).isEmpty)
        #expect(slow.ingest(start: 5, duration: 0.4, isAllZero: false) == [RawGap(start: 0, end: 5, kind: .missing)])
    }

    @Test func showsAGapWhileItIsHappening() {
        var d = GapDetector()
        #expect(d.ongoingGap(at: 1) == 0)
        #expect(d.ongoingGap(at: 5) == 5)
        _ = feed(&d, from: 0, to: 10)
        #expect(d.ongoingGap(at: 10.5) == 0)
        #expect(abs(d.ongoingGap(at: 30) - 20) < 0.001)
        _ = feed(&d, from: 10, to: 14, zero: true)
        #expect(abs(d.ongoingGap(at: 14) - 4) < 0.001)
    }
}

@Suite struct CauseTests {
    private func cause(_ gap: RawGap, _ entries: [LogEntry]) -> Gap {
        CauseResolver.resolve([gap], entries: entries)[0]
    }
    private let gap = RawGap(start: 100, end: 160, kind: .missing)

    @Test func phoneCall() {
        let g = cause(gap, [LogEntry(t: 90, kind: .callStarted), LogEntry(t: 100.1, kind: .interruptionBegan, calls: 1),
                            LogEntry(t: 159, kind: .callEnded), LogEntry(t: 159.5, kind: .interruptionEnded)])
        #expect(g.cause == .phoneCall)
    }

    @Test func aCallThatEndedEarlierIsNotBlamed() {
        let g = cause(gap, [LogEntry(t: 10, kind: .callStarted), LogEntry(t: 50, kind: .callEnded),
                            LogEntry(t: 100.1, kind: .interruptionBegan)])
        #expect(g.cause == .otherInterruption)
    }

    @Test func aCallWithAnotherOneEndingIsStillACall() {
        let g = cause(gap, [LogEntry(t: 10, kind: .callStarted), LogEntry(t: 20, kind: .callStarted),
                            LogEntry(t: 30, kind: .callEnded), LogEntry(t: 100.1, kind: .interruptionBegan, calls: 1)])
        #expect(g.cause == .phoneCall)
    }

    @Test func siriAfterACallWhoseEndWasMissedIsSiri() {
        let g = cause(gap, [LogEntry(t: 10, kind: .callStarted), LogEntry(t: 100.1, kind: .interruptionBegan, calls: 0),
                            LogEntry(t: 100.6, kind: .promptStyleChanged, detail: "short")])
        #expect(g.cause == .siri)
    }

    @Test func aCallMadeThroughSiriIsACall() {
        let g = cause(gap, [LogEntry(t: 100.1, kind: .interruptionBegan, calls: 0),
                            LogEntry(t: 100.6, kind: .promptStyleChanged, detail: "short"), LogEntry(t: 106, kind: .callStarted)])
        #expect(g.cause == .phoneCall)
    }

    @Test func siriNeedsAPromptStyleChange() {
        let g = cause(gap, [LogEntry(t: 100.1, kind: .interruptionBegan),
                            LogEntry(t: 100.6, kind: .promptStyleChanged, detail: "short")])
        #expect(g.cause == .siri)
    }

    @Test func airPods() {
        let phone = "MicrophoneBuiltIn to Receiver", airPods = "MicrophoneBuiltIn to BluetoothA2DPOutput"
        let on = RouteDetail.make(old: phone, new: airPods, reason: "reason 1")
        let off = RouteDetail.make(old: airPods, new: phone, reason: "reason 2")
        #expect(cause(gap, [LogEntry(t: 99.9, kind: .routeChanged, detail: on)]).cause == .bluetoothConnected)
        #expect(cause(gap, [LogEntry(t: 99.9, kind: .routeChanged, detail: off)]).cause == .bluetoothDisconnected)
    }

    @Test func callWithAirPodsKeepsBoth() {
        let on = RouteDetail.make(old: "MicrophoneBuiltIn to Receiver", new: "MicrophoneBuiltIn to BluetoothA2DPOutput", reason: "reason 1")
        let g = cause(gap, [LogEntry(t: 99, kind: .callStarted), LogEntry(t: 100, kind: .interruptionBegan, calls: 1),
                            LogEntry(t: 120, kind: .routeChanged, detail: on)])
        #expect(g.cause == .phoneCall && g.alsoSeen == [.bluetoothConnected])
    }

    @Test func nothingLoggedStaysUnknown() {
        #expect(cause(gap, []).cause == .unknown)
        #expect(cause(gap, [LogEntry(t: 200, kind: .interruptionBegan)]).cause == .unknown)
    }

    @Test func theOtherCauses() {
        let unplugged = RouteDetail.make(old: "MicrophoneBuiltIn to Headphones", new: "MicrophoneBuiltIn to Speaker", reason: "reason 2")
        #expect(cause(gap, [LogEntry(t: 100, kind: .routeChanged, detail: unplugged)]).cause == .otherRouteChange)
        #expect(cause(gap, [LogEntry(t: 100, kind: .writeFailed)]).cause == .writeFailed)
        let reset = cause(gap, [LogEntry(t: 100, kind: .interruptionBegan), LogEntry(t: 101, kind: .mediaServicesReset)])
        #expect(reset.cause == .mediaServicesReset && reset.alsoSeen == [.otherInterruption])
    }

    @Test func aRouteThatStaysTheSameIsNotACause() {
        // iOS announces these during every call.
        let same = RouteDetail.make(old: "MicrophoneBuiltIn to Receiver", new: "MicrophoneBuiltIn to Receiver", reason: "reason 8")
        #expect(cause(gap, [LogEntry(t: 101, kind: .routeChanged, detail: same)]).cause == .unknown)
        #expect(cause(gap, [LogEntry(t: 101, kind: .routeChanged)]).cause == .unknown)
    }

    @Test func zerosThenRestartIsOneGap() {
        let gaps = CauseResolver.resolve([RawGap(start: 10, end: 20, kind: .zeros), RawGap(start: 20, end: 20.4, kind: .missing)],
                                         entries: [LogEntry(t: 20, kind: .watchdogFired)])
        #expect(gaps.count == 1)
        #expect(gaps[0].cause == .silentMicrophone && gaps[0].alsoSeen.isEmpty)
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
            LogEntry(t: 0, kind: .sessionStarted, detail: "iPhone"), .firstBuffer(at: 0.5, captured: 0.5),
            LogEntry(t: 0.5, kind: .segmentOpened, detail: "1"), LogEntry(t: 10, kind: .screenLocked),
            LogEntry(t: 97, kind: .callStarted), LogEntry(t: 100.5, kind: .interruptionBegan, calls: 1),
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
            for e in [LogEntry(t: 0, kind: .sessionStarted), .firstBuffer(at: 0, captured: 0),
                      LogEntry(t: 0, kind: .segmentOpened, detail: "1"),
                      LogEntry(t: 300, kind: .segmentClosed, detail: "1", seconds: 300),
                      LogEntry(t: 300, kind: .segmentOpened, detail: "2"), sample(420, battery: 0.5)] { journal.append(e) }
        }
        let handle = try FileHandle(forWritingTo: url)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data("{\"t\":43".utf8)) // cut off mid-write
        try handle.close()

        try Journal.recoverIfNeeded(url)
        try Journal.recoverIfNeeded(url) // must not add a second ending
        let log = try Journal.read(url), entries = log.entries
        #expect(log.skippedLines == 1)
        #expect(entries.filter { $0.kind == .sessionRecovered }.count == 1)
        let r = SessionReport(entries: entries)
        #expect(r.endedUnexpectedly && r.captured == 300 && r.lost == 120)
        #expect(r.gaps.map(\.cause) == [.appTerminated])
    }

    @Test func aKilledSessionEndsWhenItIsNoticed() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let started = Date(timeIntervalSince1970: 1_800_000_000)
        do {
            let journal = try Journal(url: url)
            for e in [LogEntry(t: 0, kind: .sessionStarted, date: started), LogEntry(t: 0, kind: .firstBuffer, seconds: 0),
                      LogEntry(t: 0, kind: .segmentOpened, detail: "1"), LogEntry(t: 10, kind: .screenLocked),
                      LogEntry(t: 3599, kind: .callStarted), LogEntry(t: 3600, kind: .interruptionBegan),
                      LogEntry(t: 3600, kind: .segmentClosed, detail: "1", seconds: 3600),
                      sample(3630, battery: 0.5)] { journal.append(e) }
        }
        try Journal.recoverIfNeeded(url, now: started.addingTimeInterval(8 * 3600))
        let r = SessionReport(entries: try Journal.read(url).entries)
        #expect(r.elapsed == 8 * 3600 && r.captured == 3600)
        #expect(r.gaps.map(\.cause) == [.appTerminated])
        #expect(r.lastSignOfLife == 3630 && r.lockedSeconds == 3620)
        #expect(r.markdown.contains("last running at 1:00:30, and was opened again at 8:00:00"))
    }

    @Test func aSessionWithNoAudioIsAllGap() {
        let r = SessionReport(entries: [LogEntry(t: 0, kind: .sessionStarted),
            LogEntry(t: 5, kind: .watchdogFired, detail: "no buffers for 5 s"),
            .gap(RawGap(start: 0, end: 28800, kind: .missing), at: 28800), LogEntry(t: 28800, kind: .sessionStopped)])
        #expect(r.elapsed == 28800 && r.captured == 0)
        #expect(r.gaps.map(\.cause) == [.engineStalled])
    }

    @Test func aLateStartIsCounted() {
        let r = SessionReport(entries: [LogEntry(t: 0, kind: .sessionStarted), LogEntry(t: 60, kind: .firstBuffer, seconds: 60),
            LogEntry(t: 60, kind: .segmentOpened, detail: "1"),
            LogEntry(t: 60, kind: .gap, gap: RawGap(start: 0, end: 60, kind: .missing)),
            LogEntry(t: 100, kind: .segmentClosed, detail: "1", seconds: 40), LogEntry(t: 100, kind: .sessionStopped)])
        #expect(r.elapsed == 100 && r.captured == 40 && r.unaccounted == 0)
    }

    @Test func damagedAudioFilesAreFound() {
        let entries = [LogEntry(t: 0, kind: .sessionStarted), LogEntry(t: 0, kind: .firstBuffer, seconds: 0),
                       LogEntry(t: 300, kind: .segmentClosed, detail: "1", seconds: 300),
                       LogEntry(t: 600, kind: .segmentClosed, detail: "2", seconds: 300),
                       LogEntry(t: 900, kind: .segmentClosed, detail: "3", seconds: 300), LogEntry(t: 900, kind: .sessionStopped)]
        let good = SessionReport(entries: entries, fileLengths: ["1": 300.02, "2": 300.02, "3": 299.98])
        #expect(good.fileCheck?.damaged == 0 && abs(good.unaccounted) < 0.1)
        // One cut short and one that won't open. The log alone says nothing is missing.
        let bad = SessionReport(entries: entries, fileLengths: ["1": 300, "2": 120])
        #expect(bad.fileCheck?.files == 3 && bad.fileCheck?.damaged == 2 && bad.unaccounted == 480)
        #expect(bad.markdown.contains("| Audio files | 3, 2 damaged, 0:07:00 in total |"))
        #expect(SessionReport(entries: entries).unaccounted == 0)
    }

    @Test func oneBatteryStepInAShortSessionIsNotARate() {
        // From a real 96-second session, which was reported as 186% an hour.
        let r = SessionReport(entries: [sample(0, battery: 0.5), sample(61, battery: 0.45), sample(97, battery: 0.45)])
        #expect(r.battery == nil && r.batteryNote != nil)
    }

    @Test func oneBatteryStepInALongSessionIsARoughRate() throws {
        let r = SessionReport(entries: [sample(0, battery: 0.5), sample(3600, battery: 0.45), sample(7200, battery: 0.45)])
        let battery = try #require(r.battery)
        #expect(abs(battery.percentPerHour - 2.5) < 0.001 && abs(battery.uncertainty - 2.5) < 0.001)
        #expect(r.batteryNote != nil)
    }

    @Test func theReportShowsBatteryAndMemory() {
        // 5% every 30 minutes for 3 hours, and 2 MB more each hour.
        let entries = (0...180).map { minute -> LogEntry in
            let level = 0.9 - 0.05 * Double(minute / 30)
            return sample(Double(minute) * 60, battery: level, mb: 20 + Double(minute) / 30)
        }
        let text = SessionReport(entries: entries).markdown
        #expect(text.contains("| Battery | 10.0 ± 0.1% per hour, over 2.5 h |"))
        #expect(text.contains("| Memory | start 20.0 MB, peak 26.0 MB, end 26.0 MB |"))
        #expect(text.contains("| Memory growth | +2.00 MB per hour |"))
    }

    @Test func lockedTimeAddsUpAcrossUnlocks() {
        let r = SessionReport(entries: [
            LogEntry(t: 0, kind: .sessionStarted), LogEntry(t: 10, kind: .screenLocked),
            LogEntry(t: 40, kind: .screenUnlocked), LogEntry(t: 40.1, kind: .screenUnlocked),
            LogEntry(t: 60, kind: .screenLocked), LogEntry(t: 100, kind: .sessionStopped),
        ])
        #expect(r.lockedSeconds == 70)
    }

    @Test func beingKilledBeforeAnyAudioLosesEverything() {
        let r = SessionReport(entries: [LogEntry(t: 0, kind: .sessionStarted), LogEntry(t: 50, kind: .sessionRecovered)])
        #expect(r.elapsed == 50 && r.captured == 0 && r.gaps.map(\.cause) == [.appTerminated])
    }

    @Test func aGapInsideTheLostFileIsNotCountedTwice() {
        let r = SessionReport(entries: [
            LogEntry(t: 0, kind: .sessionStarted), .firstBuffer(at: 0, captured: 0), .segmentOpened(at: 0, file: "1"),
            .gap(RawGap(start: 100, end: 110, kind: .missing), at: 110), .segmentClosed(at: 300, file: "1", length: 290),
            .segmentOpened(at: 300, file: "2"), .gap(RawGap(start: 320, end: 330, kind: .missing), at: 330),
            LogEntry(t: 400, kind: .sessionRecovered),
        ])
        #expect(r.lost == 110 && r.gaps.count == 2 && abs(r.unaccounted) < 0.001)
    }

    @Test func theLoggedStartTimeWins() {
        let logged = Date(timeIntervalSince1970: 1_800_000_000), fromName = logged.addingTimeInterval(5.5 * 3600)
        #expect(SessionReport(entries: [LogEntry(t: 0, kind: .sessionStarted, date: logged)], startedAt: fromName).startedAt == logged)
        #expect(SessionReport(entries: [], startedAt: fromName).startedAt == fromName)
    }

    @Test func csvFilesQuoteWhatNeedsIt() {
        let r = SessionReport(entries: [
            LogEntry(t: 10, kind: .writeFailed, detail: "Disk 1: \"Full\", try later"),
            .gap(RawGap(start: 10, end: 12.5, kind: .missing), at: 12.5), sample(60, battery: 0.85, mb: 20),
            sample(120, battery: nil, mb: 21.5, charging: true),
        ])
        #expect(r.gapsCSV == """
            start_s,end_s,duration_s,cause,also_seen,evidence
            10.00,12.50,2.50,Couldn't write the file,,"+0.0s writeFailed (Disk 1: ""Full"", try later)"

            """)
        #expect(r.samplesCSV == """
            t_s,battery_percent,charging,memory_mb,thermal,input,recording
            60.00,85,false,20.00,nominal,MicrophoneBuiltIn,true
            120.00,,true,21.50,nominal,MicrophoneBuiltIn,true

            """)
    }
}

@Suite struct JournalTests {
    private let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)

    @Test func countsLinesInARowThatWereNotSaved() throws {
        defer { try? FileManager.default.removeItem(at: url) }
        let journal = try Journal(url: url)
        // JSON has no way to write this number.
        journal.append(LogEntry(t: .nan, kind: .appForeground))
        journal.append(LogEntry(t: .nan, kind: .appForeground))
        #expect(journal.failedWrites == 2)
        journal.append(LogEntry(t: 1, kind: .appForeground))
        #expect(journal.failedWrites == 0)
        #expect(try Journal.read(url).entries.count == 1)
    }

    @Test func aDamagedLineIsCountedAndReported() throws {
        defer { try? FileManager.default.removeItem(at: url) }
        try Data("{\"t\":0,\"kind\":\"sessionStarted\"}\nnonsense\n{\"t\":9,\"kind\":\"sessionStopped\"}\n".utf8).write(to: url)
        let log = try Journal.read(url)
        #expect(log.entries.count == 2 && log.skippedLines == 1)
        let r = SessionReport(entries: log.entries, skippedLines: log.skippedLines)
        #expect(r.markdown.contains("| Log lines that couldn't be read | 1 |"))
    }

    @Test func aMissingLogIsAnError() {
        #expect(throws: (any Error).self) { try Journal.read(url) }
        #expect(throws: (any Error).self) { try Journal.recoverIfNeeded(url) }
    }

    @Test func aFinishedLogIsNotTouched() throws {
        defer { try? FileManager.default.removeItem(at: url) }
        do {
            let journal = try Journal(url: url)
            journal.append(LogEntry(t: 0, kind: .sessionStarted))
            for i in 1...100 { journal.append(LogEntry(t: Double(i), kind: .appForeground)) }
            journal.append(LogEntry(t: 101, kind: .sessionStopped))
        }
        let before = try Data(contentsOf: url)
        try Journal.recoverIfNeeded(url)
        #expect(try Data(contentsOf: url) == before)
    }
}
