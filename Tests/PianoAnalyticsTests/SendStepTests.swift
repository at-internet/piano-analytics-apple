//
//  SendStepTests.swift
//
//  This SDK is licensed under the MIT license (MIT)
//  Copyright (c) 2015- Applied Technologies Internet SAS (registration number B 403 261 258 - Trade and Companies Register of Bordeaux – France)
//
//  Permission is hereby granted, free of charge, to any person obtaining a copy
//  of this software and associated documentation files (the "Software"), to deal
//  in the Software without restriction, including without limitation the rights
//  to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
//  copies of the Software, and to permit persons to whom the Software is
//  furnished to do so, subject to the following conditions:
//
//  The above copyright notice and this permission notice shall be included in all
//  copies or substantial portions of the Software.
//
//  THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
//  IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
//  FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
//  AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
//  LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
//  OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
//  SOFTWARE.
//

import XCTest
@testable import PianoAnalytics

/// Answers requests with scripted replies and records them
final class StubURLProtocol: URLProtocol {

    enum Reply {
        case status(Int, [String: String])
        case failure(URLError.Code)
    }

    struct Record {
        let url: URL
        let timeout: TimeInterval
        let date: Date
    }

    private static let lock = NSLock()
    private static var replies: [Reply] = []
    private static var records: [Record] = []

    /// Replies are used in order, the last one repeats
    static func reset(_ replies: [Reply]) {
        lock.lock()
        defer { lock.unlock() }
        self.replies = replies
        records = []
    }

    static var requests: [Record] {
        lock.lock()
        defer { lock.unlock() }
        return records
    }

    private static func nextReply(for request: URLRequest) -> Reply {
        lock.lock()
        defer { lock.unlock() }
        records.append(Record(url: request.url!, timeout: request.timeoutInterval, date: Date()))
        return replies.count > 1 ? replies.removeFirst() : replies[0]
    }

    override class func canInit(with request: URLRequest) -> Bool {
        return true
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        return request
    }

    override func startLoading() {
        switch StubURLProtocol.nextReply(for: request) {
        case .status(let code, let headers):
            let response = HTTPURLResponse(url: request.url!, statusCode: code, httpVersion: "HTTP/1.1", headerFields: headers)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocolDidFinishLoading(self)
        case .failure(let code):
            client?.urlProtocol(self, didFailWithError: URLError(code))
        }
    }

    override func stopLoading() {
    }
}

class SendStepTests: XCTestCase {

    private var directory: URL!

    private let policy = SendStep.Policy(
        requestTimeout: 30,
        resourceTimeout: 60,
        maxAttempts: 3,
        retryDelay: 0.01,
        maxRetryDelay: 2,
        minPause: 0.3,
        maxPause: 0.6,
        maxRetryAfter: 5
    )

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("SendStepTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        StubURLProtocol.reset([.status(200, [:])])
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    // MARK: Helpers

    private func makeStep(_ customize: ((inout PA.ExtendedConfiguration) -> Void)? = nil) -> SendStep {
        var ec = PA.ExtendedConfiguration()
        ec.configureURLSession = { $0.protocolClasses = [StubURLProtocol.self] }
        customize?(&ec)
        return SendStep(ec: ec, policy: policy)
    }

    /// Creates one stored file per name, as StorageStep would
    private func makeModel(_ names: [String], intervalMs: Int = 0) -> Model {
        let m = Model()
        m.configuration.set(ConfigurationKey.OfflineSendInterval, value: String(intervalMs))
        m.configuration.set(ConfigurationKey.OfflineEncryptionMode, value: EncryptionMode.None.rawValue)
        for name in names {
            let url = fileURL(name)
            FileManager.default.createFile(atPath: url.path, contents: Data("stored".utf8))
            m.storage[url.absoluteString] = BuiltModel(uri: "https://collect.test/event?file=\(name)", body: "{\"events\":[]}", chunks: nil, mustBeSaved: false)
        }
        return m
    }

    private func send(_ step: SendStep, _ model: Model) {
        var m = model
        _ = step.processSendEvents(m: &m, p: nil)
    }

    private func fileURL(_ name: String) -> URL {
        return directory.appendingPathComponent(name)
    }

    private func fileExists(_ name: String) -> Bool {
        return FileManager.default.fileExists(atPath: fileURL(name).path)
    }

    private func sentFiles() -> [String] {
        return StubURLProtocol.requests.compactMap {
            URLComponents(url: $0.url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "file" }?.value
        }
    }

    private func waitUntil(timeout: TimeInterval = 5, file: StaticString = #filePath, line: UInt = #line, _ condition: () -> Bool) {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() && Date() < deadline {
            Thread.sleep(forTimeInterval: 0.01)
        }
        XCTAssertTrue(condition(), "condition not met within \(timeout) s", file: file, line: line)
    }

    /// Leaves time for unexpected extra requests
    private func settle() {
        Thread.sleep(forTimeInterval: 0.2)
    }

    // MARK: Outcome

    func testOutcome() {
        func http(_ code: Int, _ headers: [String: String] = [:]) -> HTTPURLResponse {
            return HTTPURLResponse(url: URL(string: "https://collect.test")!, statusCode: code, httpVersion: "HTTP/1.1", headerFields: headers)!
        }

        XCTAssertEqual(SendStep.outcome(response: http(200), error: nil), .delivered)
        XCTAssertEqual(SendStep.outcome(response: http(204), error: nil), .delivered)
        XCTAssertEqual(SendStep.outcome(response: http(302), error: nil), .delivered)

        XCTAssertEqual(SendStep.outcome(response: http(408), error: nil), .notDelivered(retryAfter: nil))
        XCTAssertEqual(SendStep.outcome(response: http(429, ["Retry-After": "7"]), error: nil), .notDelivered(retryAfter: 7))
        XCTAssertEqual(SendStep.outcome(response: http(503, ["Retry-After": "-3"]), error: nil), .notDelivered(retryAfter: 0))
        XCTAssertEqual(SendStep.outcome(response: http(503, ["Retry-After": "soon"]), error: nil), .notDelivered(retryAfter: nil))
        guard case .notDelivered(let retryAfter?) = SendStep.outcome(response: http(503, ["Retry-After": "Fri, 31 Dec 2100 23:59:59 GMT"]), error: nil) else {
            return XCTFail("HTTP-date Retry-After is ignored")
        }
        XCTAssertGreaterThan(retryAfter, 0)

        for code in [400, 401, 403, 404, 413, 500, 502, 504] {
            XCTAssertEqual(SendStep.outcome(response: http(code), error: nil), .dropped, "\(code)")
        }

        for code: URLError.Code in [.notConnectedToInternet, .cannotFindHost, .dnsLookupFailed, .cannotConnectToHost, .secureConnectionFailed] {
            XCTAssertEqual(SendStep.outcome(response: nil, error: URLError(code)), .notDelivered(retryAfter: nil), "\(code)")
        }
        for code: URLError.Code in [.timedOut, .networkConnectionLost, .badServerResponse, .cancelled] {
            XCTAssertEqual(SendStep.outcome(response: nil, error: URLError(code)), .dropped, "\(code)")
        }
        XCTAssertEqual(SendStep.outcome(response: nil, error: nil), .dropped)
    }

    // MARK: Sending

    func testDeliveredRequestIsSentOnceAndItsFileDeleted() {
        send(makeStep(), makeModel(["a"]))

        waitUntil { StubURLProtocol.requests.count == 1 }
        settle()
        XCTAssertEqual(sentFiles(), ["a"])
        XCTAssertFalse(fileExists("a"))
    }

    func testRequestsFollowStorageOrder() {
        send(makeStep(), makeModel(["f3", "f1", "f5", "f2", "f4"]))

        waitUntil { StubURLProtocol.requests.count == 5 }
        XCTAssertEqual(sentFiles(), ["f1", "f2", "f3", "f4", "f5"])
    }

    func testRequestsAreSpacedByOfflineSendInterval() {
        /// "a" fails three times and the queue pauses: requests queued before the pause must stay spaced after it
        StubURLProtocol.reset([.failure(.cannotConnectToHost), .failure(.cannotConnectToHost), .failure(.cannotConnectToHost), .status(200, [:])])
        let step = makeStep()
        send(step, makeModel(["a", "b", "c"], intervalMs: 200))
        waitUntil { StubURLProtocol.requests.count == 3 }
        /// events tracked one by one arrive in separate flushes
        send(step, makeModel(["d"], intervalMs: 200))
        send(step, makeModel(["e"], intervalMs: 200))

        waitUntil { StubURLProtocol.requests.count == 8 }
        XCTAssertEqual(sentFiles(), ["a", "a", "a", "a", "b", "c", "d", "e"])
        let dates = StubURLProtocol.requests.map(\.date)
        for i in 1..<dates.count {
            XCTAssertGreaterThanOrEqual(dates[i].timeIntervalSince(dates[i - 1]), 0.19, "gap before request \(i)")
        }
    }

    func testFileQueuedTwiceIsSentOnce() {
        let step = makeStep()
        let model = makeModel(["a", "b"])
        send(step, model)
        send(step, model)

        waitUntil { StubURLProtocol.requests.count == 2 }
        settle()
        XCTAssertEqual(sentFiles(), ["a", "b"])
    }

    func testFileDeletedBeforeSendingIsNotSent() throws {
        let model = makeModel(["a"])
        try FileManager.default.removeItem(at: fileURL("a"))
        send(makeStep(), model)

        settle()
        XCTAssertEqual(StubURLProtocol.requests.count, 0)
    }

    func testRequestTimeoutComesFromSessionConfiguration() {
        send(makeStep(), makeModel(["a"]))
        waitUntil { StubURLProtocol.requests.count == 1 }
        XCTAssertEqual(StubURLProtocol.requests.first?.timeout, 30)

        StubURLProtocol.reset([.status(200, [:])])
        let step = makeStep { ec in
            ec.configureURLSession = {
                $0.protocolClasses = [StubURLProtocol.self]
                $0.timeoutIntervalForRequest = 5
            }
        }
        send(step, makeModel(["b"]))
        waitUntil { StubURLProtocol.requests.count == 1 }
        XCTAssertEqual(StubURLProtocol.requests.first?.timeout, 5)
    }

    func testCustomSessionIsCreatedOnceAndNotInvalidated() {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubURLProtocol.self]
        let appSession = URLSession(configuration: config)
        var created = 0
        let step = makeStep { ec in
            ec.urlSession = {
                created += 1
                return appSession
            }
        }

        send(step, makeModel(["a"]))
        waitUntil { StubURLProtocol.requests.count == 1 }
        send(step, makeModel(["b"]))
        waitUntil { StubURLProtocol.requests.count == 2 }
        XCTAssertEqual(created, 1)

        /// creating a task on an invalidated session raises an exception
        let appRequest = expectation(description: "app request")
        appSession.dataTask(with: URL(string: "https://collect.test/app")!) { _, _, _ in
            appRequest.fulfill()
        }.resume()
        wait(for: [appRequest], timeout: 5)
    }

    // MARK: Failures

    func testRejectedOrMaybeReceivedRequestIsNotRetried() {
        let replies: [StubURLProtocol.Reply] = [
            .status(400, [:]), .status(404, [:]), .status(500, [:]), .status(502, [:]), .status(504, [:]),
            .failure(.timedOut), .failure(.networkConnectionLost)
        ]
        for (index, reply) in replies.enumerated() {
            StubURLProtocol.reset([reply])
            let name = "file\(index)"
            send(makeStep(), makeModel([name]))

            waitUntil { StubURLProtocol.requests.count == 1 }
            settle()
            XCTAssertEqual(StubURLProtocol.requests.count, 1, "\(reply)")
            XCTAssertFalse(fileExists(name), "\(reply)")
        }
    }

    func testNotDeliveredRequestIsRetried() {
        StubURLProtocol.reset([.status(503, [:]), .failure(.notConnectedToInternet), .status(200, [:])])
        send(makeStep(), makeModel(["a"]))

        waitUntil { StubURLProtocol.requests.count == 3 }
        settle()
        XCTAssertEqual(sentFiles(), ["a", "a", "a"])
        XCTAssertFalse(fileExists("a"))
    }

    func testRetryAfterIsRespected() {
        StubURLProtocol.reset([.status(429, ["Retry-After": "1"]), .status(200, [:])])
        send(makeStep(), makeModel(["a"]))

        waitUntil { StubURLProtocol.requests.count == 2 }
        let requests = StubURLProtocol.requests
        XCTAssertGreaterThanOrEqual(requests[1].date.timeIntervalSince(requests[0].date), 0.9)
    }

    func testNotDeliveredRequestIsRestoredThenSentAfterPause() throws {
        StubURLProtocol.reset([.failure(.cannotConnectToHost), .failure(.cannotConnectToHost), .failure(.cannotConnectToHost), .status(200, [:])])
        send(makeStep(), makeModel(["a", "b"]))

        /// after the last attempt the request is written back and the queue pauses
        waitUntil { StubURLProtocol.requests.count == 3 }
        waitUntil { fileExists("a") }
        let restored = try XCTUnwrap(PianoAnalyticsUtils.fromJSONData(Data(contentsOf: fileURL("a"))))
        XCTAssertEqual(restored["uri"], "https://collect.test/event?file=a")
        XCTAssertEqual(restored["body"], "{\"events\":[]}")
        XCTAssertTrue(fileExists("b"))

        waitUntil { StubURLProtocol.requests.count == 5 }
        let requests = StubURLProtocol.requests
        XCTAssertGreaterThanOrEqual(requests[3].date.timeIntervalSince(requests[2].date), policy.minPause * 0.9)
        XCTAssertEqual(sentFiles(), ["a", "a", "a", "a", "b"])
        XCTAssertFalse(fileExists("a"))
        XCTAssertFalse(fileExists("b"))
    }

    func testRequestRestoredDuringPauseIsQueuedOnce() {
        StubURLProtocol.reset([.failure(.cannotConnectToHost), .failure(.cannotConnectToHost), .failure(.cannotConnectToHost), .status(200, [:])])
        let step = makeStep()
        let model = makeModel(["a"])
        send(step, model)

        waitUntil { StubURLProtocol.requests.count == 3 }
        waitUntil { fileExists("a") }
        /// a new flush reads the restored file again
        send(step, model)

        waitUntil { StubURLProtocol.requests.count == 4 }
        settle()
        XCTAssertEqual(StubURLProtocol.requests.count, 4)
        XCTAssertFalse(fileExists("a"))
    }
}

class StorageStepTests: XCTestCase {

    func testFileNamesAreUniqueAndChronological() {
        let names = (0..<1000).map { _ in StorageStep.shared.makeFileName() }

        XCTAssertEqual(Set(names).count, names.count)
        XCTAssertEqual(names, names.sorted())
    }

    func testFileDateIsReadFromOldAndNewNames() throws {
        let date = Date(timeIntervalSince1970: 1_797_408_832.967)
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd-HH:mm:ss.SSS"
        formatter.locale = Locale(identifier: "en_US_POSIX")
        let directory = "file:///var/mobile/Documents/"

        let oldName = directory + "PianoAnalytics-Offline-File_" + formatter.string(from: date)
        let newName = directory + StorageStep.shared.makeFileName(date: date)

        XCTAssertEqual(try XCTUnwrap(StorageStep.shared.fileDate(oldName)).timeIntervalSince1970, date.timeIntervalSince1970, accuracy: 0.001)
        XCTAssertEqual(try XCTUnwrap(StorageStep.shared.fileDate(newName)).timeIntervalSince1970, date.timeIntervalSince1970, accuracy: 0.001)
        XCTAssertNil(StorageStep.shared.fileDate(directory + "other-file"))
    }
}
