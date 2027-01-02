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

/// Does nothing by itself, so a test can choose when iOS answers.
private final class ManualTransport: UploadTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var calls: [UploadQueue.Action] = []
    private var tellUnderWay: (@Sendable (Set<Transfer>) -> Void)?
    private let sendingAtLaunch: Set<Transfer>
    private let heldAtLaunch: Set<Transfer>
    private var known = false

    init(sending: Set<Transfer>, held: Set<Transfer>) {
        sendingAtLaunch = sending
        heldAtLaunch = held
    }

    var log: [UploadQueue.Action] { lock.withLock { calls } }
    /// Like the real one, it knows nothing about old uploads until iOS has listed them.
    var sending: Set<Transfer> { lock.withLock { known ? sendingAtLaunch : [] } }

    func connect(finished: @escaping @Sendable (Transfer, UploadOutcome) -> Void,
                 underWay: @escaping @Sendable (Set<Transfer>) -> Void) {
        lock.withLock { tellUnderWay = underWay }
    }
    func start(_ transfer: Transfer, file: URL, notBefore: Date?) {
        lock.withLock { calls.append(.start(transfer, notBefore: notBefore)) }
    }
    func cancel(_ transfer: Transfer) { lock.withLock { calls.append(.cancel(transfer)) } }

    func listUploads() {
        let tell = lock.withLock {
            known = true
            return tellUnderWay
        }
        tell?(sendingAtLaunch.union(heldAtLaunch))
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

    @Test func openingTheAppDoesNotDisturbAnUploadFromTheLastLaunch() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = folder.appendingPathComponent("queue.json")
        let files = ["1", "2", "3"].map { RecordedFile(session: "s", name: $0) }
        for file in files { try Data("audio".utf8).write(to: folder.appendingPathComponent(file.name)) }
        var saved = UploadQueue()
        _ = saved.handle(.added(files.prefix(2).map { Chunk(file: $0, sha256: "hash") }), at: Date())
        try JSONEncoder().encode(saved.items).write(to: store)

        // iOS is sending the first and holding back the second. The third was never queued.
        let sent = saved.items[0].transfer, held = saved.items[1].transfer
        let transport = ManualTransport(sending: [sent], held: [held])
        let recordings = Recordings(all: { files }, url: { folder.appendingPathComponent($0.name) },
                                    isComplete: { _ in true }, sha256: { _ in "hash" })
        let syncer = Syncer(store: store, recordings: recordings, transport: transport)
        func settle() async { await withCheckedContinuation { done in syncer.whenSaved { done.resume() } } }

        syncer.start()
        syncer.retryNow(includingRejected: false)
        await settle()
        let new = Transfer(chunk: Chunk(file: files[2], sha256: "hash"), attempt: 1)
        #expect(transport.log == [.start(new, notBefore: nil)])
        transport.listUploads()
        await settle()
        let again = Transfer(chunk: held.chunk, attempt: held.attempt + 1)
        #expect(transport.log == [.start(new, notBefore: nil), .cancel(held), .start(again, notBefore: nil)])
    }
}
