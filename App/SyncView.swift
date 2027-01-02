import RecorderCore
import SwiftUI

struct SyncView: View {
    let sync: Sync
    @State private var destination = Sync.Destination.off
    @State private var address = ""

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { _ in
            Form {
                Section {
                    Picker("Upload to", selection: $destination) {
                        Text("Nowhere").tag(Sync.Destination.off)
                        Text("Fake server").tag(Sync.Destination.fake)
                        Text("My server").tag(Sync.Destination.server)
                    }
                    if destination == .server {
                        TextField("http://my-mac.local:8080", text: $address)
                            .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                            .onSubmit(apply)
                        Button("Use this address", action: apply)
                            .disabled(Sync.url(from: address) == nil || (address == sync.address && sync.destination == .server))
                    }
                } footer: {
                    Text(footer)
                }
                if let status = sync.status { statusSection(status) }
                if let server = sync.fakeServer { fakeServerSection(server) }
            }
        }
        .navigationTitle("Sync")
        .onAppear {
            destination = sync.destination
            address = sync.address
        }
        .onChange(of: destination) { if destination != .server || Sync.url(from: address) != nil { apply() } }
    }

    private var footer: String {
        switch destination {
        case .off: "Recordings stay on this iPhone."
        case .fake: "Runs inside the app, and only notes which files arrive. It stops when the app is suspended, and carries on when you open it."
        case .server: "All finished recordings on this iPhone are uploaded to this address. iOS decides when, and can wait for Wi-Fi or a charger."
        }
    }

    private func apply() { sync.use(destination, address: address) }

    private func statusSection(_ status: Syncer.Status) -> some View {
        Section("Files") {
            LabeledContent("Uploaded", value: "\(status.stored)")
            LabeledContent("Waiting", value: "\(status.pending)")
            if status.rejected > 0 { LabeledContent("Refused by the server", value: "\(status.rejected)") }
            if let next = status.nextTry, next > .now {
                LabeledContent("Next try") { Text(next, style: .relative) }
            }
            if let problem = status.lastProblem { LabeledContent("Last problem", value: problem) }
            if let problem = status.storageProblem {
                Text("The upload queue couldn't be read or saved. \(problem)").foregroundStyle(.red)
            }
            Button("Try again now") { sync.retryNow() }.disabled(status.pending + status.rejected == 0)
        }
    }

    private func fakeServerSection(_ server: FakeServer) -> some View {
        Section("Fake server") {
            Picker("Behaviour", selection: Binding(get: { server.mode }, set: { server.mode = $0 })) {
                ForEach(FakeServer.Mode.allCases, id: \.self) { Text(name($0)).tag($0) }
            }
            LabeledContent("Files it has", value: "\(server.stored.keys.count)")
            LabeledContent("Repeats it ignored", value: "\(server.stored.repeats)")
        }
    }

    private func name(_ mode: FakeServer.Mode) -> String {
        switch mode {
        case .working: "Working"
        case .offline: "Offline"
        case .slow: "Slow, 10 s a file"
        case .failing: "Failing, error 503"
        case .losingReplies: "Stores files, loses replies"
        case .busy: "Busy, asks for 60 s"
        case .rejecting: "Refusing, error 400"
        }
    }
}
