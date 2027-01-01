import AVFAudio
import CallKit
import RecorderCore
import UIKit
import os

/// Runs one recording session at a time and carries out what `RecoveryPolicy` decides.
///
/// All state below is only touched on `queue`, except `published`. Audio notifications arrive on other
/// threads, and tearing down an AVAudioEngine from inside its own notification can deadlock, so every
/// handler hops to `queue` first.
final class Recorder: NSObject, @unchecked Sendable {
    typealias State = RecoveryPolicy.State

    struct Snapshot {
        var state: State = .idle
        var elapsed = 0.0
        var gapCount = 0
        var gapSeconds = 0.0
        var bluetoothConnected = false
        /// The session being recorded, so the list can leave it out.
        var activeSessionID: SessionFolder.ID?
        /// How long there has been no audio, if that's happening right now.
        var ongoingGap = 0.0
        /// Why the last session stopped by itself.
        var failure: String?
    }

    enum StartError: LocalizedError {
        case microphoneDenied, noInput, storageFull, noActiveSession
        var errorDescription: String? {
            switch self {
            case .microphoneDenied: "Allow microphone access in Settings to record."
            case .noInput: "No microphone is available right now."
            case .storageFull: "Free up at least 500 MB of storage to record."
            case .noActiveSession: "There is no session to record."
            }
        }
    }

    /// Enough for a long recording, and for iOS to keep working normally.
    private static let minimumFreeSpace: Int64 = 500_000_000

    private let queue = DispatchQueue(label: "recorder")
    private let session = AVAudioSession.sharedInstance()
    private let calls = CXCallObserver()
    private let backgroundTime = BackgroundTime()
    /// First used in `init`, before any other thread can reach it.
    private lazy var alerts = UserAlerts { [weak self] problem in
        guard let self else { return }
        self.queue.async { self.log(.alertFailed, problem) }
    }

    private var policy = RecoveryPolicy()
    private var state: State { policy.state }
    private var failure: String?
    private var engine: AVAudioEngine?
    /// Set for as long as there is a session, whatever state the recording is in.
    private var active: ActiveSession?

    private var timer: DispatchSourceTimer?
    private var lastSample = 0.0
    private var rebuildPending = false
    private var activeCalls: Set<UUID> = []
    private var route = ""
    private var promptStyle = AVAudioSession.PromptStyle.normal
    /// What the screen reads. It never waits for `queue`, which iOS can hold up while audio starts.
    private let published = OSAllocatedUnfairLock<Published>(uncheckedState: Published())

    private struct ActiveSession {
        let id: SessionFolder.ID
        let journal: Journal
        let writer: SegmentWriter
        /// When it started, on `SystemClock`.
        let origin: Double

        /// Seconds since it started.
        var elapsed: Double { SystemClock.now() - origin }
    }

    private struct Published {
        var snapshot = Snapshot()
        var active: ActiveSession?
    }

    override init() {
        super.init()
        // If the app was killed while paused, its alert is still repeating.
        alerts.cancelAll()
        calls.setDelegate(self, queue: queue)
        observe()
    }

    var snapshot: Snapshot {
        let latest = published.withLockUnchecked { $0 }
        var snapshot = latest.snapshot
        guard snapshot.state != .idle, let active = latest.active else { return snapshot }
        let status = active.writer.status
        snapshot.elapsed = active.elapsed
        snapshot.ongoingGap = status.ongoingGap(at: snapshot.elapsed)
        snapshot.gapCount = status.gapCount + (snapshot.ongoingGap > 0 ? 1 : 0)
        snapshot.gapSeconds = status.gapSeconds + snapshot.ongoingGap
        return snapshot
    }

    private func publish() {
        let latest = Published(
            snapshot: Snapshot(state: state, bluetoothConnected: route.contains("Bluetooth"),
                               activeSessionID: active?.id, failure: failure),
            active: active)
        published.withLockUnchecked { $0 = latest }
    }

    // MARK: Start and stop

    @MainActor
    func start() async throws {
        guard await AVAudioApplication.requestRecordPermission() else { throw StartError.microphoneDenied }
        // Recording works without alerts, so a refusal is only logged.
        try await startSession(alertProblem: await UserAlerts.requestPermission())
    }

    /// The part that needs no answers from the user, so tests can run it. `alertProblem` says why
    /// alerts won't work, if they won't.
    @MainActor
    func startSession(alertProblem: String?) async throws {
        UIDevice.current.isBatteryMonitoringEnabled = true
        let device = DeviceReadings.deviceName
        try await withCheckedThrowingContinuation { (done: CheckedContinuation<Void, Error>) in
            queue.async {
                done.resume(with: Result { try self.begin(device: device, alertProblem: alertProblem) })
            }
        }
    }

    func stop() {
        queue.async { self.end(failure: nil) }
    }

    private func end(failure: String?) {
        guard state != .idle else { return }
        takeSample()
        timer?.cancel()
        timer = nil
        tearDownEngine()
        active?.writer.finish()
        log(.sessionStopped, failure)
        active = nil
        self.failure = failure
        // Last, because it gives back the background time that saving the files may need.
        send(.stopped)
        try? session.setActive(false, options: .notifyOthersOnDeactivation)
    }

    private func begin(device: String, alertProblem: String?) throws {
        guard state == .idle else { return }
        defer { publish() }
        try checkFreeSpace()
        defer { if state == .idle { try? session.setActive(false) } }
        try activateSession()

        let folder = try SessionStore.create()
        route = currentRoute()
        promptStyle = session.promptStyle
        activeCalls = []
        failure = nil
        alerts.cancelAll()
        do {
            let origin = SystemClock.now(), journal = try Journal(url: folder.log)
            journal.append(LogEntry(t: 0, kind: .sessionStarted, detail: device, date: Date()))
            let writer = SegmentWriter(folder: folder.url, toSessionTime: { $0 - origin }, log: journal.append)
            active = ActiveSession(id: folder.id, journal: journal, writer: writer, origin: origin)
            if let alertProblem { log(.alertFailed, alertProblem) }
            try startEngine()
        } catch {
            active = nil
            try? SessionStore.delete(folder)
            throw error
        }
        send(.started)
        startTimer()
    }

    private func checkFreeSpace() throws {
        let values = try? URL.documentsDirectory.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        guard let free = values?.volumeAvailableCapacityForImportantUsage else { return }
        if free < Self.minimumFreeSpace { throw StartError.storageFull }
    }

    private func activateSession() throws {
        // `.mixWithOthers`: a session that would silence other apps can't be activated from the
        // background, which is exactly where we are when a call ends with the phone locked.
        // Without `.allowBluetoothHFP`, AirPods can only play sound. The iPhone's microphone keeps recording.
        try session.setCategory(.playAndRecord, mode: .default, options: [.mixWithOthers, .allowBluetoothA2DP])
        // A ringing phone shouldn't stop the recording. Answering it still does.
        try? session.setPrefersNoInterruptionsFromSystemAlerts(true)
        // Bigger buffers mean fewer wake-ups, which saves battery. Latency doesn't matter here.
        try? session.setPreferredIOBufferDuration(0.1)
        try session.setActive(true)
        useBuiltInMicrophone()
    }

    /// Wired and USB headsets would otherwise take over the input.
    private func useBuiltInMicrophone() {
        guard let current = session.currentRoute.inputs.first, current.portType != .builtInMic,
              let builtIn = session.availableInputs?.first(where: { $0.portType == .builtInMic }) else { return }
        try? session.setPreferredInput(builtIn)
    }

    // MARK: Engine

    /// Always builds a new engine. Reusing one after a call can leave a tap that is never called again.
    private func startEngine() throws {
        tearDownEngine()
        guard let writer = active?.writer else { throw StartError.noActiveSession }
        let engine = AVAudioEngine()
        let format = engine.inputNode.outputFormat(forBus: 0)
        // installTap raises an exception that Swift can't catch if there is no input.
        guard format.sampleRate > 0, format.channelCount > 0 else { throw StartError.noInput }
        let number = writer.beginEngine()
        engine.inputNode.installTap(onBus: 0, bufferSize: AVAudioFrameCount(format.sampleRate * GapDetector.bufferLength),
                                    format: format) { buffer, time in
            writer.handle(buffer, time: time, engine: number)
        }
        engine.prepare()
        do {
            try engine.start()
        } catch {
            engine.inputNode.removeTap(onBus: 0)
            throw error
        }
        self.engine = engine
        log(.engineStarted, "\(currentInput()) \(Int(format.sampleRate)) Hz")
    }

    private func tearDownEngine() {
        if let engine {
            engine.inputNode.removeTap(onBus: 0)
            engine.stop()
        }
        engine = nil
        active?.writer.closeSegment()
    }

    private func startEngine(activating: Bool) {
        do {
            if activating { try activateSession() }
            try startEngine()
        } catch {
            log(.engineStartFailed, error.logDescription)
            send(.engineFailed)
            return
        }
        send(.engineStarted)
    }

    // MARK: Recovery

    /// Every disruption goes through here. `RecoveryPolicy` decides, and this carries it out.
    private func send(_ event: RecoveryPolicy.Event) {
        let actions = policy.handle(event, at: SystemClock.now())
        publish()
        for action in actions {
            switch action {
            case .stopEngine: tearDownEngine()
            case .restartEngine: startEngine(activating: false)
            case .activateAndStartEngine: startEngine(activating: true)
            case .retry(let delay, let number):
                queue.asyncAfter(deadline: .now() + delay) { [self] in send(.retryDue(number)) }
            case .scheduleAlert: alerts.scheduleRepeatingPaused()
            case .alertNow: alerts.showPaused()
            case .cancelAlerts: alerts.cancelAll()
            case .logWatchdog(let problem): log(.watchdogFired, problem)
            case .stopBecauseSavingFails:
                end(failure: "Recording stopped because it couldn't be saved. Your iPhone's storage may be full.")
                alerts.showStoppedBecauseSavingFailed()
            case .beginBackgroundTime:
                backgroundTime.begin { [active] in
                    if let active { active.journal.append(LogEntry(t: active.elapsed, kind: .backgroundTimeExpired)) }
                }
            case .endBackgroundTime: backgroundTime.end()
            }
        }
    }

    private func interruptionBegan(_ reason: String) {
        guard let active, state != .interrupted else { return }
        active.journal.append(.interruptionBegan(at: active.elapsed, reason: reason, calls: activeCallCount))
        send(.interruptionBegan)
        notePromptStyle()
        queue.asyncAfter(deadline: .now() + 1) { [self] in notePromptStyle() }
    }

    private func interruptionEnded(_ recommendation: String) {
        guard state != .idle else { return }
        log(.interruptionEnded, recommendation)
        notePromptStyle()
        // The recommendation is about playback. The user asked for a recording, so always try.
        send(.interruptionEnded)
    }

    /// Asked for each time, not counted from events, because one can be missed while suspended.
    private var activeCallCount: Int { calls.calls.filter { !$0.hasEnded }.count }

    // MARK: Watchdog and sampling

    private func startTimer() {
        lastSample = 0
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now(), repeating: 5, leeway: .seconds(1))
        timer.setEventHandler { [weak self] in self?.tick() }
        timer.resume()
        self.timer = timer
    }

    private func tick() {
        guard let active else { return }
        if SystemClock.now() - lastSample >= Sample.interval { takeSample() }
        let status = active.writer.status
        send(.checked(.init(lastBuffer: status.lastArrival, lastRealAudio: status.lastRealAudio, zeroRun: status.zeroRun,
                            failedSaves: max(status.failedSaves, active.journal.failedWrites))))
    }

    private func takeSample() {
        guard let active else { return }
        lastSample = SystemClock.now()
        let sample = DeviceReadings.sample(input: currentInput(), recording: state == .recording)
        active.journal.append(.sample(sample, at: active.elapsed))
    }

    // MARK: Observing the system

    private func observe() {
        on(AVAudioSession.didBecomeInactiveNotification) { recorder, note in
            let context = note.userInfo?[AVAudioSession.deactivationContextKey] as? AVAudioSession.DeactivationContext
            guard context?.source == .system else { return }
            let reason = context?.interruptionContext.map { "reason \($0.reason.rawValue)" } ?? "no reason given"
            recorder.interruptionBegan(reason)
        }
        on(AVAudioSession.resumptionRecommendationNotification) { recorder, note in
            let context = note.userInfo?[AVAudioSession.resumptionContextKey] as? AVAudioSession.ResumptionContext
            recorder.interruptionEnded(context?.recommendation == .shouldResume ? "should resume" : "should not resume")
        }

        on(AVAudioSession.routeChangeNotification) { recorder, note in
            guard recorder.state != .idle else { return }
            let reason = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt ?? 0
            let old = recorder.route
            recorder.route = recorder.currentRoute()
            recorder.log(.routeChanged, RouteDetail.make(old: old, new: recorder.route, reason: "reason \(reason)"))
            recorder.publish()
            if recorder.state == .recording { recorder.useBuiltInMicrophone() }
        }

        // The engine stops itself when the input's format changes, for example when the audio route changes.
        on(.AVAudioEngineConfigurationChange) { recorder, note in
            guard let engine = recorder.engine, note.object as? AVAudioEngine === engine else { return }
            recorder.log(.engineConfigChanged, engine.isRunning ? "still running" : "stopped")
            // Several of these can arrive for one change.
            guard !engine.isRunning, !recorder.rebuildPending else { return }
            recorder.rebuildPending = true
            recorder.queue.asyncAfter(deadline: .now() + 0.2) {
                recorder.rebuildPending = false
                if recorder.engine?.isRunning != true { recorder.send(.engineStopped) }
            }
        }

        on(AVAudioSession.mediaServicesWereResetNotification) { recorder, _ in
            guard recorder.state != .idle else { return }
            recorder.log(.mediaServicesReset)
            recorder.send(.audioSystemReset)
        }

        on(UIApplication.didBecomeActiveNotification) { recorder, _ in
            guard recorder.state != .idle else { return }
            recorder.log(.appForeground)
            // The last resort: iOS lets an app start recording again once it's on screen.
            recorder.send(.appOpened(callActive: recorder.activeCallCount > 0))
        }
        on(UIApplication.didEnterBackgroundNotification) { recorder, _ in recorder.log(.appBackground) }
        // Only sent on phones with a passcode.
        on(UIApplication.protectedDataWillBecomeUnavailableNotification) { recorder, _ in recorder.log(.screenLocked) }
        on(UIApplication.protectedDataDidBecomeAvailableNotification) { recorder, _ in recorder.log(.screenUnlocked) }
    }

    private func on(_ name: Notification.Name, _ handler: @escaping (Recorder, Notification) -> Void) {
        NotificationCenter.default.addObserver(forName: name, object: nil, queue: nil) { [weak self] note in
            guard let self else { return }
            self.queue.async { handler(self, note) }
        }
    }

    private func currentInput() -> String {
        session.currentRoute.inputs.first?.portType.rawValue ?? "none"
    }

    private func currentRoute() -> String {
        "\(currentInput()) to \(session.currentRoute.outputs.first?.portType.rawValue ?? "none")"
    }

    private func notePromptStyle() {
        let style = session.promptStyle
        guard state != .idle, style != promptStyle else { return }
        promptStyle = style
        let name = switch style {
        case .normal: "normal"
        case .short: "short"
        case .none: "none"
        @unknown default: "unknown"
        }
        log(.promptStyleChanged, name)
    }

    // MARK: Logging

    private func log(_ kind: LogEntry.Kind, _ detail: String? = nil) {
        guard let active else { return }
        active.journal.append(LogEntry(t: active.elapsed, kind: kind, detail: detail))
    }
}

extension Recorder: CXCallObserverDelegate {
    /// Delivered on `queue`. This is how a gap gets labelled as a phone call: the audio session
    /// only says that something interrupted it.
    func callObserver(_ callObserver: CXCallObserver, callChanged call: CXCall) {
        guard state != .idle else { return }
        if call.hasEnded {
            guard activeCalls.remove(call.uuid) != nil else { return }
            log(.callEnded)
            send(.callEnded(anotherCallActive: activeCallCount > 0))
        } else if activeCalls.insert(call.uuid).inserted {
            log(.callStarted, call.isOutgoing ? "outgoing" : "incoming")
        }
    }
}
