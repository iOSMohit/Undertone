import SwiftUI

@main
struct UndertoneApp: App {
    @UIApplicationDelegateAdaptor private var delegate: AppDelegate
    private let recorder: Recorder
    private let sync = Sync.shared

    init() {
        // At every launch, because iOS may have launched the app to hand over finished uploads.
        // `Sync` has to exist by then.
        recorder = Recorder { url in Task { @MainActor in Sync.shared.fileFinished(url) } }
    }

    var body: some Scene {
        WindowGroup { RecordView(recorder: recorder, sync: sync) }
    }
}
