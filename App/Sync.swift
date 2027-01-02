import AVFAudio
import CryptoKit
import RecorderCore
import UIKit

/// Chooses where recordings are uploaded, and connects the syncer to the rest of the app.
///
/// It is off until the user picks a server, so nothing leaves the phone by default.
@MainActor
final class Sync {
    static let shared = Sync()

    enum Destination: String, CaseIterable {
        case off, fake, server
    }

    private(set) var destination: Destination
    private(set) var address: String
    private(set) var fakeServer: FakeServer?
    private var uploader: BackgroundUploader?
    private var syncer: Syncer?
    /// The old server's uploads are still being cancelled. What was chosen last is used after that.
    private var switching = false
    /// iOS wants this called once the app has dealt with the results it was woken up for.
    private var wakeUpFinished: (() -> Void)?

    private static let destinationKey = "syncDestination", addressKey = "syncAddress"
    private static let folder = URL.applicationSupportDirectory.appendingPathComponent("Sync", isDirectory: true)

    private init() {
        let defaults = UserDefaults.standard
        destination = defaults.string(forKey: Self.destinationKey).flatMap(Destination.init) ?? .off
        address = defaults.string(forKey: Self.addressKey) ?? ""
        connect()
    }

    var status: Syncer.Status? { syncer?.status }

    /// Nil unless it is a full web address.
    nonisolated static func url(from address: String) -> URL? {
        guard let url = URL(string: address.trimmingCharacters(in: .whitespaces)),
              ["http", "https"].contains(url.scheme?.lowercased()), url.host()?.isEmpty == false else { return nil }
        return url
    }

    /// Uploads to the old server are cancelled. Each server has its own queue, so switching back
    /// carries on from where that one was.
    func use(_ destination: Destination, address: String) {
        guard destination != self.destination || address != self.address else { return }
        self.destination = destination
        self.address = address
        UserDefaults.standard.set(destination.rawValue, forKey: Self.destinationKey)
        UserDefaults.standard.set(address, forKey: Self.addressKey)

        guard !switching else { return }
        guard let old = syncer else { return connect() }
        let uploader = uploader
        syncer = nil
        fakeServer = nil
        self.uploader = nil
        switching = true
        let done: @Sendable () -> Void = {
            Task { @MainActor in
                self.switching = false
                self.connect()
            }
        }
        old.stop { if let uploader { uploader.close(then: done) } else { done() } }
    }

    func fileFinished(_ url: URL) { syncer?.add(Self.file(at: url)) }
    func recordingDeleted() { syncer?.removeDeletedFiles() }
    /// iOS is also more willing to start uploads while the app is on the screen.
    func appOpened() { syncer?.retryNow(includingRejected: false) }
    func retryNow() { syncer?.retryNow(includingRejected: true) }

    /// iOS woke or relaunched the app because background uploads have ended.
    func wokenForUploads(done: @escaping () -> Void) {
        guard uploader != nil else { return done() }
        wakeUpFinished = done
        // In case the results were delivered before this was called. iOS allows about 30 seconds.
        DispatchQueue.main.asyncAfter(deadline: .now() + 20) { self.finishWakeUp() }
    }

    private func caughtUp() {
        guard let syncer else { return finishWakeUp() }
        // iOS may suspend the app as soon as it is told, so save the results first.
        syncer.whenSaved { Task { @MainActor in self.finishWakeUp() } }
    }

    private func finishWakeUp() {
        wakeUpFinished?()
        wakeUpFinished = nil
    }

    private func connect() {
        let transport: UploadTransport
        let queueName: String
        switch destination {
        case .off:
            return
        case .fake:
            let server = FakeServer(storage: Self.folder.appendingPathComponent("fake-server.json"), sha256: Self.sha256)
            fakeServer = server
            transport = server
            queueName = "fake"
        case .server:
            guard let url = Self.url(from: address) else { return }
            let server = BackgroundUploader(server: url) { Task { @MainActor in self.caughtUp() } }
            uploader = server
            transport = server
            queueName = Self.hex(SHA256.hash(data: Data(url.absoluteString.utf8)).prefix(8))
        }
        let syncer = Syncer(store: Self.folder.appendingPathComponent("queue-\(queueName).json"),
                            recordings: Self.recordings, transport: transport)
        self.syncer = syncer
        syncer.start()
    }

    // MARK: Recordings

    private static let recordings = Recordings(
        all: { SessionStore.all().reversed().flatMap { ((try? $0.audioFiles()) ?? []).map(file) } },
        url: { SessionStore.url(session: $0.session, file: $0.name) },
        // An .m4a can't be opened until it has been closed.
        isComplete: { (try? AVAudioFile(forReading: $0)) != nil },
        sha256: sha256)

    nonisolated private static func file(at url: URL) -> RecordedFile {
        RecordedFile(session: url.deletingLastPathComponent().lastPathComponent, name: url.lastPathComponent)
    }

    @Sendable nonisolated static func sha256(_ url: URL) throws -> String {
        hex(SHA256.hash(data: try Data(contentsOf: url, options: .mappedIfSafe)))
    }

    nonisolated private static func hex(_ bytes: some Sequence<UInt8>) -> String {
        bytes.map { String(format: "%02x", $0) }.joined()
    }
}

/// SwiftUI has no other way to tell iOS when the app is done with background uploads.
final class AppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication, handleEventsForBackgroundURLSession identifier: String,
                     completionHandler: @escaping () -> Void) {
        guard identifier == BackgroundUploader.sessionID else { return completionHandler() }
        Sync.shared.wokenForUploads(done: completionHandler)
    }
}
