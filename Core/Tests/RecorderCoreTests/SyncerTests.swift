import Foundation
import Testing
@testable import RecorderCore

/// Real files and a real queue on disk, with the fake server. "Killing" the app throws away
/// everything in memory and starts again from the disk.
private final class SyncedPhone: @unchecked Sendable {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    var store: URL { folder.appendingPathComponent("sync/queue.json") }
    private(set) var server: FakeServer
    private(set) var syncer: Syncer

    init(_ mode: FakeServer.Mode = .working) throws {
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("audio"), withIntermediateDirectories: true)
        (server, syncer) = Self.launch(folder, mode)
    }

    deinit { try? FileManager.default.removeItem(at: folder) }

    private static func launch(_ folder: URL, _ mode: FakeServer.Mode) -> (FakeServer, Syncer) {
        let audio = folder.appendingPathComponent("audio")
        // Not a real hash, but it changes with the contents.
        let hash: @Sendable (URL) throws -> String = { try Data(contentsOf: $0).base64EncodedString() }
        let server = FakeServer(storage: folder.appendingPathComponent("server.json"), mode: mode, slowness: 30,
                                busyWait: 0.05, sha256: hash)
        let recordings = Recordings(
            all: {
                let names = (try? FileManager.default.contentsOfDirectory(atPath: audio.path)) ?? []
                return names.sorted().map { RecordedFile(session: "s", name: $0) }
            },
            url: { audio.appendingPathComponent($0.name) },
            isComplete: { !((try? Data(contentsOf: $0)) ?? Data()).isEmpty },
            sha256: hash)
        return (server, Syncer(store: folder.appendingPathComponent("sync/queue.json"), recordings: recordings,
                               transport: server, backoff: Backoff(first: 0.01, longest: 0.05)))
    }

    func kill(thenLaunchWith mode: FakeServer.Mode) async {
        await settle()
        // Nothing that was in memory may act again.
        syncer.stop()
        await settle()
        (server, syncer) = Self.launch(folder, mode)
    }

    func write(_ name: String, _ text: String) throws {
        try Data(text.utf8).write(to: folder.appendingPathComponent("audio/\(name)"))
    }

    func record(_ name: String) throws {
        try write(name, "audio \(name)")
        syncer.add(RecordedFile(session: "s", name: name))
    }

    func settle() async {
        await withCheckedContinuation { done in syncer.whenSaved { done.resume() } }
    }

    func waits(for condition: (SyncedPhone) -> Bool) async throws -> Bool {
        for _ in 0..<500 {
            if condition(self) { return true }
            try await Task.sleep(for: .milliseconds(10))
        }
        return false
    }

    var savedItems: [UploadQueue.Item] {
        get throws { try JSONDecoder().decode([UploadQueue.Item].self, from: Data(contentsOf: store)) }
    }
}

@Suite struct SyncerTests {
    @Test func filesRecordedOfflineArriveWhenTheServerIsBack() async throws {
        let phone = try SyncedPhone(.offline)
        phone.syncer.start()
        for number in 1...3 { try phone.record("\(number)") }
        #expect(try await phone.waits { $0.syncer.status.lastProblem == "offline" && $0.syncer.status.pending == 3 })
        #expect(phone.server.stored.keys.isEmpty)
        phone.server.mode = .working
        #expect(try await phone.waits { $0.syncer.status.stored == 3 })
        #expect(phone.server.stored.keys.count == 3)
        #expect(phone.syncer.status.lastProblem == nil)
    }

    @Test(arguments: [FakeServer.Mode.offline, .slow, .failing, .losingReplies, .busy])
    func aKilledAppPicksUpWhereItStopped(mode: FakeServer.Mode) async throws {
        let phone = try SyncedPhone(mode)
        phone.syncer.start()
        for number in 1...3 { try phone.record("\(number)") }
        if mode != .slow { #expect(try await phone.waits { $0.syncer.status.lastProblem != nil }) }
        await phone.kill(thenLaunchWith: .working)
        #expect(try phone.savedItems.count == 3)
        phone.syncer.start()
        #expect(try await phone.waits { $0.syncer.status.stored == 3 })
        #expect(phone.server.stored.keys.count == 3)
    }

    @Test func aLostReplyDoesNotMakeADuplicate() async throws {
        let phone = try SyncedPhone(.losingReplies)
        phone.syncer.start()
        try phone.record("1")
        #expect(try await phone.waits { $0.server.stored.repeats >= 2 })
        phone.server.mode = .working
        #expect(try await phone.waits { $0.syncer.status.stored == 1 })
        #expect(phone.server.stored.keys.count == 1)
    }

    @Test func aFileThatWasNeverQueuedIsFoundAtLaunch() async throws {
        let phone = try SyncedPhone()
        // Killed after closing the first file, and while the second was being written.
        try phone.write("1", "audio")
        try phone.write("2", "")
        phone.syncer.start()
        #expect(try await phone.waits { $0.syncer.status.stored == 1 })
        #expect(phone.syncer.status.pending == 0)
        // Found and sent once, not once for the launch and once for the scan.
        #expect(try phone.savedItems.map(\.attempt) == [1])
    }

    @Test func aDamagedQueueIsRebuiltWithoutDuplicates() async throws {
        let phone = try SyncedPhone()
        phone.syncer.start()
        for number in 1...2 { try phone.record("\(number)") }
        #expect(try await phone.waits { $0.syncer.status.stored == 2 })
        await phone.kill(thenLaunchWith: .working)
        try Data("[{".utf8).write(to: phone.store)
        phone.syncer.start()
        #expect(try await phone.waits { $0.syncer.status.stored == 2 })
        #expect(phone.server.stored.keys.count == 2 && phone.server.stored.repeats == 2)
    }

    @Test func aQueueThatCannotBeReadIsNotReplaced() async throws {
        let phone = try SyncedPhone()
        // A folder in its place, because permissions don't stop a test that runs as root.
        try FileManager.default.createDirectory(at: phone.store, withIntermediateDirectories: true)
        try phone.write("1", "audio")
        phone.syncer.start()
        await phone.settle()
        #expect(phone.syncer.status.storageProblem != nil)
        #expect(phone.server.stored.keys.isEmpty)
        // Opening the app tries again.
        try FileManager.default.removeItem(at: phone.store)
        phone.syncer.retryNow(includingRejected: false)
        #expect(try await phone.waits { $0.syncer.status.stored == 1 && $0.syncer.status.storageProblem == nil })
    }

    @Test func aDeletedFileIsForgotten() async throws {
        let phone = try SyncedPhone(.offline)
        phone.syncer.start()
        for number in 1...2 { try phone.record("\(number)") }
        await phone.settle()
        try FileManager.default.removeItem(at: phone.folder.appendingPathComponent("audio/1"))
        phone.syncer.removeDeletedFiles()
        await phone.settle()
        #expect(try phone.savedItems.map(\.chunk.file.name) == ["2"])
        phone.server.mode = .working
        #expect(try await phone.waits { $0.syncer.status.stored == 1 })
        #expect(phone.syncer.status.pending == 0 && phone.server.stored.keys.count == 1)
    }

    @Test func rejectedFilesAreKeptAndCanBeSentAgain() async throws {
        let phone = try SyncedPhone(.rejecting)
        phone.syncer.start()
        try phone.record("1")
        #expect(try await phone.waits { $0.syncer.status.rejected == 1 })
        phone.server.mode = .working
        phone.syncer.retryNow(includingRejected: true)
        #expect(try await phone.waits { $0.syncer.status.stored == 1 })
    }
}
