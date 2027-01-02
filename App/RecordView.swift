import SwiftUI
import RecorderCore

struct RecordView: View {
    let recorder: Recorder
    let sync: Sync
    @Environment(\.scenePhase) private var scenePhase
    @State private var sessions: [SessionFolder] = []
    @State private var starting = false
    @State private var problem: Problem?
    @State private var deleting: SessionFolder?

    private static let recoverOnce: Void = SessionStore.recoverUnfinished()

    private enum Screen { case sync }

    private struct Problem {
        let title: String
        let message: String
    }

    var body: some View {
        NavigationStack {
            // SwiftUI pauses this while the screen is locked, so it costs nothing overnight.
            TimelineView(.periodic(from: .now, by: 1)) { _ in
                let now = recorder.snapshot
                List {
                    Section {
                        status(now)
                        button(now)
                    } footer: {
                        Text("Undertone records with the iPhone's microphone only. AirPods and other headset microphones aren't supported, so keep the iPhone near the sound you want to record.")
                    }
                    Section { NavigationLink("Sync", value: Screen.sync) }
                    Section("Sessions") {
                        if sessions.isEmpty {
                            Text("Finished recordings appear here with their report.").foregroundStyle(.secondary)
                        }
                        ForEach(sessions) { session in
                            NavigationLink(value: session) { Text(session.startedAt ?? .now, format: .dateTime) }
                                .swipeActions(allowsFullSwipe: false) {
                                    // Not a destructive role, which would hide the row before the answer.
                                    Button("Delete") { deleting = session }.tint(.red)
                                }
                        }
                    }
                }
                .onChange(of: now.state == .idle) { reload(now) }
                .onAppear {
                    // Closes the log of any session that was cut short. It waits for a screen because
                    // iOS can launch the app for an upload, and the recording isn't noticed as
                    // missing until the user opens the app. Nothing can start recording before this.
                    _ = Self.recoverOnce
                    reload(now)
                }
            }
            .onChange(of: scenePhase) { if scenePhase == .active { sync.appOpened() } }
            .navigationTitle("Undertone")
            .navigationDestination(for: Screen.self) { _ in SyncView(sync: sync) }
            .navigationDestination(for: SessionFolder.self) { ReportView(folder: $0) }
            .alert("Delete this recording?", isPresented: .constant(deleting != nil), presenting: deleting) { session in
                Button("Delete", role: .destructive) {
                    deleting = nil
                    do {
                        try SessionStore.delete(session)
                        sync.recordingDeleted()
                    } catch {
                        problem = Problem(title: "Couldn't delete the recording", message: error.localizedDescription)
                    }
                    reload(recorder.snapshot)
                }
                Button("Cancel", role: .cancel) { deleting = nil }
            } message: { _ in
                Text("Its audio and report will be removed. This can't be undone.")
            }
            .alert(problem?.title ?? "", isPresented: .constant(problem != nil), presenting: problem) { _ in
                Button("OK") { problem = nil }
            } message: { problem in
                Text(problem.message)
            }
        }
    }

    private func status(_ now: Recorder.Snapshot) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title(now.state)).font(.headline)
            if let failure = now.failure, now.state == .idle {
                Text(failure).foregroundStyle(.red)
            }
            if now.state != .idle {
                Text(formatDuration(now.elapsed)).font(.largeTitle.monospacedDigit())
                Text("\(now.gapCount) gaps, \(now.gapSeconds, specifier: "%.1f") s lost")
                if now.ongoingGap > 0 {
                    Text("No audio for \(now.ongoingGap, specifier: "%.0f") s").foregroundStyle(.red)
                }
                if now.bluetoothConnected {
                    Text("Bluetooth audio is connected. Still using the iPhone's microphone.").foregroundStyle(.secondary)
                }
            }
        }
        .accessibilityElement(children: .combine)
    }

    private func button(_ now: Recorder.Snapshot) -> some View {
        Button(role: now.state == .idle ? nil : .destructive) {
            if now.state == .idle { start() } else { recorder.stop() }
        } label: {
            Text(now.state == .idle ? "Start recording" : "Stop recording").frame(maxWidth: .infinity)
        }
        .disabled(starting)
    }

    private func title(_ state: Recorder.State) -> String {
        switch state {
        case .idle: "Ready"
        case .recording: "Recording"
        case .interrupted: "Paused by a call, Siri or another app"
        case .resuming: "Getting the microphone back"
        case .needsUser: "Paused. iOS wouldn't give the microphone back"
        }
    }

    private func start() {
        starting = true
        Task {
            do {
                try await recorder.start()
            } catch {
                problem = Problem(title: "Couldn't start recording", message: error.localizedDescription)
            }
            starting = false
        }
    }

    /// Leaves out the session being recorded: its log isn't finished.
    private func reload(_ now: Recorder.Snapshot) {
        sessions = SessionStore.all(except: now.activeSessionID)
    }
}

struct ReportView: View {
    let folder: SessionFolder
    @State private var result: Result<Contents, Error>?

    private struct Contents {
        let report: SessionReport
        let audioFiles: [URL]
        /// The report can still be shown if its files couldn't be saved.
        let reportFiles: Result<[URL], Error>
    }

    var body: some View {
        List {
            switch result {
            case .success(let contents):
                let report = contents.report
                Section("Summary") {
                    LabeledContent("Length", value: formatDuration(report.elapsed))
                    LabeledContent("Screen locked", value: formatDuration(report.lockedSeconds))
                    LabeledContent("Lost", value: String(format: "%.1f s in %d gaps", report.lost, report.gaps.count))
                    if let battery = report.battery {
                        LabeledContent("Battery", value: String(format: "%.1f ± %.1f%% per hour", battery.percentPerHour, battery.uncertainty))
                    }
                    if let memory = report.memory {
                        LabeledContent("Peak memory", value: String(format: "%.1f MB", memory.peakMB))
                    }
                    if report.skippedLines > 0 {
                        Text("\(report.skippedLines) lines of the log couldn't be read, so this report may be incomplete.")
                            .foregroundStyle(.secondary)
                    }
                    if let note = report.batteryNote { Text(note).foregroundStyle(.secondary) }
                }
                Section("Gaps") {
                    if report.gaps.isEmpty { Text("None") }
                    ForEach(Array(report.gaps.enumerated()), id: \.offset) { _, gap in
                        VStack(alignment: .leading) {
                            Text(gap.cause.rawValue)
                            Text("\(formatDuration(gap.start)), \(gap.duration, specifier: "%.2f") s")
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                Section {
                    switch contents.reportFiles {
                    case .success(let files):
                        ShareLink("Share the report", items: files)
                    case .failure(let error):
                        Text("The report couldn't be saved for sharing. \(error.localizedDescription)").foregroundStyle(.red)
                    }
                    ShareLink("Share the audio", items: contents.audioFiles)
                }
            case .failure(let error):
                Text("This recording's log couldn't be read. \(error.localizedDescription)").foregroundStyle(.red)
            case nil:
                ProgressView()
            }
        }
        .navigationTitle(folder.startedAt?.formatted(date: .abbreviated, time: .shortened) ?? folder.id)
        .task {
            let folder = folder
            result = await Task.detached {
                Result {
                    let report = try SessionStore.report(for: folder)
                    return Contents(report: report, audioFiles: try folder.audioFiles(),
                                    reportFiles: Result { try SessionStore.export(report, folder: folder) })
                }
            }.value
        }
    }
}
