import Foundation

/// Decides what to do when something disturbs the recording. It only makes decisions: the app
/// reports what happened, carries out the actions in order, and reports back whether they worked.
/// Keeping iOS out of it means every rule here can be tested without a phone.
public struct RecoveryPolicy: Sendable {
    public enum State: Equatable, Sendable {
        case idle
        case recording
        /// Something else has the microphone.
        case interrupted
        /// Trying to get the microphone back.
        case resuming
        /// iOS refused every attempt. Opening the app, or the end of the interruption, tries again.
        case needsUser
    }

    public enum Event: Equatable, Sendable {
        case started, stopped
        case interruptionBegan, interruptionEnded
        case callEnded(anotherCallActive: Bool)
        case appOpened(callActive: Bool)
        /// The audio system restarted, so the session has to be set up again.
        case audioSystemReset
        /// The engine stopped by itself, for example because AirPods changed the input.
        case engineStopped
        /// The results of `restartEngine` and `activateAndStartEngine`.
        case engineStarted, engineFailed
        case retryDue(Int)
        case checked(Health)
    }

    public enum Action: Equatable, Sendable {
        case stopEngine
        case restartEngine
        case activateAndStartEngine
        /// Send `retryDue` with this number after the delay.
        case retry(after: Double, number: Int)
        /// Repeats until cancelled. iOS delivers it even if the app is suspended.
        case scheduleAlert
        case alertNow
        case cancelAlerts
        case logWatchdog(String)
        case stopBecauseSavingFails
        /// Asked for once when a pause starts and once when recovery starts, never while waiting.
        /// Asking again each time iOS takes the time back can get the app killed.
        case beginBackgroundTime, endBackgroundTime
    }

    /// What the app sees when it checks on the recording every few seconds.
    public struct Health: Equatable, Sendable {
        /// When the last buffer arrived, and the last one that wasn't all zeros.
        public var lastBuffer: Double?
        public var lastRealAudio: Double?
        /// Length of the run of zeros in progress.
        public var zeroRun: Double
        /// Saves that failed in a row.
        public var failedSaves: Int

        public init(lastBuffer: Double?, lastRealAudio: Double?, zeroRun: Double, failedSaves: Int) {
            self.lastBuffer = lastBuffer
            self.lastRealAudio = lastRealAudio
            self.zeroRun = zeroRun
            self.failedSaves = failedSaves
        }
    }

    /// Adds up to about 10 seconds. iOS allows about 30 seconds in the background, and part of that
    /// is already gone when an interruption ends.
    static let retryDelays = [0.3, 1, 2, 3, 4]
    static let restartsBeforeAlert = 3
    static let failedSavesBeforeStopping = 3
    /// Seconds without a buffer, and seconds of only zeros, before the engine is restarted.
    static let quietLimit = 3.0
    static let zeroRunLimit = 10.0

    public private(set) var state = State.idle
    private var failures = 0
    /// Goes up whenever a scheduled retry stops being wanted.
    private var retryNumber = 0
    private var engineStartedAt = 0.0
    private var alertScheduled = false
    private var restarts = 0
    private var restartWait = 0.0
    private var nextRestart = 0.0

    public init() {}

    public mutating func handle(_ event: Event, at now: Double) -> [Action] {
        if event == .started {
            // A retry from the previous session may still be on its way.
            let number = retryNumber
            self = RecoveryPolicy()
            retryNumber = number
            state = .recording
            engineStartedAt = now
            return []
        }
        guard state != .idle else { return [] }

        switch event {
        case .started:
            return []
        case .stopped:
            state = .idle
            retryNumber += 1
            return [.cancelAlerts, .endBackgroundTime]
        case .interruptionBegan:
            guard state != .interrupted else { return [] }
            state = .interrupted
            retryNumber += 1
            return [.beginBackgroundTime, .stopEngine] + scheduleAlert()
        case .interruptionEnded:
            return state == .recording ? [] : resume()
        case .callEnded(let anotherCallActive):
            // The end of an interruption isn't always announced, so don't rely on it.
            return state == .recording || anotherCallActive ? [] : resume()
        case .appOpened(let callActive):
            // During a call every attempt would fail. The end of the call starts them.
            return state == .recording || callActive ? [] : resume()
        case .audioSystemReset:
            return [.stopEngine] + resume()
        case .engineStopped:
            return state == .recording ? [.restartEngine] : []
        case .engineStarted:
            state = .recording
            engineStartedAt = now
            return [.endBackgroundTime]
        case .engineFailed:
            return engineFailed()
        case .retryDue(let number):
            return state == .resuming && number == retryNumber ? [.activateAndStartEngine] : []
        case .checked(let health):
            return state == .recording ? check(health, now) : []
        }
    }

    private mutating func resume() -> [Action] {
        state = .resuming
        failures = 0
        return [.beginBackgroundTime] + scheduleAlert() + [retry()]
    }

    private mutating func retry() -> Action {
        retryNumber += 1
        return .retry(after: Self.retryDelays[failures], number: retryNumber)
    }

    private mutating func engineFailed() -> [Action] {
        // A restart failed while recording. The session itself may need activating again.
        guard state == .resuming else { return [.stopEngine] + resume() }
        failures += 1
        if failures < Self.retryDelays.count { return [.stopEngine, retry()] }
        state = .needsUser
        return [.stopEngine, .alertNow, .endBackgroundTime]
    }

    private mutating func check(_ health: Health, _ now: Double) -> [Action] {
        if health.failedSaves >= Self.failedSavesBeforeStopping { return [.stopBecauseSavingFails] }

        let quiet = now - max(health.lastBuffer ?? 0, engineStartedAt)
        let problem: String
        if quiet > Self.quietLimit {
            problem = String(format: "no buffers for %.0f s", quiet)
        } else if health.zeroRun > Self.zeroRunLimit {
            problem = String(format: "only zeros for %.0f s", health.zeroRun)
        } else {
            // An engine that has started proves nothing. Only real audio means it is working.
            guard let heard = health.lastRealAudio, heard > engineStartedAt else { return [] }
            restarts = 0
            restartWait = 0
            guard alertScheduled else { return [] }
            alertScheduled = false
            return [.cancelAlerts]
        }

        // If a restart doesn't help, wait longer each time instead of draining the battery.
        guard now >= nextRestart || restarts == 0 else { return [] }
        restarts += 1
        restartWait = min(max(10, restartWait * 2), 600)
        nextRestart = now + restartWait
        var actions: [Action] = [.logWatchdog(problem)]
        if restarts == Self.restartsBeforeAlert { actions += scheduleAlert() + [.alertNow] }
        return actions + [.restartEngine]
    }

    private mutating func scheduleAlert() -> [Action] {
        guard !alertScheduled else { return [] }
        alertScheduled = true
        return [.scheduleAlert]
    }
}
