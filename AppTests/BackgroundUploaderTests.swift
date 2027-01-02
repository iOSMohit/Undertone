import Foundation
import RecorderCore
import Testing
@testable import Undertone

/// Answers requests inside the app. Background sessions don't allow this, so these tests use an
/// ordinary session.
private final class StubServer: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var requests: [URLRequest] = []
    nonisolated(unsafe) static var answer: (status: Int, headers: [String: String]) = (200, [:])

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        Self.requests.append(request)
        let response = HTTPURLResponse(url: request.url!, statusCode: Self.answer.status, httpVersion: nil,
                                       headerFields: Self.answer.headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocolDidFinishLoading(self)
    }
}

@Suite(.serialized, .timeLimit(.minutes(2))) struct BackgroundUploaderTests {
    private func makeFile(_ text: String) throws -> (URL, Transfer) {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).m4a")
        try Data(text.utf8).write(to: url)
        let file = RecordedFile(session: "2027-01-02_10-00-00", name: "0001.m4a")
        return (url, Transfer(chunk: Chunk(file: file, sha256: try Sync.sha256(url)), attempt: 3))
    }

    /// Uploads one file and returns what the queue would be told.
    private func upload(_ transfer: Transfer, _ file: URL, with uploader: BackgroundUploader) async -> (Transfer, UploadOutcome) {
        await withCheckedContinuation { done in
            uploader.connect(finished: { done.resume(returning: ($0, $1)) },
                             underWay: { _ in uploader.start(transfer, file: file, notBefore: nil) })
        }
    }

    private func stubbedUploader() -> BackgroundUploader {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubServer.self]
        StubServer.requests = []
        return BackgroundUploader(server: URL(string: "http://stub.local/base")!, configuration: configuration)
    }

    @Test func sendsTheFileToAnAddressThatNeverChanges() async throws {
        let (file, transfer) = try makeFile("audio")
        StubServer.answer = (200, ["X-Content-SHA256": transfer.chunk.sha256])
        let (reported, outcome) = await upload(transfer, file, with: stubbedUploader())
        #expect(reported == transfer && outcome == .stored)
        let request = try #require(StubServer.requests.first)
        #expect(request.httpMethod == "PUT")
        #expect(request.url?.absoluteString
            == "http://stub.local/base/chunks/2027-01-02_10-00-00/\(transfer.chunk.sha256)/0001.m4a")
    }

    @Test func passesOnAServersRequestToWait() async throws {
        let (file, transfer) = try makeFile("audio")
        StubServer.answer = (429, ["Retry-After": "60"])
        let (_, outcome) = await upload(transfer, file, with: stubbedUploader())
        #expect(outcome == .failed("server error 429", retryAfter: 60))
    }

    @Test func tellsAForceQuitFromOtherErrors() {
        func cancelled(_ reason: Int) -> NSError {
            NSError(domain: NSURLErrorDomain, code: NSURLErrorCancelled,
                    userInfo: [NSURLErrorBackgroundTaskCancelledReasonKey: reason])
        }
        #expect(BackgroundUploader.outcome(of: cancelled(NSURLErrorCancelledReasonUserForceQuitApplication)) == .interrupted)
        #expect(BackgroundUploader.outcome(of: cancelled(NSURLErrorCancelledReasonInsufficientSystemResources)) != .interrupted)
        #expect(BackgroundUploader.outcome(of: URLError(.networkConnectionLost)) != .interrupted)
    }

    /// Needs `Tools/upload_server.py` running, and its address in UPLOAD_SERVER.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["UPLOAD_SERVER"] != nil))
    func aRealBackgroundSessionReachesARealServer() async throws {
        let server = try #require(ProcessInfo.processInfo.environment["UPLOAD_SERVER"].flatMap(Sync.url))
        let (file, transfer) = try makeFile("audio \(UUID())")
        // Twice: the second one is a repeat, and gets the same answer.
        for _ in 1...2 {
            let uploader = BackgroundUploader(server: server)
            let (reported, outcome) = await upload(transfer, file, with: uploader)
            #expect(reported == transfer && outcome == .stored)
            await withCheckedContinuation { done in uploader.close { done.resume() } }
        }
    }

    @Test(arguments: [("http://my-mac.local:8080", true), ("https://example.com", true), ("my-mac.local", false),
                      ("ftp://example.com", false), ("http://", false), ("", false)])
    func onlyAcceptsFullWebAddresses(address: String, valid: Bool) {
        #expect((Sync.url(from: address) != nil) == valid)
    }
}
