import Foundation
import Testing
@testable import RecorderCore

private func chunk(_ number: Int, session: String = "a") -> Chunk {
    Chunk(file: RecordedFile(session: session, name: "\(number).m4a"), sha256: "hash\(number)")
}

/// A pretend clock, and no randomness unless a test asks for it.
private struct Uploads {
    var queue = UploadQueue(jitter: { 0 })
    var now = Date(timeIntervalSince1970: 1_000_000)

    mutating func retryNow(includingRejected: Bool = false, sending: Set<Transfer> = []) -> [UploadQueue.Action] {
        send(.retryNow(includingRejected: includingRejected, sending: sending))
    }

    mutating func send(_ event: UploadQueue.Event) -> [UploadQueue.Action] { queue.handle(event, at: now) }

    /// Fails the current attempt and returns how long the next one waits.
    mutating func fail(_ outcome: UploadOutcome = .failed("down")) -> Double? {
        guard case .start(_, let date)? = send(.finished(queue.items[0].transfer, outcome)).first else { return nil }
        return date?.timeIntervalSince(now) ?? 0
    }
}

@Suite struct UploadQueueTests {
    @Test func everythingIsHandedOverAtOnceAndOnlyOnce() {
        var uploads = Uploads()
        #expect(uploads.send(.added([chunk(1), chunk(2)])).count == 2)
        #expect(uploads.send(.added([chunk(2), chunk(3), chunk(3)])).count == 1)
        #expect(uploads.queue.items.map(\.chunk) == [chunk(1), chunk(2), chunk(3)])
    }

    @Test func eachFailureWaitsTwiceAsLongUpToAnHour() {
        var uploads = Uploads()
        _ = uploads.send(.added([chunk(1)]))
        #expect((1...11).map { _ in uploads.fail() } == [10, 20, 40, 80, 160, 320, 640, 1280, 2560, 3600, 3600])
    }

    @Test func itNeverGivesUpOnATemporaryProblem() {
        var uploads = Uploads()
        _ = uploads.send(.added([chunk(1)]))
        for _ in 1...5000 { #expect(uploads.fail() != nil) }
    }

    @Test func jitterTakesOffUpToHalf() {
        let backoff = Backoff()
        #expect(backoff.delay(failures: 3, jitter: 0) == 40)
        #expect(backoff.delay(failures: 3, jitter: 1) == 20)
    }

    @Test func aServerCanAskForALongerWaitButNotAShorterOne() {
        var uploads = Uploads()
        _ = uploads.send(.added([chunk(1)]))
        #expect(uploads.fail(.failed("busy", retryAfter: 300)) == 300)
        #expect(uploads.retryNow(includingRejected: true).isEmpty)
        #expect(uploads.fail(.failed("busy", retryAfter: 1)) == 20)
        #expect(uploads.fail(.failed("busy", retryAfter: 1e9)) == UploadQueue.longestWait)
    }

    @Test func openingTheAppCutsAWaitShort() {
        var uploads = Uploads()
        _ = uploads.send(.added([chunk(1)]))
        _ = uploads.fail()
        let waiting = uploads.queue.items[0].transfer
        let next = Transfer(chunk: chunk(1), attempt: waiting.attempt + 1)
        #expect(uploads.retryNow() == [.cancel(waiting), .start(next, notBefore: nil)])
        // The cancelled attempt reports back, and that changes nothing.
        #expect(uploads.send(.finished(waiting, .failed("cancelled"))).isEmpty)
        #expect(uploads.fail() == 20)
    }

    @Test func openingTheAppHandsOverAgainWhatHasNotStartedSending() {
        var uploads = Uploads()
        _ = uploads.send(.added([chunk(1), chunk(2)]))
        let first = uploads.queue.items[0].transfer, second = uploads.queue.items[1].transfer
        #expect(uploads.retryNow(sending: [first])
            == [.cancel(second), .start(Transfer(chunk: chunk(2), attempt: second.attempt + 1), notBefore: nil)])
        #expect(uploads.queue.items.map(\.failures) == [0, 0])
    }

    @Test func aRejectedFileWaitsForTheUser() {
        var uploads = Uploads()
        _ = uploads.send(.added([chunk(1)]))
        #expect(uploads.fail(.rejected("server error 400")) == nil)
        #expect(uploads.queue.items[0].state == .rejected)
        #expect(uploads.send(.launched(underWay: [])).isEmpty)
        #expect(uploads.retryNow().isEmpty)
        #expect(uploads.retryNow(includingRejected: true).count == 1)
    }

    @Test func aLaunchRestartsOnlyWhatIsNoLongerUnderWay() {
        var uploads = Uploads()
        _ = uploads.send(.added([chunk(1), chunk(2), chunk(3)]))
        let items = uploads.queue.items
        _ = uploads.send(.finished(items[2].transfer, .stored))
        let stray = Transfer(chunk: chunk(9), attempt: 1)
        let actions = uploads.send(.launched(underWay: [items[0].transfer, stray]))
        #expect(actions == [.cancel(stray), .start(Transfer(chunk: chunk(2), attempt: items[1].attempt + 1), notBefore: nil)])
    }

    @Test func aLaunchKeepsTheRestOfAWait() {
        var uploads = Uploads()
        _ = uploads.send(.added([chunk(1)]))
        _ = uploads.fail(.failed("busy", retryAfter: 300))
        let due = uploads.now.addingTimeInterval(300)
        uploads.now.addTimeInterval(100)
        #expect(uploads.send(.launched(underWay: [])) == [.start(uploads.queue.items[0].transfer, notBefore: due)])
        #expect(uploads.queue.items[0].serverAskedToWait)
        // The clock was set back a year.
        uploads.now.addTimeInterval(-31_536_000)
        _ = uploads.send(.launched(underWay: []))
        #expect(uploads.queue.items[0].notBefore == uploads.now.addingTimeInterval(UploadQueue.longestWait))
    }

    @Test func aLateSuccessCountsAndStopsTheRepeat() {
        var uploads = Uploads()
        _ = uploads.send(.added([chunk(1)]))
        let first = uploads.queue.items[0].transfer
        _ = uploads.send(.launched(underWay: []))
        let second = uploads.queue.items[0].transfer
        #expect(uploads.send(.finished(first, .stored)) == [.cancel(second)])
        #expect(uploads.send(.finished(second, .stored)).isEmpty)
        #expect(uploads.send(.finished(second, .failed("cancelled"))).isEmpty)
        #expect(uploads.queue.items.map(\.state) == [.stored])
    }

    @Test func aFailureReportedLateAtLaunchStillWaits() {
        var uploads = Uploads()
        _ = uploads.send(.added([chunk(1)]))
        for failures in 1...5 {
            let reported = uploads.queue.items[0].transfer
            _ = uploads.send(.launched(underWay: []))
            let replacement = uploads.queue.items[0].transfer
            let actions = uploads.send(.finished(reported, .failed("busy", retryAfter: 300)))
            #expect(actions == [.cancel(replacement), .start(uploads.queue.items[0].transfer,
                                                             notBefore: uploads.now.addingTimeInterval(300))])
            #expect(uploads.queue.items[0].failures == failures)
            #expect(uploads.send(.finished(reported, .failed("busy"))).isEmpty) // Counted once.
        }
    }

    @Test func aRefusalReportedLateAtLaunchStopsTheRepeat() {
        var uploads = Uploads()
        _ = uploads.send(.added([chunk(1)]))
        let reported = uploads.queue.items[0].transfer
        _ = uploads.send(.launched(underWay: []))
        let replacement = uploads.queue.items[0].transfer
        #expect(uploads.send(.finished(reported, .rejected("no"))) == [.cancel(replacement)])
        #expect(uploads.queue.items[0].state == .rejected)
    }

    @Test func aForceQuitIsNotAFailure() {
        var uploads = Uploads()
        _ = uploads.send(.added([chunk(1)]))
        #expect(uploads.fail(.interrupted) == 0)
        #expect(uploads.queue.items[0].failures == 0)
    }

    @Test func deletedFilesAreCancelledAndForgotten() {
        var uploads = Uploads()
        _ = uploads.send(.added([chunk(1), chunk(2)]))
        let items = uploads.queue.items
        _ = uploads.send(.finished(items[1].transfer, .stored))
        #expect(uploads.send(.removed([chunk(1), chunk(2)])) == [.cancel(items[0].transfer)])
        #expect(uploads.queue.items.isEmpty)
        #expect(uploads.send(.finished(items[0].transfer, .stored)).isEmpty)
    }

    @Test(arguments: [
        (200, "HASH1", UploadOutcome.stored),
        (201, "hash1", .stored),
        (200, nil, .failed("the server didn't confirm the file")),
        (200, "other", .failed("the server didn't confirm the file")),
        (429, nil, .failed("server error 429", retryAfter: 7)),
        (503, nil, .failed("server error 503", retryAfter: 7)),
        (400, nil, .rejected("server error 400")),
        (413, nil, .rejected("server error 413")),
    ] as [(Int, String?, UploadOutcome)])
    func readsTheServersAnswer(status: Int, hash: String?, expected: UploadOutcome) {
        #expect(UploadOutcome(status: status, storedHash: hash, retryAfter: "7", expected: chunk(1)) == expected)
    }
}
