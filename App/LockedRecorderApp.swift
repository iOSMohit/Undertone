import SwiftUI

@main
struct LockedRecorderApp: App {
    private let recorder: Recorder

    init() {
        // Before a new session can start, so only sessions that were cut short are touched.
        SessionStore.recoverUnfinished()
        recorder = Recorder()
    }

    var body: some Scene {
        WindowGroup { RecordView(recorder: recorder) }
    }
}
