import SwiftUI
import RecorderCore

struct RecordView: View {
    let recorder: Recorder
    @State private var sessions = SessionStore.all()
    @State private var starting = false
    @State private var error: String?
    @State private var deleting: SessionFolder?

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
                .onAppear { reload(now) }
            }
            .navigationTitle("Undertone")
            .navigationDestination(for: SessionFolder.self) { ReportView(folder: $0) }
            .alert("Delete this recording?", isPresented: .constant(deleting != nil), presenting: deleting) { session in
                Button("Delete", role: .destructive) {
                    SessionStore.delete(session)
                    deleting = nil
                    reload(recorder.snapshot)
                }
                Button("Cancel", role: .cancel) { deleting = nil }
            } message: { _ in
                Text("Its audio and report will be removed. This can't be undone.")
            }
            .alert("Couldn't start recording", isPresented: .constant(error != nil)) {
                Button("OK") { error = nil }
            } message: {
                Text(error ?? "")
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
                Text(SessionReport.clock(now.elapsed)).font(.largeTitle.monospacedDigit())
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
            do { try await recorder.start() } catch { self.error = error.localizedDescription }
            starting = false
        }
    }

    /// Leaves out the session being recorded: its log isn't finished.
    private func reload(_ now: Recorder.Snapshot) {
        let all = SessionStore.all()
        sessions = now.state == .idle ? all : Array(all.dropFirst())
    }
}

struct ReportView: View {
    let folder: SessionFolder
    @State private var report: SessionReport?
    @State private var files: [URL] = []

    var body: some View {
        List {
            if let report {
                Section("Summary") {
                    LabeledContent("Length", value: SessionReport.clock(report.elapsed))
                    LabeledContent("Screen locked", value: SessionReport.clock(report.lockedSeconds))
                    LabeledContent("Lost", value: String(format: "%.1f s in %d gaps", report.lost, report.gaps.count))
                    if let battery = report.battery {
                        LabeledContent("Battery", value: String(format: "%.1f ± %.1f%% per hour", battery.percentPerHour, battery.uncertainty))
                    }
                    if let memory = report.memory {
                        LabeledContent("Peak memory", value: String(format: "%.1f MB", memory.peakMB))
                    }
                    if let note = report.batteryNote { Text(note).foregroundStyle(.secondary) }
                }
                Section("Gaps") {
                    if report.gaps.isEmpty { Text("None") }
                    ForEach(Array(report.gaps.enumerated()), id: \.offset) { _, gap in
                        VStack(alignment: .leading) {
                            Text(gap.cause.rawValue)
                            Text("\(SessionReport.clock(gap.start)), \(gap.duration, specifier: "%.2f") s")
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                Section {
                    ShareLink("Share the report", items: files)
                    ShareLink("Share the audio", items: folder.audioFiles)
                }
            } else {
                ProgressView()
            }
        }
        .navigationTitle(folder.startedAt?.formatted(date: .abbreviated, time: .shortened) ?? folder.id)
        .task {
            let folder = folder
            let result = await Task.detached {
                let report = SessionStore.report(for: folder)
                return (report, SessionStore.export(report, folder: folder))
            }.value
            (report, files) = result
        }
    }
}
