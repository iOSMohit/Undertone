import Testing
@testable import RecorderCore

/// Stands in for the app: carries out the actions on a pretend phone and a pretend clock.
private struct Phone {
    var policy = RecoveryPolicy()
    var now = 0.0
    /// Whether iOS would let the app have the microphone.
    var microphoneAvailable = true
    var micIsSilent = false
    /// The engine says it is running but delivers nothing.
    var engineIsStalled = false
    var retries: [(due: Double, number: Int)] = []
    var alerting = false
    var immediateAlerts = 0
    var starts: [Double] = []
    var stoppedForSaving = false
    var backgroundRequests = 0
    var hasBackgroundTime = false
    private var engineRunning = false
    private var lastBuffer: Double?
    private var lastReal: Double?
    private var zerosSince: Double?
    var failedSaves = 0

    init() {
        engineRunning = true
        send(.started)
    }

    mutating func send(_ event: RecoveryPolicy.Event) {
        for action in policy.handle(event, at: now) {
            switch action {
            case .stopEngine: engineRunning = false
            case .restartEngine, .activateAndStartEngine:
                starts.append(now)
                zerosSince = nil
                engineRunning = microphoneAvailable
                send(microphoneAvailable ? .engineStarted : .engineFailed)
            case .retry(let delay, let number): retries.append((now + delay, number))
            case .scheduleAlert: alerting = true
            case .alertNow: immediateAlerts += 1
            case .cancelAlerts: alerting = false
            case .logWatchdog: break
            case .beginBackgroundTime:
                backgroundRequests += 1
                hasBackgroundTime = true
            case .endBackgroundTime: hasBackgroundTime = false
            case .stopBecauseSavingFails:
                stoppedForSaving = true
                send(.stopped)
            }
        }
    }

    /// Runs the clock in 0.1 s steps, with a check every 5 s like the app.
    mutating func run(_ seconds: Double) {
        for _ in 0..<Int((seconds * 10).rounded()) {
            now += 0.1
            if engineRunning, !engineIsStalled {
                lastBuffer = now
                if micIsSilent { zerosSince = zerosSince ?? now } else { lastReal = now; zerosSince = nil }
            }
            for retry in retries where retry.due <= now { send(.retryDue(retry.number)) }
            retries.removeAll { $0.due <= now }
            if Int((now * 10).rounded()) % 50 == 0 {
                send(.checked(.init(lastBuffer: lastBuffer, lastRealAudio: lastReal,
                                    zeroRun: zerosSince.map { now - $0 } ?? 0, failedSaves: failedSaves)))
            }
        }
    }

    mutating func callBegins() { microphoneAvailable = false; send(.interruptionBegan) }
}

@Suite struct RecoveryPolicyTests {
    @Test func undisturbedRecordingIsLeftAlone() {
        var phone = Phone()
        phone.run(3600)
        #expect(phone.starts.isEmpty && !phone.alerting && phone.policy.state == .recording)
    }

    @Test func comesBackAfterACallThatRefusesTheFirstTry() {
        // What a real iPhone did: refused at 0.3 s, allowed a second later.
        var phone = Phone()
        phone.run(20)
        phone.callBegins()
        #expect(phone.alerting)
        phone.run(60)
        phone.send(.callEnded(anotherCallActive: false))
        phone.run(0.5)
        phone.microphoneAvailable = true
        phone.run(2)
        #expect(phone.policy.state == .recording && phone.starts.count == 2)
        phone.run(5)
        #expect(!phone.alerting && phone.immediateAlerts == 0)
    }

    @Test func triesFitInTheBackgroundTimeAndThenAlert() {
        #expect(RecoveryPolicy.retryDelays.reduce(0, +) < 11)
        var phone = Phone()
        phone.callBegins()
        phone.send(.interruptionEnded)
        phone.run(11)
        #expect(phone.policy.state == .needsUser && phone.immediateAlerts == 1 && phone.alerting)
        phone.microphoneAvailable = true
        phone.send(.appOpened(callActive: false))
        phone.run(10)
        #expect(phone.policy.state == .recording && !phone.alerting)
    }

    @Test func alertStaysUntilThereIsRealAudio() {
        var phone = Phone()
        phone.callBegins()
        phone.microphoneAvailable = true
        phone.micIsSilent = true
        phone.send(.interruptionEnded)
        phone.run(9)
        #expect(phone.policy.state == .recording && phone.alerting)
        phone.micIsSilent = false
        phone.run(5)
        #expect(!phone.alerting)
    }

    @Test func aFailedRestartAndAnAudioResetBothScheduleAnAlert() {
        for event in [RecoveryPolicy.Event.engineStopped, .audioSystemReset] {
            var phone = Phone()
            phone.microphoneAvailable = false
            phone.send(event)
            #expect(phone.policy.state == .resuming && phone.alerting)
        }
    }

    @Test func openingTheAppDuringACallDoesNotUseUpTheTries() {
        var phone = Phone()
        phone.callBegins()
        phone.send(.appOpened(callActive: true))
        phone.run(60)
        #expect(phone.policy.state == .interrupted && phone.starts.isEmpty)
        phone.microphoneAvailable = true
        phone.send(.callEnded(anotherCallActive: false))
        phone.run(1)
        #expect(phone.policy.state == .recording)
    }

    @Test func theEndOfACallIsEnoughAfterGivingUp() {
        var phone = Phone()
        phone.callBegins()
        phone.send(.interruptionEnded)
        phone.run(11)
        #expect(phone.policy.state == .needsUser)
        phone.microphoneAvailable = true
        phone.send(.callEnded(anotherCallActive: true))
        #expect(phone.policy.state == .needsUser)
        phone.send(.callEnded(anotherCallActive: false))
        phone.run(1)
        #expect(phone.policy.state == .recording)
    }

    @Test func aNewInterruptionCancelsARetryInProgress() {
        var phone = Phone()
        phone.callBegins()
        phone.send(.interruptionEnded)
        phone.send(.interruptionBegan)
        phone.run(5)
        #expect(phone.policy.state == .interrupted && phone.starts.isEmpty)
    }

    @Test func aSilentMicrophoneIsRestartedLessAndLessOften() {
        var phone = Phone()
        phone.micIsSilent = true
        phone.run(6 * 3600)
        // It was about 1,550 when the wait didn't grow.
        #expect(phone.starts.count < 50)
        let waits = zip(phone.starts, phone.starts.dropFirst()).map { $1 - $0 }
        // Checks run every 5 s, so two equal waits can differ by one check.
        #expect(zip(waits, waits.dropFirst()).allSatisfy { $1 > $0 - 5.5 })
        #expect(waits[0] < 20 && waits.last! > 599)
        #expect(phone.immediateAlerts == 1 && phone.alerting)
        phone.micIsSilent = false
        phone.run(5)
        #expect(!phone.alerting)
        // The next problem is handled quickly again.
        phone.micIsSilent = true
        let before = phone.starts.count
        phone.run(20)
        #expect(phone.starts.count == before + 1)
    }

    @Test func aStalledEngineIsRestartedWithinSeconds() {
        var phone = Phone()
        phone.run(20)
        phone.engineIsStalled = true
        phone.run(10)
        #expect(phone.starts.count == 1)
        #expect(phone.starts[0] <= 30 && phone.immediateAlerts == 0)
        phone.engineIsStalled = false
        phone.run(600)
        #expect(phone.starts.count == 1 && !phone.alerting)
    }

    @Test func theEndOfAnInterruptionAfterRecoveryIsIgnored() {
        // The order on a real iPhone: the call ends, recording restarts, then iOS says it's over.
        var phone = Phone()
        phone.callBegins()
        phone.run(60)
        phone.microphoneAvailable = true
        phone.send(.callEnded(anotherCallActive: false))
        phone.run(1)
        phone.send(.interruptionEnded)
        phone.send(.appOpened(callActive: false))
        phone.run(10)
        #expect(phone.policy.state == .recording && phone.starts.count == 1)
    }

    @Test func anInterruptionAnnouncedTwiceIsHandledOnce() {
        var phone = Phone()
        phone.callBegins()
        phone.callBegins()
        #expect(phone.policy.state == .interrupted && phone.backgroundRequests == 1)
    }

    @Test func stopsWhenAudioCannotBeSaved() {
        var phone = Phone()
        phone.failedSaves = 2
        phone.run(5)
        #expect(!phone.stoppedForSaving)
        phone.failedSaves = 3
        phone.run(5)
        #expect(phone.stoppedForSaving && phone.policy.state == .idle)
    }

    @Test func backgroundTimeIsNotAskedForAgainDuringALongCall() {
        var phone = Phone()
        phone.callBegins()
        phone.run(600)
        #expect(phone.backgroundRequests == 1)
        phone.microphoneAvailable = true
        phone.send(.callEnded(anotherCallActive: false))
        #expect(phone.backgroundRequests == 2)
        phone.run(1)
        #expect(phone.policy.state == .recording && !phone.hasBackgroundTime)
    }

    @Test func nothingHappensAfterStop() {
        var phone = Phone()
        phone.callBegins()
        phone.send(.interruptionEnded)
        phone.send(.stopped)
        phone.run(60)
        #expect(phone.starts.isEmpty && !phone.alerting && phone.policy.state == .idle)
    }

    @Test func aRetryFromTheLastSessionIsIgnored() {
        var phone = Phone()
        phone.callBegins()
        phone.send(.interruptionEnded)
        phone.send(.stopped)
        phone.send(.started)
        // The old retry comes due 0.2 s before the new one.
        phone.run(0.2)
        phone.send(.interruptionBegan)
        phone.send(.interruptionEnded)
        phone.microphoneAvailable = true
        phone.run(0.2)
        #expect(phone.starts.isEmpty)
        phone.run(0.2)
        #expect(phone.starts.count == 1 && phone.policy.state == .recording)
    }
}
