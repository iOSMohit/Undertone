import AVFAudio
import CallKit
import RecorderCore
import UIKit
import UserNotifications

/// Runs one recording session at a time and brings it back after interruptions.
///
/// All state below is only touched on `queue`. Audio notifications arrive on other threads, and
/// tearing down an AVAudioEngine from inside its own notification can deadlock, so every handler
/// hops to `queue` first.
final class Recorder: NSObject, @unchecked Sendable {
    enum State: Equatable {
        case idle
        case recording
        /// Something else has the microphone.
        case interrupted
        /// Trying to get the microphone back.
        case resuming
        /// iOS refused every attempt. Opening the app tries again.
        case needsUser
    }

    struct Snapshot {
        var state: State = .idle
        var elapsed = 0.0
        var gapCount = 0
        var gapSeconds = 0.0
        var input = ""
        var startedAt: Date?
    }

    enum StartError: LocalizedError {
        case microphoneDenied, noInput
        var errorDescription: String? {
            switch self {
            case .microphoneDenied: "Allow microphone access in Settings to record."
            case .noInput: "No microphone is available right now."
            }
        }
    }

    private static let retryDelays: [Double] = [0.3, 1, 2, 4, 8, 15]
    private static let pausedNotification = "paused"

    private let queue = DispatchQueue(label: "recorder")
    private let session = AVAudioSession.sharedInstance()
    private let calls = CXCallObserver()

    private var state = State.idle
    private var engine: AVAudioEngine?
    private var writer: SegmentWriter?
    private var journal: Journal?
    private var origin = 0.0
    private var startedAt: Date?
    private var useBluetoothMic = true

    private var timer: DispatchSourceTimer?
    private var lastSample = 0.0
    private var engineStartedAt = 0.0
    private var rebuildPending = false
    private var restartBackoff = 0.0
    private var nextRestartAllowed = 0.0
    /// Changes whenever the state does, so a retry that was already scheduled knows it is stale.
    private var attempt = 0
    private var activeCalls: Set<UUID> = []
    private var input = "none"
    private var promptStyle = AVAudioSession.PromptStyle.normal
    private var backgroundTask = UIBackgroundTaskIdentifier.invalid

    override init() {
        super.init()
        calls.setDelegate(self, queue: queue)
        observe()
    }

    var snapshot: Snapshot {
        queue.sync {
            let status = writer?.status
            return Snapshot(state: state, elapsed: state == .idle ? 0 : Clock.now() - origin,
                            gapCount: status?.gapCount ?? 0, gapSeconds: status?.gapSeconds ?? 0,
                            input: input, startedAt: startedAt)
        }
    }

    // MARK: Start and stop

    @MainActor
    func start(useBluetoothMic: Bool) async throws {
        guard await AVAudioApplication.requestRecordPermission() else { throw StartError.microphoneDenied }
        _ = try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])
        UIDevice.current.isBatteryMonitoringEnabled = true
        let device = "\(Self.modelIdentifier), iOS \(UIDevice.current.systemVersion)"
        try await withCheckedThrowingContinuation { (done: CheckedContinuation<Void, Error>) in
            queue.async {
                done.resume(with: Result { try self.begin(useBluetoothMic: useBluetoothMic, device: device) })
            }
        }
    }

    func stop() {
        queue.async { [self] in
            guard state != .idle else { return }
            takeSample()
            setState(.idle)
            timer?.cancel()
            timer = nil
            tearDownEngine()
            writer?.finish()
            log(.sessionStopped)
            writer = nil
            journal = nil
            cancelPausedNotification()
            endBackgroundTask()
            try? session.setActive(false, options: .notifyOthersOnDeactivation)
        }
    }

    private func begin(useBluetoothMic: Bool, device: String) throws {
        guard state == .idle else { return }
        self.useBluetoothMic = useBluetoothMic
        defer { if state == .idle { try? session.setActive(false) } }
        try configureSession()
        try session.setActive(true)

        let folder = try SessionStore.create()
        origin = Clock.now()
        startedAt = Date()
        journal = try Journal(url: folder.log)
        log(.sessionStarted, "\(device), Bluetooth microphone \(useBluetoothMic ? "on" : "off")")
        let origin = origin, journal = journal
        writer = SegmentWriter(folder: folder.url, toSessionTime: { $0 - origin }) { kind, detail, gap, seconds in
            journal?.append(LogEntry(t: Clock.now() - origin, kind: kind, detail: detail, gap: gap, seconds: seconds))
        }
        input = currentInput()
        promptStyle = session.promptStyle
        activeCalls = []
        restartBackoff = 0
        nextRestartAllowed = 0
        do {
            try startEngine()
        } catch {
            writer = nil
            self.journal = nil
            try? FileManager.default.removeItem(at: folder.url)
            throw error
        }
        setState(.recording)
        startTimer()
    }

    private func configureSession() throws {
        // `.mixWithOthers`: a session that would silence other apps can't be activated from the
        // background, which is exactly where we are when a call ends with the phone locked.
        var options: AVAudioSession.CategoryOptions = [.mixWithOthers, .allowBluetoothA2DP]
        if useBluetoothMic { options.insert(.allowBluetoothHFP) }
        try session.setCategory(.playAndRecord, mode: .default, options: options)
        // A ringing phone shouldn't stop the recording. Answering it still does.
        try? session.setPrefersNoInterruptionsFromSystemAlerts(true)
        // Bigger buffers mean fewer wake-ups, which saves battery. Latency doesn't matter here.
        try? session.setPreferredIOBufferDuration(0.1)
    }

    // MARK: Engine

    /// Always builds a new engine. Reusing one after a call can leave a tap that is never called again.
    private func startEngine() throws {
        tearDownEngine()
        guard let writer else { return }
        let engine = AVAudioEngine()
        let format = engine.inputNode.outputFormat(forBus: 0)
        // installTap raises an exception that Swift can't catch if there is no input.
        guard format.sampleRate > 0, format.channelCount > 0 else { throw StartError.noInput }
        engine.inputNode.installTap(onBus: 0, bufferSize: AVAudioFrameCount(format.sampleRate * 0.4),
                                    format: format) { buffer, time in
            writer.handle(buffer, time: time)
        }
        engine.prepare()
        do {
            try engine.start()
        } catch {
            engine.inputNode.removeTap(onBus: 0)
            throw error
        }
        self.engine = engine
        engineStartedAt = Clock.now()
        log(.engineStarted, "\(currentInput()) \(Int(format.sampleRate)) Hz")
    }

    private func tearDownEngine() {
        if let engine {
            engine.inputNode.removeTap(onBus: 0)
            engine.stop()
        }
        engine = nil
        writer?.closeSegment()
    }

    private func rebuildEngine() {
        guard state == .recording else { return }
        do {
            try startEngine()
        } catch {
            log(.engineStartFailed, SegmentWriter.describe(error))
            tearDownEngine()
            resume(after: 0)
        }
    }

    // MARK: Interruptions

    private func interruptionBegan(_ reason: String) {
        guard state != .idle, state != .interrupted else { return }
        log(.interruptionBegan, reason)
        beginBackgroundTask()
        setState(.interrupted)
        tearDownEngine()
        // Scheduled now because the app may be suspended for the rest of the interruption.
        notifyPaused(after: 300)
        notePromptStyle()
        queue.asyncAfter(deadline: .now() + 1) { [self] in notePromptStyle() }
    }

    private func interruptionEnded(_ recommendation: String) {
        guard state != .idle else { return }
        log(.interruptionEnded, recommendation)
        notePromptStyle()
        // The recommendation is about playback. The user asked for a recording, so always try.
        if state != .recording { resume(after: 0) }
    }

    private func resume(after failures: Int) {
        beginBackgroundTask()
        setState(.resuming)
        let current = attempt
        queue.asyncAfter(deadline: .now() + Self.retryDelays[failures]) { [self] in
            guard attempt == current, state == .resuming else { return }
            do {
                try configureSession()
                try session.setActive(true)
                try startEngine()
                setState(.recording)
                cancelPausedNotification()
                endBackgroundTask()
            } catch {
                log(.engineStartFailed, SegmentWriter.describe(error))
                tearDownEngine()
                if failures + 1 < Self.retryDelays.count {
                    resume(after: failures + 1)
                } else {
                    setState(.needsUser)
                    notifyPaused(after: 1)
                    endBackgroundTask()
                }
            }
        }
    }

    private func setState(_ new: State) {
        state = new
        attempt += 1
    }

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
        let now = Clock.now()
        if now - lastSample >= 60 { takeSample() }
        guard state == .recording, let status = writer?.status else { return }

        let quiet = now - max(status.lastArrival ?? 0, engineStartedAt)
        let problem: String? = if quiet > 3 {
            String(format: "no buffers for %.0f s", quiet)
        } else if status.zeroRun > 10 {
            String(format: "only zeros for %.0f s", status.zeroRun)
        } else {
            nil
        }
        guard let problem else {
            restartBackoff = 0
            return
        }
        // If a restart doesn't help, wait longer each time instead of draining the battery.
        guard now >= nextRestartAllowed else { return }
        restartBackoff = min(max(10, restartBackoff * 2), 600)
        nextRestartAllowed = now + restartBackoff
        log(.watchdogFired, problem)
        rebuildEngine()
    }

    private func takeSample() {
        lastSample = Clock.now()
        let device = UIDevice.current
        let level = device.batteryLevel
        let thermal = switch ProcessInfo.processInfo.thermalState {
        case .nominal: "nominal"
        case .fair: "fair"
        case .serious: "serious"
        case .critical: "critical"
        @unknown default: "unknown"
        }
        append(LogEntry(t: Clock.now() - origin, kind: .sample, sample: Sample(
            battery: level < 0 ? nil : (Double(level) * 100).rounded() / 100,
            charging: device.batteryState == .charging || device.batteryState == .full,
            memoryBytes: Self.memoryFootprint(), thermal: thermal, input: input, recording: state == .recording)))
    }

    private static func memoryFootprint() -> UInt64 {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return result == KERN_SUCCESS ? info.phys_footprint : 0
    }

    private static let modelIdentifier: String = {
        var system = utsname()
        uname(&system)
        return withUnsafeBytes(of: &system.machine) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
    }()

    // MARK: Observing the system

    private func observe() {
        if #available(iOS 27, *) {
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
        } else {
            on(AVAudioSession.interruptionNotification) { recorder, note in
                guard let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt else { return }
                if raw == AVAudioSession.InterruptionType.began.rawValue {
                    let reason = note.userInfo?[AVAudioSessionInterruptionReasonKey] as? UInt
                    recorder.interruptionBegan(reason.map { "reason \($0)" } ?? "no reason given")
                } else {
                    let options = note.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
                    let resume = AVAudioSession.InterruptionOptions(rawValue: options).contains(.shouldResume)
                    recorder.interruptionEnded(resume ? "should resume" : "should not resume")
                }
            }
        }

        on(AVAudioSession.routeChangeNotification) { recorder, note in
            guard recorder.state != .idle else { return }
            let reason = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt ?? 0
            let old = recorder.input
            recorder.input = recorder.currentInput()
            recorder.log(.routeChanged, RouteDetail.make(old: old, new: recorder.input, reason: "reason \(reason)"))
        }

        // The engine stops itself when the input's format changes, for example when AirPods take over.
        on(.AVAudioEngineConfigurationChange) { recorder, note in
            guard let engine = recorder.engine, note.object as? AVAudioEngine === engine else { return }
            recorder.log(.engineConfigChanged, engine.isRunning ? "still running" : "stopped")
            // Several of these can arrive for one change.
            guard !engine.isRunning, !recorder.rebuildPending else { return }
            recorder.rebuildPending = true
            recorder.queue.asyncAfter(deadline: .now() + 0.2) {
                recorder.rebuildPending = false
                if recorder.engine?.isRunning != true { recorder.rebuildEngine() }
            }
        }

        on(AVAudioSession.mediaServicesWereResetNotification) { recorder, _ in
            guard recorder.state != .idle else { return }
            recorder.log(.mediaServicesReset)
            recorder.tearDownEngine()
            recorder.resume(after: 0)
        }

        on(UIApplication.didBecomeActiveNotification) { recorder, _ in
            guard recorder.state != .idle else { return }
            recorder.log(.appForeground)
            // The last resort: iOS lets an app start recording again once it's on screen.
            if recorder.state != .recording { recorder.resume(after: 0) }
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
        append(LogEntry(t: Clock.now() - origin, kind: kind, detail: detail))
    }

    private func append(_ entry: LogEntry) {
        journal?.append(entry)
    }

    // MARK: Telling the user, and time to do it

    private func notifyPaused(after seconds: Double) {
        let content = UNMutableNotificationContent()
        content.title = "Recording is paused"
        content.body = "Open the app to continue recording."
        content.sound = .default
        UNUserNotificationCenter.current().add(UNNotificationRequest(
            identifier: Self.pausedNotification, content: content,
            trigger: UNTimeIntervalNotificationTrigger(timeInterval: seconds, repeats: false)))
    }

    private func cancelPausedNotification() {
        let center = UNUserNotificationCenter.current()
        center.removePendingNotificationRequests(withIdentifiers: [Self.pausedNotification])
        center.removeDeliveredNotifications(withIdentifiers: [Self.pausedNotification])
    }

    private func beginBackgroundTask() {
        guard backgroundTask == .invalid else { return }
        backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "resume recording") { [weak self] in
            self?.queue.sync { self?.endBackgroundTask() }
        }
    }

    private func endBackgroundTask() {
        guard backgroundTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(backgroundTask)
        backgroundTask = .invalid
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
            // The end of an interruption isn't always announced, so don't rely on it.
            if activeCalls.isEmpty, state == .interrupted { resume(after: 0) }
        } else if activeCalls.insert(call.uuid).inserted {
            log(.callStarted, call.isOutgoing ? "outgoing" : "incoming")
        }
    }
}
