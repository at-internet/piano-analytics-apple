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

import CryptoKit
import Network
import XCTest
@testable import PianoAnalytics

/// Answers requests with scripted replies and records them
final class StubURLProtocol: URLProtocol {

    enum Reply {
        case status(Int, [String: String])
        case failure(URLError.Code)
        /// The only networks are of a kind the session must not use
        case restricted(URLError.NetworkUnavailableReason)

        static func restrictedError(_ reason: URLError.NetworkUnavailableReason) -> URLError {
            return URLError(.notConnectedToInternet, userInfo: [NSURLErrorNetworkUnavailableReasonKey: reason.rawValue])
        }
    }

    struct Record {
        let method: String?
        let url: URL
        let body: String
        let timeout: TimeInterval
        let headers: [String: String]
        let date: Date
    }

    private static let lock = NSLock()
    private static var replies: [Reply] = []
    private static var records: [Record] = []
    private static var delay: TimeInterval = 0
    private static var failing = Set<String>()
    private static var offline = Set<String>()
    private static var loading = 0
    private static var maxLoading = 0

    /// Replies are used in order, the last one repeats; each one comes after the delay.
    /// Requests for the failing files always get a 500; requests for the offline files fail at once, as without network
    static func reset(_ replies: [Reply], delay: TimeInterval = 0, failing: Set<String> = [], offline: Set<String> = []) {
        lock.lock()
        defer { lock.unlock() }
        self.replies = replies
        self.delay = delay
        self.failing = failing
        self.offline = offline
        records = []
        loading = 0
        maxLoading = 0
    }

    static var requests: [Record] {
        lock.lock()
        defer { lock.unlock() }
        return records
    }

    /// Most requests loading at the same time
    static var maxConcurrentRequests: Int {
        lock.lock()
        defer { lock.unlock() }
        return maxLoading
    }

    /// No request is loading
    static var isIdle: Bool {
        lock.lock()
        defer { lock.unlock() }
        return loading == 0
    }

    private static func start(_ request: URLRequest) -> (Reply, TimeInterval) {
        lock.lock()
        defer { lock.unlock() }
        records.append(Record(method: request.httpMethod, url: request.url!, body: body(of: request), timeout: request.timeoutInterval,
                              headers: request.allHTTPHeaderFields ?? [:], date: Date()))
        loading += 1
        maxLoading = max(maxLoading, loading)
        let file = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "file" })?.value ?? ""
        if offline.contains(file) {
            return (.failure(.notConnectedToInternet), 0)
        }
        if failing.contains(file) {
            return (.status(500, [:]), delay)
        }
        return (replies.count > 1 ? replies.removeFirst() : replies[0], delay)
    }

    /// URLSession gives a protocol the body as a stream
    private static func body(of request: URLRequest) -> String {
        guard let stream = request.httpBodyStream else {
            return String(decoding: request.httpBody ?? Data(), as: UTF8.self)
        }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 65536)
        while case let count = stream.read(&buffer, maxLength: buffer.count), count > 0 {
            data.append(contentsOf: buffer[..<count])
        }
        return String(decoding: data, as: UTF8.self)
    }

    private static func end() {
        lock.lock()
        defer { lock.unlock() }
        loading -= 1
    }

    override class func canInit(with request: URLRequest) -> Bool {
        return true
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        return request
    }

    override func startLoading() {
        let (reply, delay) = StubURLProtocol.start(request)
        guard delay > 0 else {
            finish(reply)
            return
        }
        /// the client must be called on the thread that started loading
        let runLoop = CFRunLoopGetCurrent()
        DispatchQueue.global().asyncAfter(deadline: .now() + delay) {
            CFRunLoopPerformBlock(runLoop, CFRunLoopMode.commonModes.rawValue) {
                self.finish(reply)
            }
            CFRunLoopWakeUp(runLoop)
        }
    }

    override func stopLoading() {
    }

    private func finish(_ reply: Reply) {
        StubURLProtocol.end()
        switch reply {
        case .status(let code, let headers):
            let response = HTTPURLResponse(url: request.url!, statusCode: code, httpVersion: "HTTP/1.1", headerFields: headers)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocolDidFinishLoading(self)
        case .failure(let code):
            client?.urlProtocol(self, didFailWithError: URLError(code))
        case .restricted(let reason):
            client?.urlProtocol(self, didFailWithError: Reply.restrictedError(reason))
        }
    }
}

/// Keeps values in memory: the file of a suite stays in ~/Library/Preferences even when its domain is removed
final class MemoryUserDefaults: UserDefaults {

    private let lock = NSLock()
    private var values: [String: Any] = [:]
    private var readObserver: ((String) -> Void)?

    init() {
        super.init(suiteName: nil)!
    }

    /// Called with the key after each read, before the value is returned
    func observeReads(_ observer: ((String) -> Void)?) {
        lock.lock()
        defer { lock.unlock() }
        readObserver = observer
    }

    override func object(forKey defaultName: String) -> Any? {
        lock.lock()
        let (value, observer) = (values[defaultName], readObserver)
        lock.unlock()
        observer?(defaultName)
        return value
    }

    override func dictionary(forKey defaultName: String) -> [String: Any]? {
        return object(forKey: defaultName) as? [String: Any]
    }

    override func set(_ value: Any?, forKey defaultName: String) {
        lock.lock()
        defer { lock.unlock() }
        values[defaultName] = value
    }

    override func removeObject(forKey defaultName: String) {
        set(nil, forKey: defaultName)
    }
}

/// TCP server on localhost
final class LocalServer {

    enum Behavior {
        /// Reads the start of the request, then closes the connection
        case closeAfterReading
        /// Keeps the connection open and silent, so that a TLS handshake never completes
        case silent
        /// Answers the first request of a connection and closes it without an answer on the next one,
        /// as a connection that died while it was idle
        case answerOnce
        /// Starts an answer with this status, whose body never ends
        case breakOff(Int)
        /// Sends every request to another address with this status
        case redirect(Int, to: String)
    }

    private let listener: NWListener
    private let lock = NSLock()
    private var connections: [NWConnection] = []
    private var received = 0
    private var closed = 0

    /// - Parameter behaviors: one per connection, the last one repeats
    init(_ behaviors: Behavior...) throws {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        listener = try NWListener(using: parameters)
        listener.newConnectionHandler = { [weak self] connection in
            self?.accept(connection, behaviors)
        }
        listener.start(queue: .global())
    }

    deinit {
        listener.cancel()
        connections.forEach { $0.cancel() }
    }

    private func accept(_ connection: NWConnection, _ behaviors: [Behavior]) {
        lock.lock()
        let behavior = behaviors[min(connections.count, behaviors.count - 1)]
        connections.append(connection)
        lock.unlock()
        connection.start(queue: .global())
        switch behavior {
        case .silent:
            return
        case .answerOnce:
            answer(connection, received: "", with: "200 OK\r\nContent-Length: 0\r\n\r\n")
            return
        case .breakOff(let status):
            answer(connection, received: "", with: "\(status) Status\r\nContent-Length: 9\r\n\r\nbody")
            return
        case .redirect(let status, let address):
            answer(connection, received: "", with: "\(status) Status\r\nLocation: \(address)\r\nConnection: close\r\nContent-Length: 0\r\n\r\n")
            return
        case .closeAfterReading:
            break
        }
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { data, _, _, _ in
            if data != nil {
                self.didReceive()
            }
            connection.cancel()
        }
    }

    /// The headers and the body of a request may arrive separately
    private func answer(_ connection: NWConnection, received text: String, with reply: String) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { data, _, _, _ in
            guard let data = data else {
                return
            }
            let text = text + String(decoding: data, as: UTF8.self)
            guard text.hasSuffix("{\"events\":[]}") else {
                self.answer(connection, received: text, with: reply)
                return
            }
            self.didReceive()
            /// after an answer that comes at once, URLSession sometimes closes the connection instead of using it again
            Thread.sleep(forTimeInterval: 0.02)
            connection.send(content: Data("HTTP/1.1 \(reply)".utf8), completion: .contentProcessed { _ in
                connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { data, _, _, _ in
                    if data == nil {
                        self.lock.lock()
                        self.closed += 1
                        self.lock.unlock()
                    }
                    connection.cancel()
                }
            })
        }
    }

    /// Set once the server listens
    var port: UInt16? {
        guard case .ready = listener.state else {
            return nil
        }
        return listener.port?.rawValue
    }

    var requests: Int {
        lock.lock()
        defer { lock.unlock() }
        return received
    }

    /// Connections the client closed after an answer
    var closedConnections: Int {
        lock.lock()
        defer { lock.unlock() }
        return closed
    }

    var connectionCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return connections.count
    }

    private func didReceive() {
        lock.lock()
        defer { lock.unlock() }
        received += 1
    }
}

class SendStepTests: XCTestCase {

    private var directory: URL!
    private let userDefaults = MemoryUserDefaults()
    /// Host of the requests of makeModel, as the queues name it
    private let collectHost = "collect.test:"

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
        /// a reply still on its way would be counted in the next test
        waitUntil { StubURLProtocol.isIdle }
        try? FileManager.default.removeItem(at: directory)
    }

    // MARK: Helpers

    /// A step whose requests are answered by StubURLProtocol, or by the network when `stub` is false
    private func makeStep(policy: SendStep.Policy? = nil, stub: Bool = true, storage: StorageStep = .shared, hasNetwork: Bool = false,
                          _ customize: ((inout PA.ExtendedConfiguration) -> Void)? = nil) -> SendStep {
        var ec = PA.ExtendedConfiguration()
        if stub {
            ec.configureURLSession = { $0.protocolClasses = [StubURLProtocol.self] }
        } else {
            /// a system proxy would answer instead of the local server
            ec.configureURLSession = { $0.connectionProxyDictionary = [:] }
        }
        customize?(&ec)
        return SendStep(ec: ec, policy: policy ?? self.policy, userDefaults: userDefaults, storage: storage, networkCheck: { hasNetwork })
    }

    private func makeAppSession(delegate: URLSessionDelegate? = nil) -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubURLProtocol.self]
        return URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
    }

    /// Creates one stored file per name, as StorageStep would
    private func makeModel(_ names: [String], intervalMs: Int = 0, host: String = "https://collect.test", memoryOnly: Bool = false) -> Model {
        let m = Model()
        m.configuration.set(ConfigurationKey.OfflineSendInterval, value: String(intervalMs))
        m.configuration.set(ConfigurationKey.OfflineEncryptionMode, value: EncryptionMode.None.rawValue)
        for name in names {
            let url = fileURL(name)
            FileManager.default.createFile(atPath: url.path, contents: Data("stored".utf8))
            let model = BuiltModel(uri: "\(host)/event?file=\(name)", body: "{\"events\":[]}", chunks: nil, mustBeSaved: false)
            model.memoryOnly = memoryOnly
            m.storage[url.absoluteString] = model
        }
        return m
    }

    /// The files of the names, as StorageStep reads them after the app is launched again
    private func readModel(_ names: [String]) -> Model {
        let m = makeModel([])
        m.storage = StorageStep().readData(in: directory).filter { key, _ in names.contains { key.hasSuffix($0) } }
        return m
    }

    /// - Parameter new: the files were stored by the same call, as for events just tracked
    private func send(_ step: SendStep, _ model: Model, new: Bool = false) {
        var m = model
        m.newStorageKeys = new ? Set(m.storage.keys) : []
        _ = step.processSendEvents(m: &m, p: nil)
    }

    private func deleteOfflineData(_ step: SendStep, remaining: Int? = nil) {
        var m = Model()
        m.storageDaysRemaining = remaining
        step.processDeleteOfflineData(m: &m)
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

    private func fileName(daysAgo days: Double) -> String {
        return StorageStep.shared.makeFileName(date: Date().addingTimeInterval(-days * 86_400))
    }

    /// Failure dates stored by the send queues, by "host:port"
    private var failureDates: [String: Date] {
        get { userDefaults.dictionary(forKey: SendKeys.FailureDates.rawValue) as? [String: Date] ?? [:] }
        set { userDefaults.set(newValue, forKey: SendKeys.FailureDates.rawValue) }
    }

    /// Ends of the pauses servers asked for, by "host:port"
    private var retryDates: [String: Date] {
        get { userDefaults.dictionary(forKey: SendKeys.RetryDates.rawValue) as? [String: Date] ?? [:] }
        set { userDefaults.set(newValue, forKey: SendKeys.RetryDates.rawValue) }
    }

    private func waitUntil(timeout: TimeInterval = 5, file: StaticString = #filePath, line: UInt = #line, _ condition: () -> Bool) {
        let deadline = Date().addingTimeInterval(timeout)
        /// checked once each time: a condition that was met may change right after
        while !condition() {
            guard Date() < deadline else {
                return XCTFail("condition not met within \(timeout) s", file: file, line: line)
            }
            Thread.sleep(forTimeInterval: 0.01)
        }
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
        func outcome(_ code: URLError.Code, started: Bool?) -> SendStep.Outcome {
            return SendStep.outcome(response: nil, error: URLError(code), requestStarted: started)
        }

        for code in [200, 204, 302] {
            XCTAssertEqual(SendStep.outcome(response: http(code), error: nil, requestStarted: true), .delivered, "\(code)")
        }
        for code in [307, 308, 408, 421, 429, 500, 502, 503, 504] {
            XCTAssertEqual(SendStep.outcome(response: http(code), error: nil, requestStarted: true), .notDelivered(retryAfter: nil), "\(code)")
        }
        for code in [400, 401, 403, 404, 413] {
            XCTAssertEqual(SendStep.outcome(response: http(code), error: nil, requestStarted: true), .rejected, "\(code)")
        }
        XCTAssertEqual(SendStep.outcome(response: http(429, ["Retry-After": "7"]), error: nil, requestStarted: true), .notDelivered(retryAfter: 7))
        XCTAssertEqual(SendStep.outcome(response: http(503, ["Retry-After": "-3"]), error: nil, requestStarted: true), .notDelivered(retryAfter: 0))
        XCTAssertEqual(SendStep.outcome(response: http(503, ["Retry-After": "soon"]), error: nil, requestStarted: true), .notDelivered(retryAfter: nil))
        guard case .notDelivered(let retryAfter?) = SendStep.outcome(response: http(503, ["Retry-After": "Fri, 31 Dec 2100 23:59:59 GMT"]), error: nil, requestStarted: true) else {
            return XCTFail("HTTP-date Retry-After is ignored")
        }
        XCTAssertGreaterThan(retryAfter, 0)

        /// the metrics show the request never went out: any error is safe to retry
        for code: URLError.Code in [.timedOut, .networkConnectionLost, .cannotConnectToHost, .secureConnectionFailed] {
            XCTAssertEqual(outcome(code, started: false), .notDelivered(retryAfter: nil), "\(code)")
        }
        for code: URLError.Code in [.notConnectedToInternet, .dataNotAllowed] {
            XCTAssertEqual(outcome(code, started: false), .offline, "\(code)")
        }
        /// the request went out: the server may have processed it
        for code: URLError.Code in [.timedOut, .networkConnectionLost, .notConnectedToInternet, .cannotConnectToHost] {
            XCTAssertEqual(outcome(code, started: true), .lost, "\(code)")
        }
        /// no metrics: only errors raised before sending are retried
        for code: URLError.Code in [.cannotConnectToHost, .cannotFindHost, .dnsLookupFailed] {
            XCTAssertEqual(outcome(code, started: nil), .notDelivered(retryAfter: nil), "\(code)")
        }
        XCTAssertEqual(outcome(.notConnectedToInternet, started: nil), .offline)
        for code: URLError.Code in [.timedOut, .networkConnectionLost, .secureConnectionFailed, .cancelled] {
            XCTAssertEqual(outcome(code, started: nil), .lost, "\(code)")
        }
        XCTAssertEqual(SendStep.outcome(response: nil, error: nil, requestStarted: nil), .lost)

        /// "offline" though the app has a network: the system blocks this host only
        func outcomeWithNetwork(_ code: URLError.Code, started: Bool?) -> SendStep.Outcome {
            return SendStep.outcome(response: nil, error: URLError(code), requestStarted: started, hasNetwork: true)
        }
        XCTAssertEqual(outcomeWithNetwork(.notConnectedToInternet, started: false), .notDelivered(retryAfter: nil))
        XCTAssertEqual(outcomeWithNetwork(.notConnectedToInternet, started: nil), .notDelivered(retryAfter: nil))
        XCTAssertEqual(outcomeWithNetwork(.notConnectedToInternet, started: true), .lost)
        XCTAssertEqual(outcomeWithNetwork(.dataNotAllowed, started: false), .offline)

        /// a session that waits for a network does not tell that there is none: it times out
        for (code, hasNetwork, started, expected): (URLError.Code, Bool, Bool?, SendStep.Outcome) in [
            (.timedOut, false, false, .offline),
            (.timedOut, true, false, .notDelivered(retryAfter: nil)),
            (.timedOut, false, true, .lost),
            (.cannotFindHost, false, false, .notDelivered(retryAfter: nil))
        ] {
            XCTAssertEqual(SendStep.outcome(response: nil, error: URLError(code), requestStarted: started, hasNetwork: hasNetwork, waitsForConnectivity: true),
                           expected, "\(code) \(hasNetwork)")
        }

        /// the app has a network, but of a kind its session must not use: no host can be reached
        for reason: URLError.NetworkUnavailableReason in [.cellular, .expensive, .constrained] {
            let error = StubURLProtocol.Reply.restrictedError(reason)
            for started in [false, nil] {
                XCTAssertEqual(SendStep.outcome(response: nil, error: error, requestStarted: started, hasNetwork: true), .offline, "\(reason)")
            }
            let timeout = URLError(.timedOut, userInfo: [NSURLErrorNetworkUnavailableReasonKey: reason.rawValue])
            XCTAssertEqual(SendStep.outcome(response: nil, error: timeout, requestStarted: false, hasNetwork: true, waitsForConnectivity: true), .offline, "\(reason)")
            XCTAssertEqual(SendStep.outcome(response: nil, error: timeout, requestStarted: true, hasNetwork: true, waitsForConnectivity: true), .lost, "\(reason)")
        }
    }

    func testANetworkTheSessionMustNotUseDoesNotCount() {
        func allows(_ configuration: URLSessionConfiguration) -> [Bool] {
            return [
                SendStep.allowsNetwork(configuration, uses: { $0 == .wifi }, expensive: false, constrained: false),
                SendStep.allowsNetwork(configuration, uses: { $0 == .cellular }, expensive: false, constrained: false),
                SendStep.allowsNetwork(configuration, uses: { $0 == .wifi }, expensive: true, constrained: false),
                SendStep.allowsNetwork(configuration, uses: { $0 == .wifi }, expensive: false, constrained: true)
            ]
        }
        let configuration = URLSessionConfiguration.ephemeral
        XCTAssertEqual(allows(configuration), [true, true, true, true])
        configuration.allowsCellularAccess = false
        XCTAssertEqual(allows(configuration), [true, false, true, true])
        /// a network of two kinds, or of one the system does not name, e.g. a VPN
        for other in [NWInterface.InterfaceType.wifi, .wiredEthernet] {
            XCTAssertTrue(SendStep.allowsNetwork(configuration, uses: { [.cellular, other].contains($0) }, expensive: false, constrained: false))
        }
        XCTAssertTrue(SendStep.allowsNetwork(configuration, uses: { $0 == .other }, expensive: false, constrained: false))
        configuration.allowsExpensiveNetworkAccess = false
        configuration.allowsCellularAccess = true
        XCTAssertEqual(allows(configuration), [true, true, false, true])
        configuration.allowsExpensiveNetworkAccess = true
        configuration.allowsConstrainedNetworkAccess = false
        XCTAssertEqual(allows(configuration), [true, true, true, false])
    }

    func testDefaultTimings() {
        let policy = SendStep.Policy()
        XCTAssertEqual(policy.maxAttempts, 3)
        XCTAssertEqual(policy.retryDelay, 1)
        XCTAssertEqual(policy.maxRetryDelay, 10)
        XCTAssertEqual(policy.minPause, 30)
        XCTAssertEqual(policy.maxPause, 600)
        XCTAssertEqual(policy.maxRetryAfter, 3600)
        XCTAssertEqual(policy.maxIdleTime, 4)
        XCTAssertEqual(policy.jitter, 1...1.5)
        XCTAssertEqual(PA.ExtendedConfiguration().undeliveredEventLifetime, 86_400)

        let configuration = SendStep(ec: PA.ExtendedConfiguration(), userDefaults: userDefaults).sessionConfiguration
        XCTAssertEqual(configuration.timeoutIntervalForRequest, 30)
        XCTAssertEqual(configuration.timeoutIntervalForResource, 120)
    }

    // MARK: Sending

    func testDeliveredRequestIsSentOnceAndItsFileDeleted() {
        let step = makeStep()
        send(step, makeModel(["a"]))

        waitUntil { StubURLProtocol.requests.count == 1 }
        settle()
        XCTAssertEqual(sentFiles(), ["a"])
        XCTAssertEqual(StubURLProtocol.requests.map(\.method), ["POST"])
        XCTAssertEqual(StubURLProtocol.requests.map(\.body), ["{\"events\":[]}"])
        XCTAssertFalse(fileExists("a"))
        XCTAssertEqual(step.pendingCount, 0)
    }

    func testAppKillDuringARequestDoesNotSendItAgain() {
        StubURLProtocol.reset([.status(200, [:])], delay: 0.5)
        let step = makeStep()
        let model = makeModel(["a"])
        send(step, model)
        waitUntil { StubURLProtocol.requests.count == 1 }
        XCTAssertFalse(StubURLProtocol.isIdle)
        XCTAssertFalse(fileExists("a"))

        /// the app is launched again before the answer
        let next = makeStep()
        send(next, model)
        waitUntil { next.pendingCount == 0 }
        waitUntil { step.pendingCount == 0 }
        XCTAssertEqual(sentFiles(), ["a"])
    }

    func testRequestsFollowStorageOrder() {
        send(makeStep(), makeModel(["f3", "f1", "f5", "f2", "f4"]))

        waitUntil { StubURLProtocol.requests.count == 5 }
        XCTAssertEqual(sentFiles(), ["f1", "f2", "f3", "f4", "f5"])
    }

    func testRequestsFollowFileDates() {
        let legacyFormatter = DateFormatter()
        legacyFormatter.dateFormat = "yyyy-MM-dd-HH:mm:ss.SSS"
        legacyFormatter.locale = Locale(identifier: "en_US_POSIX")
        let now = Date()
        /// names written by SDK 3.2 use local time, current names use UTC
        let legacy = "PianoAnalytics-Offline-File_" + legacyFormatter.string(from: now.addingTimeInterval(-3600))
        let older = StorageStep.shared.makeFileName(date: now.addingTimeInterval(-7200))
        let newest = StorageStep.shared.makeFileName(date: now)
        send(makeStep(), makeModel([newest, legacy, older]))

        waitUntil { StubURLProtocol.requests.count == 3 }
        XCTAssertEqual(sentFiles(), [older, legacy, newest])
    }

    func testOneRequestAtATime() {
        StubURLProtocol.reset([.status(200, [:])], delay: 0.1)
        let step = makeStep()
        send(step, makeModel(["a", "b", "c"]))
        /// a new flush while "a" is being sent must not start another request
        send(step, makeModel(["d"]))

        waitUntil { StubURLProtocol.requests.count == 4 }
        settle()
        XCTAssertEqual(StubURLProtocol.maxConcurrentRequests, 1)
        XCTAssertEqual(sentFiles(), ["a", "b", "c", "d"])
    }

    func testHTTPProviderAndUserAgentAreSent() throws {
        struct Provider: CustomHTTPProvider {
            let headers = ["X-Test": "header"]
            let query = ["test": "query"]
        }
        let step = makeStep { $0.httpProvider = Provider() }
        let model = makeModel(["a"])
        model.configuration.set(ConfigurationKey.CustomUserAgent, value: "TestAgent")
        send(step, model)

        waitUntil { StubURLProtocol.requests.count == 1 }
        let request = try XCTUnwrap(StubURLProtocol.requests.first)
        XCTAssertEqual(request.headers["X-Test"], "header")
        XCTAssertEqual(request.headers["User-Agent"], "TestAgent")
        let query = URLComponents(url: request.url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        XCTAssertEqual(query, [URLQueryItem(name: "file", value: "a"), URLQueryItem(name: "test", value: "query")])
    }

    func testEmptyUserAgentIsNotSent() throws {
        send(makeStep(), makeModel(["a"]))
        waitUntil { StubURLProtocol.requests.count == 1 }
        XCTAssertNotEqual(try XCTUnwrap(StubURLProtocol.requests.first).headers["User-Agent"], "")
    }

    func testHTTPProviderIsAskedForEveryRequest() {
        /// e.g. for a token that expires
        final class Provider: CustomHTTPProvider {
            private let lock = NSLock()
            private var count = 0
            var headers: [String: String] {
                lock.lock()
                defer { lock.unlock() }
                count += 1
                return ["X-Token": "\(count)"]
            }
            let query: [String: String] = [:]
        }
        let provider = Provider()
        let step = makeStep { $0.httpProvider = provider }
        send(step, makeModel(["a", "b"]))
        send(step, makeModel(["c"]))

        waitUntil { StubURLProtocol.requests.count == 3 }
        XCTAssertEqual(StubURLProtocol.requests.map { $0.headers["X-Token"] }, ["1", "2", "3"])
    }

    func testRequestsAreSpacedByOfflineSendInterval() {
        /// "a" fails three times and the queue pauses: requests queued before the pause must stay spaced after it
        StubURLProtocol.reset([.failure(.cannotConnectToHost), .failure(.cannotConnectToHost), .failure(.cannotConnectToHost), .status(200, [:])])
        let step = makeStep()
        send(step, makeModel(["a", "b", "c"], intervalMs: 200))
        waitUntil { StubURLProtocol.requests.count == 3 }
        waitUntil { fileExists("a") }
        _ = step.pendingCount
        /// events tracked one by one arrive in separate flushes
        send(step, makeModel(["d"], intervalMs: 200))
        send(step, makeModel(["e"], intervalMs: 200))

        /// after its attempts "a" moves to the end of the queue
        waitUntil { StubURLProtocol.requests.count == 8 }
        XCTAssertEqual(sentFiles(), ["a", "a", "a", "b", "c", "a", "d", "e"])
        let dates = StubURLProtocol.requests.map(\.date)
        for i in 1..<dates.count {
            XCTAssertGreaterThanOrEqual(dates[i].timeIntervalSince(dates[i - 1]), 0.19, "gap before request \(i)")
        }
    }

    func testIntervalCountsFromTheEndOfTheRequest() {
        StubURLProtocol.reset([.status(200, [:])], delay: 0.3)
        send(makeStep(), makeModel(["a", "b"], intervalMs: 200))

        waitUntil { StubURLProtocol.requests.count == 2 }
        let requests = StubURLProtocol.requests
        guard requests.count >= 2 else {
            return XCTFail("only \(requests.count) requests")
        }
        /// the reply to "a" takes 0.3 s, then "b" waits for the interval
        XCTAssertGreaterThanOrEqual(requests[1].date.timeIntervalSince(requests[0].date), 0.49)
    }

    func testNewEventsGoBeforeTheBacklog() {
        StubURLProtocol.reset([.status(200, [:])], delay: 0.1)
        let step = makeStep()
        send(step, makeModel(["old1", "old2", "old3"], intervalMs: 1500))
        waitUntil { StubURLProtocol.requests.count == 1 }
        /// "old1" is still being sent
        send(step, makeModel(["new1"], intervalMs: 1500), new: true)
        waitUntil { StubURLProtocol.requests.count == 2 }
        waitUntil { StubURLProtocol.isIdle }
        /// the backlog waits for its interval
        Thread.sleep(forTimeInterval: 0.5)
        let begin = Date()
        send(step, makeModel(["new2"], intervalMs: 1500), new: true)
        send(step, makeModel(["new3"], intervalMs: 1500), new: true)

        waitUntil { StubURLProtocol.requests.count == 6 }
        XCTAssertEqual(sentFiles(), ["old1", "new1", "new2", "new3", "old2", "old3"])
        XCTAssertEqual(StubURLProtocol.maxConcurrentRequests, 1)
        let dates = StubURLProtocol.requests.map(\.date)
        guard dates.count == 6 else {
            return XCTFail("\(dates.count) requests")
        }
        XCTAssertLessThan(dates[2].timeIntervalSince(begin), 0.5)
        /// the interval goes from the end of a request of the backlog to the start of the next one.
        /// New events do not hold it back: "old2" would only go 2.4 s after "old1" if the interval started again with them
        XCTAssertGreaterThanOrEqual(dates[4].timeIntervalSince(dates[0]), 1.55)
        XCTAssertLessThan(dates[4].timeIntervalSince(dates[0]), 2.2)
        XCTAssertGreaterThanOrEqual(dates[5].timeIntervalSince(dates[4]), 1.55)
    }

    func testNewEventsAreRetriedWithoutTheInterval() {
        StubURLProtocol.reset([.status(503, [:]), .status(200, [:])])
        send(makeStep(), makeModel(["a"], intervalMs: 5000), new: true)
        waitUntil(timeout: 1) { StubURLProtocol.requests.count == 2 }
    }

    func testManyDeletedFilesDoNotNestCalls() throws {
        /// each request completes without going out
        let model = Model()
        for i in 0..<3000 {
            model.storage[fileURL("missing\(i)").absoluteString] = BuiltModel(uri: "https://collect.test/event", body: "{}", chunks: nil, mustBeSaved: false)
        }
        let step = makeStep()
        send(step, model)
        waitUntil(timeout: 30) { step.pendingCount == 0 }
        XCTAssertEqual(StubURLProtocol.requests.count, 0)
    }

    func testNewEventsDoNotWaitForTheInterval() {
        StubURLProtocol.reset([.status(200, [:])], delay: 0.05)
        let step = makeStep()
        let names = ["a", "b", "c", "d", "e"]
        /// each one tracked by its own call
        names.forEach { send(step, makeModel([$0], intervalMs: 1000), new: true) }

        waitUntil(timeout: 2) { StubURLProtocol.requests.count == 5 }
        XCTAssertEqual(sentFiles(), names)
        XCTAssertEqual(StubURLProtocol.maxConcurrentRequests, 1)
    }

    func testEventsHeldBackByAPauseAreSpaced() {
        for error: URLError.Code in [.cannotConnectToHost, .notConnectedToInternet] {
            let failure = StubURLProtocol.Reply.failure(error)
            StubURLProtocol.reset([failure, failure, failure, .status(200, [:])])
            let step = makeStep()
            ["a", "b", "c"].forEach { send(step, makeModel([$0], intervalMs: 200), new: true) }

            waitUntil { StubURLProtocol.requests.count == 6 }
            let dates = StubURLProtocol.requests.map(\.date)
            guard dates.count == 6 else {
                return XCTFail("\(error): \(dates.count) requests")
            }
            /// the pause comes after the third attempt
            for i in 3..<dates.count {
                XCTAssertGreaterThanOrEqual(dates[i].timeIntervalSince(dates[i - 1]), 0.19, "\(error): gap before request \(i)")
            }
        }
    }

    func testEventsTrackedDuringAPauseAreSpacedAfterIt() {
        var policy = self.policy
        policy.minPause = 1
        let failure = StubURLProtocol.Reply.failure(.cannotConnectToHost)
        StubURLProtocol.reset([failure, failure, failure, .status(200, [:])])
        let step = makeStep(policy: policy)
        send(step, makeModel(["a"], intervalMs: 200), new: true)
        waitUntil { StubURLProtocol.requests.count == 3 }
        waitUntil { self.failureDates.count == 1 }

        /// a host that just came back does not get all of them at once
        ["b", "c", "d"].forEach { send(step, makeModel([$0], intervalMs: 200), new: true) }
        waitUntil { StubURLProtocol.requests.count == 7 }
        XCTAssertEqual(Set(sentFiles().suffix(4)), ["a", "b", "c", "d"])
        let dates = StubURLProtocol.requests.map(\.date)
        guard dates.count == 7 else {
            return XCTFail("\(dates.count) requests")
        }
        XCTAssertGreaterThanOrEqual(dates[3].timeIntervalSince(dates[2]), 0.95)
        for i in 4..<dates.count {
            XCTAssertGreaterThanOrEqual(dates[i].timeIntervalSince(dates[i - 1]), 0.19, "gap before request \(i)")
        }
    }

    func testEventsHeldBackByTheServerAreSpaced() {
        var policy = self.policy
        policy.maxRetryDelay = 0.5
        policy.jitter = 1...1
        StubURLProtocol.reset([.status(503, ["Retry-After": "1"]), .status(200, [:])])
        let step = makeStep(policy: policy)
        send(step, makeModel(["a"], intervalMs: 300), new: true)
        /// until after the pause of the SDK, which ends first
        waitUntil { self.retryDates.count == 1 }
        Thread.sleep(forTimeInterval: 0.5)
        for name in ["b", "c", "d"] {
            send(step, makeModel([name], intervalMs: 300), new: true)
        }

        waitUntil { step.pendingCount == 0 }
        XCTAssertEqual(sentFiles(), ["a", "a", "b", "c", "d"])
        let dates = StubURLProtocol.requests.map(\.date)
        guard dates.count == 5 else {
            return XCTFail("\(dates.count) requests")
        }
        XCTAssertGreaterThanOrEqual(dates[1].timeIntervalSince(dates[0]), 0.95)
        /// the server that asked for a break does not get them all at once
        for i in 2..<5 {
            XCTAssertGreaterThanOrEqual(dates[i].timeIntervalSince(dates[i - 1]), 0.28, "\(i)")
        }
    }

    func testRequestWithoutAHostIsDropped() {
        /// no collect domain was set when the event was built
        let step = makeStep()
        send(step, makeModel(["a"], host: "https://"))

        waitUntil { step.pendingCount == 0 }
        settle()
        XCTAssertEqual(StubURLProtocol.requests.count, 0)
        XCTAssertFalse(fileExists("a"))
    }

    func testFileQueuedTwiceIsQueuedOnce() {
        StubURLProtocol.reset([.status(200, [:])], delay: 0.3)
        let step = makeStep()
        let model = makeModel(["a", "b"])
        send(step, model)
        send(step, model)

        /// "a" is still being sent
        XCTAssertEqual(step.pendingCount, 2)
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

    func testFileIsKeptWhileTheHTTPProviderAnswers() {
        /// e.g. waits for a token: if the app is killed meanwhile, nothing was sent
        final class Provider: CustomHTTPProvider {
            let asked = DispatchSemaphore(value: 0)
            let answer = DispatchSemaphore(value: 0)
            var headers: [String: String] {
                asked.signal()
                answer.wait()
                return [:]
            }
            let query: [String: String] = [:]
        }
        let provider = Provider()
        let step = makeStep { $0.httpProvider = provider }
        send(step, makeModel(["a"]))

        XCTAssertEqual(provider.asked.wait(timeout: .now() + 5), .success)
        XCTAssertTrue(fileExists("a"))
        provider.answer.signal()
        waitUntil { step.pendingCount == 0 }
        XCTAssertEqual(sentFiles(), ["a"])
        XCTAssertFalse(fileExists("a"))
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

    func testSessionAnAppAlwaysReturnsIsNotInvalidated() {
        let appSession = makeAppSession()
        let step = makeStep { $0.urlSession = { appSession } }

        send(step, makeModel(["a", "b"]))
        waitUntil { step.pendingCount == 0 }
        XCTAssertEqual(StubURLProtocol.requests.count, 2)

        /// creating a task on an invalidated session raises an exception
        let appRequest = expectation(description: "app request")
        appSession.dataTask(with: URL(string: "https://collect.test/app")!) { _, _, _ in
            appRequest.fulfill()
        }.resume()
        wait(for: [appRequest], timeout: 5)
    }

    func testAppIsAskedForItsSessionBeforeEachRequest() {
        StubURLProtocol.reset([.status(503, [:]), .status(200, [:])])
        let asked = expectation(description: "asked")
        asked.expectedFulfillmentCount = 3
        let step = makeStep { ec in
            ec.urlSession = {
                asked.fulfill()
                return self.makeAppSession()
            }
        }
        /// "a" is sent twice
        send(step, makeModel(["a", "b"]))
        waitUntil { step.pendingCount == 0 }
        XCTAssertEqual(sentFiles(), ["a", "a", "b"])
        wait(for: [asked], timeout: 1)
    }

    func testReplacedAppSessionIsInvalidated() throws {
        let server = try LocalServer(.answerOnce)
        waitUntil { server.port != nil }
        let host = "127.0.0.1:\(try XCTUnwrap(server.port))"
        let step = makeStep { ec in
            ec.urlSession = {
                let config = URLSessionConfiguration.ephemeral
                config.connectionProxyDictionary = [:]
                return URLSession(configuration: config)
            }
        }
        send(step, makeModel(["a"], host: "http://\(host)"))
        waitUntil { server.requests == 1 }
        waitUntil { step.pendingCount == 0 }
        let first = step.currentSession(of: host)

        /// over the first connection, which the server closes on the next request, "b" would be lost
        send(step, makeModel(["b"], host: "http://\(host)"))
        waitUntil { server.requests == 2 }
        waitUntil { step.pendingCount == 0 }
        withExtendedLifetime(first) {
            waitUntil(timeout: 2) { server.closedConnections == 1 }
        }
    }

    /// Creating a request on an invalidated session raises an exception. Up to version 3.2, the SDK invalidated each session after one request,
    /// so an app could do it too
    func testAppMayInvalidateASessionAfterItsRequest() {
        final class Delegate: NSObject, URLSessionTaskDelegate {
            func urlSession(_ session: URLSession, task: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics) {
                session.finishTasksAndInvalidate()
            }
        }
        let step = makeStep { $0.urlSession = { self.makeAppSession(delegate: Delegate()) } }
        for name in ["a", "b"] {
            send(step, makeModel([name]))
            waitUntil { step.pendingCount == 0 }
            settle()
        }
        XCTAssertEqual(sentFiles(), ["a", "b"])
    }

    func testAppMayInvalidateItsLastSessionBeforeItReturnsANewOne() {
        var last: URLSession?
        let step = makeStep { ec in
            ec.urlSession = {
                last?.finishTasksAndInvalidate()
                let session = self.makeAppSession()
                last = session
                return session
            }
        }
        /// the session of one host is invalidated when the other host needs one
        for (name, host) in [("a1", "https://a.test"), ("b1", "https://b.test"), ("a2", "https://a.test"), ("b2", "https://b.test")] {
            send(step, makeModel([name], host: host))
            waitUntil { step.pendingCount == 0 }
        }
        XCTAssertEqual(sentFiles(), ["a1", "b1", "a2", "b2"])
    }

    func testAppMayCancelItsSessionWhileARequestIsConnecting() throws {
        /// the TLS handshake never completes
        let server = try LocalServer(.silent)
        waitUntil { server.port != nil }
        let host = "127.0.0.1:\(try XCTUnwrap(server.port))"
        let step = makeStep { ec in
            ec.urlSession = {
                let config = URLSessionConfiguration.ephemeral
                config.connectionProxyDictionary = [:]
                return URLSession(configuration: config)
            }
        }
        send(step, makeModel([fileName(daysAgo: 0.1)], host: "https://\(host)"))
        waitUntil { server.connectionCount == 1 }
        step.currentSession(of: host)?.invalidateAndCancel()

        /// the request did not go out, so it is sent again
        waitUntil { server.connectionCount == 2 }
        deleteOfflineData(step)
        waitUntil { step.pendingCount == 0 }
    }

    func testRequestsOfTheAppGoOnWhenItsSessionIsReplaced() {
        StubURLProtocol.reset([.status(200, [:])], delay: 0.3)
        let step = makeStep { $0.urlSession = { self.makeAppSession() } }
        send(step, makeModel(["a"]))
        waitUntil { step.pendingCount == 0 }

        let session = step.currentSession(of: collectHost)
        let answered = expectation(description: "answered")
        session?.dataTask(with: URL(string: "https://collect.test/app")!) { _, response, error in
            XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200, "\(String(describing: error))")
            answered.fulfill()
        }.resume()
        send(step, makeModel(["b"]))
        waitUntil { step.currentSession(of: self.collectHost) !== session }
        wait(for: [answered], timeout: 5)
        waitUntil { step.pendingCount == 0 }
    }

    /// The app can't be asked for another one, and an event sent over a connection that died is lost
    func testSharedSessionIsReplacedOnceItOpenedAConnection() throws {
        let server = try LocalServer(.answerOnce)
        waitUntil { server.port != nil }
        let host = "127.0.0.1:\(try XCTUnwrap(server.port))"
        var policy = self.policy
        policy.maxIdleTime = 0.2
        let step = makeStep(policy: policy) { $0.urlSession = { URLSession.shared } }
        var sessions: [URLSession] = []
        for (index, name) in ["a", "b", "c"].enumerated() {
            send(step, makeModel([name], host: "http://\(host)"))
            waitUntil { server.requests == index + 1 }
            waitUntil { step.pendingCount == 0 }
            sessions.append(try XCTUnwrap(step.currentSession(of: host)))
            Thread.sleep(forTimeInterval: 0.3)
        }
        XCTAssertTrue(sessions[0] === URLSession.shared)
        XCTAssertFalse(sessions[1] === URLSession.shared)
        /// and that one is renewed as any session of the SDK
        XCTAssertFalse(sessions[2] === sessions[1])
        XCTAssertFalse(sessions[2] === URLSession.shared)
        XCTAssertEqual(sessions[2].configuration.timeoutIntervalForRequest, URLSession.shared.configuration.timeoutIntervalForRequest)
    }

    /// Only the shared session uses them: with another one, an app that answers the requests in its tests would send real events
    func testSharedSessionIsKeptForTheURLProtocolsOfTheApp() {
        URLProtocol.registerClass(StubURLProtocol.self)
        defer { URLProtocol.unregisterClass(StubURLProtocol.self) }
        StubURLProtocol.reset([.status(200, [:]), .failure(.timedOut), .status(200, [:])])
        var policy = self.policy
        policy.maxIdleTime = 0
        let step = makeStep(policy: policy) { $0.urlSession = { URLSession.shared } }
        for name in ["a", "b", "c"] {
            send(step, makeModel([name]))
            waitUntil { step.pendingCount == 0 }
            XCTAssertTrue(step.currentSession(of: collectHost) === URLSession.shared, name)
        }
        XCTAssertEqual(sentFiles(), ["a", "b", "c"])
    }

    func testAppMayReturnTheSharedSessionAfterItsOwn() throws {
        let server = try LocalServer(.answerOnce)
        waitUntil { server.port != nil }
        let host = "127.0.0.1:\(try XCTUnwrap(server.port))"
        var own: URLSession? = URLSession(configuration: .ephemeral)
        let step = makeStep { ec in
            ec.urlSession = {
                /// a request on it would now raise an exception
                defer { own = nil }
                return own ?? URLSession.shared
            }
        }
        for (index, name) in ["a", "b"].enumerated() {
            send(step, makeModel([name], host: "http://\(host)"))
            waitUntil { server.requests == index + 1 }
            waitUntil { step.pendingCount == 0 }
            step.currentSession(of: host)?.invalidateAndCancel()
        }
    }

    func testAppSessionIsNotTakenForOneOfTheSDK() throws {
        let server = try LocalServer(.answerOnce)
        waitUntil { server.port != nil }
        let host = "127.0.0.1:\(try XCTUnwrap(server.port))"
        let config = URLSessionConfiguration.ephemeral
        config.connectionProxyDictionary = [:]
        let own = URLSession(configuration: config)
        /// the SDK replaces the second one by its own
        var returned = [URLSession.shared, .shared, own, .shared]
        let step = makeStep { $0.urlSession = { returned.removeFirst() } }
        var sessions: [URLSession] = []
        for (index, name) in ["a", "b", "c", "d"].enumerated() {
            send(step, makeModel([name], host: "http://\(host)"))
            waitUntil { server.requests == index + 1 }
            waitUntil { step.pendingCount == 0 }
            sessions.append(try XCTUnwrap(step.currentSession(of: host)))
        }
        XCTAssertFalse(sessions[1] === URLSession.shared)
        XCTAssertTrue(sessions[2] === own)
        /// the app may have invalidated it: a request on it would raise an exception
        XCTAssertFalse(sessions[3] === own)
    }

    func testAppSessionStaysValidWhileAnotherHostUsesIt() {
        let shared = makeAppSession()
        var asked = 0
        let step = makeStep { ec in
            ec.urlSession = {
                asked += 1
                return asked == 3 ? self.makeAppSession() : shared
            }
        }
        send(step, makeModel(["a1"], host: "https://a.test"))
        waitUntil { step.pendingCount == 0 }
        send(step, makeModel(["b1"], host: "https://b.test"))
        waitUntil { step.pendingCount == 0 }

        /// the host of "a" gets a new session, that of "b" still uses the first one: a request on an invalidated session raises an exception
        send(step, makeModel(["a2"], host: "https://a.test"))
        waitUntil { step.pendingCount == 0 }
        XCTAssertFalse(step.currentSession(of: "a.test:") === shared)
        send(step, makeModel(["b2"], host: "https://b.test"))
        waitUntil { step.pendingCount == 0 }
        XCTAssertEqual(sentFiles(), ["a1", "b1", "a2", "b2"])
    }

    // MARK: Failures

    func testRejectedOrPossiblyProcessedRequestIsNotRetried() {
        let replies: [StubURLProtocol.Reply] = [
            .status(400, [:]), .status(401, [:]), .status(403, [:]), .status(404, [:]), .status(413, [:]),
            .failure(.timedOut), .failure(.networkConnectionLost), .failure(.secureConnectionFailed)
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

    func testRequestThatStartedGoingOutIsNotRetried() throws {
        /// the server reads the request and closes the connection: the events may have been processed
        let server = try LocalServer(.closeAfterReading)
        waitUntil { server.port != nil }
        let port = try XCTUnwrap(server.port)
        let step = makeStep(stub: false)
        send(step, makeModel(["a"], host: "http://127.0.0.1:\(port)"))

        waitUntil { server.requests == 1 }
        waitUntil { step.pendingCount == 0 }
        settle()
        XCTAssertEqual(server.requests, 1)
        XCTAssertFalse(fileExists("a"))
    }

    func testRequestThatDidNotGoOutIsRetried() throws {
        /// the TLS handshake never completes: the request times out before any of it goes out
        let server = try LocalServer(.silent)
        waitUntil { server.port != nil }
        let port = try XCTUnwrap(server.port)
        let step = makeStep(stub: false) { ec in
            ec.configureURLSession = {
                $0.connectionProxyDictionary = [:]
                $0.timeoutIntervalForRequest = 0.5
            }
        }
        let name = StorageStep.shared.makeFileName(date: Date().addingTimeInterval(-60))
        send(step, makeModel([name], host: "https://127.0.0.1:\(port)"))

        /// all attempts are made, and the request stays stored
        waitUntil { server.connectionCount >= 3 }
        waitUntil { fileExists(name) }

        deleteOfflineData(step)
        waitUntil { step.pendingCount == 0 }
    }

    func testRequestAfterIdleTimeUsesNewConnection() throws {
        var policy = self.policy
        policy.maxIdleTime = 0.3
        let server = try LocalServer(.answerOnce)
        waitUntil { server.port != nil }
        let host = "http://127.0.0.1:\(try XCTUnwrap(server.port))"
        let step = makeStep(policy: policy, stub: false)
        send(step, makeModel(["a"], host: host))
        waitUntil { server.requests == 1 }
        waitUntil { step.pendingCount == 0 }
        let first = step.currentSession(of: "127.0.0.1:\(try XCTUnwrap(server.port))")
        Thread.sleep(forTimeInterval: 0.5)

        /// over the first connection, which is dead by now, "b" would be lost
        send(step, makeModel(["b"], host: host))
        waitUntil { server.requests == 2 }
        XCTAssertEqual(server.connectionCount, 2)
        waitUntil { step.pendingCount == 0 }
        /// the first session is invalidated, not only released
        withExtendedLifetime(first) {
            waitUntil(timeout: 2) { server.closedConnections == 1 }
        }
    }

    func testSessionRenewedAfterIdleTimeKeepsItsConfiguration() {
        var policy = self.policy
        policy.maxIdleTime = 0.1
        let lock = NSLock()
        var configured = 0
        let step = makeStep(policy: policy) { ec in
            ec.configureURLSession = {
                lock.lock()
                configured += 1
                lock.unlock()
                $0.protocolClasses = [StubURLProtocol.self]
                $0.timeoutIntervalForRequest = 5
            }
        }
        send(step, makeModel(["a"]))
        waitUntil { step.pendingCount == 0 }
        Thread.sleep(forTimeInterval: 0.2)
        send(step, makeModel(["b"]))

        waitUntil { StubURLProtocol.requests.count == 2 }
        XCTAssertEqual(StubURLProtocol.requests.map(\.timeout), [5, 5])
        lock.lock()
        XCTAssertEqual(configured, 1)
        lock.unlock()
    }

    func testIdleTimeCountsFromTheStartOfTheRequest() {
        /// the app may be suspended during a request: its end is handled late, when the connection is long dead
        var policy = self.policy
        policy.maxIdleTime = 0.3
        StubURLProtocol.reset([.status(200, [:])], delay: 0.5)
        let step = makeStep(policy: policy)
        send(step, makeModel(["a", "b"]))
        waitUntil { StubURLProtocol.requests.count == 1 }
        let session = step.currentSession(of: collectHost)

        waitUntil { StubURLProtocol.requests.count == 2 }
        XCTAssertFalse(step.currentSession(of: collectHost) === session)
        waitUntil { step.pendingCount == 0 }
    }

    func testEachHostHasItsOwnSession() {
        /// over HTTP/2, a shared session could send the requests to one host over the connection to the other one
        var policy = self.policy
        policy.maxIdleTime = 0.1
        let step = makeStep(policy: policy)
        send(step, makeModel(["b1"], host: "https://b.test"))
        waitUntil { StubURLProtocol.requests.count == 1 }
        waitUntil { step.pendingCount == 0 }
        let first = step.currentSession(of: "b.test:")
        Thread.sleep(forTimeInterval: 0.2)

        StubURLProtocol.reset([.status(200, [:])], delay: 1)
        send(step, makeModel(["a"], host: "https://a.test"))
        waitUntil { StubURLProtocol.requests.count == 1 }
        let session = step.currentSession(of: "a.test:")
        XCTAssertNotNil(session)
        XCTAssertFalse(session === first)

        /// "b2" gets a new session while "a" is being sent, which goes on
        send(step, makeModel(["b2"], host: "https://b.test"))
        waitUntil { StubURLProtocol.requests.count == 2 }
        XCTAssertFalse(step.currentSession(of: "b.test:") === first)
        XCTAssertTrue(step.currentSession(of: "a.test:") === session)
        settle()
        XCTAssertEqual(step.pendingCount, 2)
        waitUntil { step.pendingCount == 0 }
        XCTAssertEqual(sentFiles(), ["a", "b2"])
    }

    func testSessionIsRenewedAfterACancelledRequest() {
        /// the request may have hung on a dead connection, which the next one would use too over HTTP/2
        StubURLProtocol.reset([.status(200, [:])], delay: 0.5)
        let step = makeStep()
        send(step, makeModel([fileName(daysAgo: 0.1)]))
        waitUntil { StubURLProtocol.requests.count == 1 }
        let session = step.currentSession(of: collectHost)
        XCTAssertNotNil(session)
        deleteOfflineData(step)
        waitUntil { step.pendingCount == 0 }

        send(step, makeModel(["b"]))
        waitUntil { StubURLProtocol.requests.count == 2 }
        XCTAssertFalse(step.currentSession(of: collectHost) === session)
        waitUntil { step.pendingCount == 0 }
    }

    func testSessionIsRenewedAfterALostRequest() {
        /// over HTTP/2 the requests that follow would go out on the connection that lost the first one
        StubURLProtocol.reset([.failure(.timedOut), .status(200, [:])])
        let step = makeStep()
        send(step, makeModel(["a"]))
        waitUntil { step.pendingCount == 0 }
        let first = step.currentSession(of: collectHost)

        send(step, makeModel(["b"]))
        waitUntil { step.pendingCount == 0 }
        let second = step.currentSession(of: collectHost)
        XCTAssertNotNil(first)
        XCTAssertFalse(second === first)

        /// after an answer the connection is good
        send(step, makeModel(["c"]))
        waitUntil { step.pendingCount == 0 }
        XCTAssertTrue(step.currentSession(of: collectHost) === second)
        XCTAssertEqual(sentFiles(), ["a", "b", "c"])
    }

    func testRequestToTheWrongServerIsSentAgainOverANewSession() {
        /// a 421 means that the server behind this connection does not serve the host: the events were not processed
        var policy = self.policy
        policy.retryDelay = 0.3
        StubURLProtocol.reset([.status(421, [:]), .status(200, [:])])
        let step = makeStep(policy: policy)
        send(step, makeModel(["a"]))
        waitUntil { fileExists("a") && StubURLProtocol.requests.count == 1 }
        let first = step.currentSession(of: collectHost)

        waitUntil { step.pendingCount == 0 }
        XCTAssertEqual(sentFiles(), ["a", "a"])
        XCTAssertNotNil(first)
        XCTAssertFalse(step.currentSession(of: collectHost) === first)
    }

    func testRejectedRequestKeepsTheSession() {
        StubURLProtocol.reset([.status(400, [:]), .status(200, [:])])
        let step = makeStep()
        send(step, makeModel(["a"]))
        waitUntil { step.pendingCount == 0 }
        let session = step.currentSession(of: collectHost)
        send(step, makeModel(["b"]))

        waitUntil { step.pendingCount == 0 }
        XCTAssertEqual(sentFiles(), ["a", "b"])
        XCTAssertNotNil(session)
        XCTAssertTrue(step.currentSession(of: collectHost) === session)
    }

    func testLostRequestsInARowPauseTheHost() {
        var policy = self.policy
        policy.minPause = 1
        policy.maxPause = 4
        StubURLProtocol.reset([.failure(.networkConnectionLost), .failure(.networkConnectionLost), .failure(.networkConnectionLost), .status(200, [:])])
        let step = makeStep(policy: policy)
        let names = ["a", "b", "c", "d", "e"]
        send(step, makeModel(names))

        /// the second loss in a row pauses the host: the requests behind it stay stored instead of being lost one by one
        waitUntil { StubURLProtocol.requests.count == 2 }
        settle()
        XCTAssertEqual(sentFiles(), ["a", "b"])
        XCTAssertEqual(names.filter { fileExists($0) }, ["c", "d", "e"])

        /// each new loss doubles the pause until a delivery
        waitUntil(timeout: 10) { step.pendingCount == 0 }
        XCTAssertEqual(sentFiles(), names)
        let dates = StubURLProtocol.requests.map(\.date)
        guard dates.count == 5 else {
            return XCTFail("\(dates.count) requests")
        }
        XCTAssertGreaterThanOrEqual(dates[2].timeIntervalSince(dates[1]), 0.95)
        XCTAssertGreaterThanOrEqual(dates[3].timeIntervalSince(dates[2]), 1.95)
        XCTAssertLessThan(dates[4].timeIntervalSince(dates[3]), 0.5)
    }

    func testLostRequestsNotInARowDoNotPauseTheHost() {
        var policy = self.policy
        policy.minPause = 5
        let lost = StubURLProtocol.Reply.failure(.networkConnectionLost)
        StubURLProtocol.reset([lost, .status(200, [:]), lost, .status(400, [:]), lost, .status(200, [:])])
        let step = makeStep(policy: policy)
        send(step, makeModel(["a", "b", "c", "d", "e", "f"]))

        waitUntil(timeout: 2) { step.pendingCount == 0 }
        XCTAssertEqual(sentFiles(), ["a", "b", "c", "d", "e", "f"])
    }

    func testServerErrorBetweenLostRequestsDoesNotPauseTheHost() {
        var policy = self.policy
        policy.minPause = 5
        let lost = StubURLProtocol.Reply.failure(.networkConnectionLost)
        StubURLProtocol.reset([lost, .status(503, [:]), lost, .status(200, [:])])
        let step = makeStep(policy: policy)
        send(step, makeModel(["a", "b", "c"]))

        /// the connection works, even if the server can't process the events now
        waitUntil(timeout: 2) { step.pendingCount == 0 }
        XCTAssertEqual(sentFiles(), ["a", "b", "b", "c"])
    }

    func testBrokenAnswerBetweenLostRequestsDoesNotPauseTheHost() throws {
        for status in [200, 404] {
            let server = try LocalServer(.closeAfterReading, .breakOff(status), .closeAfterReading, .answerOnce)
            waitUntil { server.port != nil }
            let step = makeImpatientStep()
            send(step, makeModel(["a", "b", "c", "d"], host: "http://127.0.0.1:\(try XCTUnwrap(server.port))"))
            /// the host answered "b", even if the end of the answer is missing
            waitUntil { step.pendingCount == 0 }
            XCTAssertEqual(server.requests, 4, "\(status)")
        }
    }

    func testRequestsInARowShareAConnection() throws {
        let server = try LocalServer(.answerOnce)
        waitUntil { server.port != nil }
        let step = makeStep(stub: false)
        send(step, makeModel(["a", "b"], host: "http://127.0.0.1:\(try XCTUnwrap(server.port))"))

        /// the server answers "a" and closes the connection on "b"
        waitUntil { server.requests == 1 }
        waitUntil { step.pendingCount == 0 }
        settle()
        XCTAssertEqual(server.connectionCount, 1)
        XCTAssertEqual(server.requests, 1)
    }

    /// URLSession gives an error and no response when the body of an answer never ends
    private func makeImpatientStep() -> SendStep {
        var policy = self.policy
        /// longer than waitUntil waits
        policy.minPause = 30
        return makeStep(policy: policy, stub: false) { ec in
            ec.configureURLSession = {
                $0.connectionProxyDictionary = [:]
                $0.timeoutIntervalForRequest = 0.3
            }
        }
    }

    func testAnswerWhoseBodyNeverEndsIsNoLoss() throws {
        for status in [200, 404] {
            let server = try LocalServer(.breakOff(status))
            waitUntil { server.port != nil }
            let host = "127.0.0.1:\(try XCTUnwrap(server.port))"
            let step = makeImpatientStep()
            var sessions: [URLSession] = []
            /// the host would pause after the second lost event
            for (index, name) in ["a", "b", "c"].enumerated() {
                send(step, makeModel([name], host: "http://\(host)"))
                waitUntil { server.requests == index + 1 }
                waitUntil { step.pendingCount == 0 }
                sessions.append(try XCTUnwrap(step.currentSession(of: host)))
            }
            /// but the connection may be dead
            XCTAssertEqual(Set(sessions.map { ObjectIdentifier($0) }).count, 3, "\(status)")
        }
    }

    func testServerErrorWhoseBodyNeverEndsIsRetried() throws {
        let server = try LocalServer(.breakOff(503))
        waitUntil { server.port != nil }
        let step = makeImpatientStep()
        let name = fileName(daysAgo: 0.1)
        send(step, makeModel([name], host: "http://127.0.0.1:\(try XCTUnwrap(server.port))"))
        waitUntil { server.requests == 3 }
        waitUntil { fileExists(name) }
        deleteOfflineData(step)
        waitUntil { step.pendingCount == 0 }
    }

    func testRedirectToADeadAddress() throws {
        /// URLSession follows a 302 and a 303 with a GET: the server may have processed the request
        for (status, requests) in [(307, 3), (308, 3), (302, 1), (303, 1)] {
            /// nothing listens there
            let server = try LocalServer(.redirect(status, to: "http://127.0.0.1:1/"))
            waitUntil { server.port != nil }
            let step = makeStep(stub: false)
            let name = fileName(daysAgo: 0.1)
            send(step, makeModel([name], host: "http://127.0.0.1:\(try XCTUnwrap(server.port))"))
            waitUntil { server.requests == requests }
            settle()
            XCTAssertEqual(server.requests, requests, "\(status)")
            XCTAssertEqual(fileExists(name), requests > 1, "\(status)")
            deleteOfflineData(step)
            waitUntil { step.pendingCount == 0 }
        }
    }

    /// The new address read the event: it may have processed it
    func testRedirectToAServerThatReadsTheEventIsNotRetried() throws {
        for behavior in [LocalServer.Behavior.closeAfterReading, .breakOff(200), .breakOff(404)] {
            let target = try LocalServer(behavior)
            waitUntil { target.port != nil }
            let server = try LocalServer(.redirect(307, to: "http://127.0.0.1:\(try XCTUnwrap(target.port))/"))
            waitUntil { server.port != nil }
            let step = makeImpatientStep()
            send(step, makeModel(["a"], host: "http://127.0.0.1:\(try XCTUnwrap(server.port))"))
            waitUntil { target.requests == 1 }
            waitUntil { step.pendingCount == 0 }
            settle()
            XCTAssertEqual(target.requests, 1, "\(behavior)")
            XCTAssertFalse(fileExists("a"), "\(behavior)")
        }
    }

    func testServerErrorOfTheNewAddressIsRetried() throws {
        let target = try LocalServer(.breakOff(503))
        waitUntil { target.port != nil }
        let server = try LocalServer(.redirect(307, to: "http://127.0.0.1:\(try XCTUnwrap(target.port))/"))
        waitUntil { server.port != nil }
        let step = makeImpatientStep()
        let name = fileName(daysAgo: 0.1)
        send(step, makeModel([name], host: "http://127.0.0.1:\(try XCTUnwrap(server.port))"))
        waitUntil { target.requests == 3 }
        waitUntil { fileExists(name) }
        deleteOfflineData(step)
        waitUntil { step.pendingCount == 0 }
    }

    func testRedirectWithoutAnAddressIsNoDelivery() {
        for status in [307, 308] {
            StubURLProtocol.reset([.status(status, [:]), .status(200, [:])])
            send(makeStep(), makeModel(["a"]))
            waitUntil { StubURLProtocol.requests.count == 2 }
            waitUntil { !fileExists("a") }
        }
    }

    func testRedirectTheAppRefusesIsNoDelivery() throws {
        final class Delegate: NSObject, URLSessionTaskDelegate {
            func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                            newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
                completionHandler(nil)
            }
        }
        /// after a 302, the server may have processed the request
        for (status, requests) in [(307, 3), (308, 3), (302, 1)] {
            let target = try LocalServer(.answerOnce)
            waitUntil { target.port != nil }
            let server = try LocalServer(.redirect(status, to: "http://127.0.0.1:\(try XCTUnwrap(target.port))/"))
            waitUntil { server.port != nil }
            let config = URLSessionConfiguration.ephemeral
            config.connectionProxyDictionary = [:]
            let session = URLSession(configuration: config, delegate: Delegate(), delegateQueue: nil)
            let step = makeStep { $0.urlSession = { session } }
            let name = fileName(daysAgo: 0.1)
            send(step, makeModel([name], host: "http://127.0.0.1:\(try XCTUnwrap(server.port))"))
            waitUntil { server.requests == requests }
            settle()
            XCTAssertEqual(server.requests, requests, "\(status)")
            XCTAssertEqual(target.requests, 0, "\(status)")
            XCTAssertEqual(fileExists(name), requests > 1, "\(status)")
            deleteOfflineData(step)
            waitUntil { step.pendingCount == 0 }
            session.finishTasksAndInvalidate()
        }
    }

    func testEndlessRedirectIsNoDelivery() throws {
        let server = try LocalServer(.redirect(307, to: "/again"))
        waitUntil { server.port != nil }
        let host = "127.0.0.1:\(try XCTUnwrap(server.port))"
        let step = makeStep(stub: false)
        let name = fileName(daysAgo: 0.1)
        send(step, makeModel([name], host: "http://\(host)"))
        /// the host fails once the event used up its attempts
        waitUntil(timeout: 10) { failureDates[host] != nil }
        waitUntil { fileExists(name) }
        deleteOfflineData(step)
        waitUntil { step.pendingCount == 0 }
    }

    func testServerErrorIsRetried() {
        StubURLProtocol.reset([.status(503, [:]), .status(500, [:]), .status(200, [:])])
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
        guard requests.count >= 2 else {
            return XCTFail("only \(requests.count) requests")
        }
        XCTAssertGreaterThanOrEqual(requests[1].date.timeIntervalSince(requests[0].date), 0.9)
    }

    func testLongRetryAfterPausesTheHost() {
        var policy = self.policy
        policy.maxRetryDelay = 0.5
        StubURLProtocol.reset([.status(503, ["Retry-After": "1"]), .status(200, [:])])
        send(makeStep(policy: policy), makeModel(["a", "b"]))

        /// longer than maxRetryDelay: "a" does not wait in place, its host pauses and "b" goes first after it
        waitUntil { StubURLProtocol.requests.count == 3 }
        let requests = StubURLProtocol.requests
        guard requests.count >= 2 else {
            return XCTFail("only \(requests.count) requests")
        }
        XCTAssertGreaterThanOrEqual(requests[1].date.timeIntervalSince(requests[0].date), 0.9)
        XCTAssertEqual(sentFiles(), ["a", "b", "a"])
    }

    func testPauseCutToMaxRetryAfterIsJittered() {
        var policy = self.policy
        policy.maxRetryDelay = 0.5
        policy.maxRetryAfter = 1
        policy.jitter = 1.5...1.5
        StubURLProtocol.reset([.status(503, ["Retry-After": "3600"]), .status(200, [:])])
        send(makeStep(policy: policy), makeModel(["a"]))

        /// clients told to wait longer than the cap do not all come back right at the cap
        waitUntil { StubURLProtocol.requests.count == 2 }
        let requests = StubURLProtocol.requests
        guard requests.count >= 2 else {
            return XCTFail("only \(requests.count) requests")
        }
        XCTAssertGreaterThanOrEqual(requests[1].date.timeIntervalSince(requests[0].date), 1.45)
    }

    func testRetryAfterHoldsAfterARelaunch() {
        var policy = self.policy
        policy.maxRetryDelay = 0.5
        policy.jitter = 1...1
        StubURLProtocol.reset([.status(503, ["Retry-After": "2"]), .status(200, [:])])
        let first = makeStep(policy: policy)
        send(first, makeModel(["a"]))
        waitUntil { self.retryDates.count == 1 }
        waitUntil { fileExists("a") }
        let begin = Date()

        /// only the host that asked for the pause waits
        let second = makeStep(policy: policy)
        send(second, makeModel(["other"], host: "https://other.test"))
        send(second, makeModel(["b"]))
        waitUntil { self.sentFiles().contains("other") }
        waitUntil { self.sentFiles().contains("b") }
        XCTAssertGreaterThanOrEqual(Date().timeIntervalSince(begin), 1.7)
        waitUntil { first.pendingCount == 0 && second.pendingCount == 0 }
        XCTAssertEqual(retryDates, [:])
    }

    func testOnlyThePauseTheServerAskedForIsKeptForTheNextLaunch() {
        var policy = self.policy
        policy.maxRetryDelay = 0.5
        policy.minPause = 5
        policy.jitter = 1...1
        for seconds in [0, 1] {
            StubURLProtocol.reset([.status(503, ["Retry-After": "\(seconds)"])])
            let step = makeStep(policy: policy)
            let host = "wait\(seconds).test"
            let name = fileName(daysAgo: 0.1)
            send(step, makeModel([name], host: "https://\(host)"))
            let attempts = seconds == 0 ? 3 : 1
            waitUntil { StubURLProtocol.requests.count == attempts }
            waitUntil { self.failureDates["\(host):"] != nil }
            _ = step.pendingCount

            if seconds == 0 {
                XCTAssertNil(retryDates["\(host):"])
            } else {
                XCTAssertEqual(retryDates["\(host):"]?.timeIntervalSinceNow ?? -.infinity, 1, accuracy: 0.5)
            }
            /// the running SDK keeps its own pause, which is longer
            Thread.sleep(forTimeInterval: 1.3)
            XCTAssertEqual(StubURLProtocol.requests.count, attempts)

            deleteOfflineData(step)
            waitUntil { step.pendingCount == 0 }
        }
    }

    func testPauseTheSDKChoseEndsWithARelaunch() {
        var policy = self.policy
        policy.minPause = 5
        StubURLProtocol.reset([.status(503, [:]), .status(503, [:]), .status(503, [:]), .status(200, [:])])
        let first = makeStep(policy: policy)
        let name = fileName(daysAgo: 0.1)
        send(first, makeModel([name]))
        waitUntil { StubURLProtocol.requests.count == 3 }
        waitUntil { self.failureDates.count == 1 }
        XCTAssertEqual(retryDates, [:])

        send(makeStep(policy: policy), makeModel(["b"]))
        waitUntil(timeout: 1) { self.sentFiles().contains("b") }

        deleteOfflineData(first)
        waitUntil { first.pendingCount == 0 }
    }

    func testRetryDateTooFarOrPassedIsIgnored() {
        /// farther than the longest pause: the clock was set back
        retryDates = ["far.test:": Date().addingTimeInterval(3600), "passed.test:": Date().addingTimeInterval(-1)]
        let step = makeStep()
        send(step, makeModel(["a"], host: "https://far.test"))
        send(step, makeModel(["b"], host: "https://passed.test"))

        waitUntil(timeout: 1) { StubURLProtocol.requests.count == 2 }
        waitUntil { step.pendingCount == 0 }
        XCTAssertEqual(retryDates, [:])
    }

    func testRetryDelayIsDoubledAndJittered() {
        var policy = self.policy
        policy.retryDelay = 0.2
        policy.minPause = 0.4
        policy.jitter = 1.5...1.5
        for error: URLError.Code in [.cannotConnectToHost, .notConnectedToInternet] {
            let failure = StubURLProtocol.Reply.failure(error)
            StubURLProtocol.reset([failure, failure, failure, .status(200, [:])])
            send(makeStep(policy: policy), makeModel(["a"]))

            waitUntil { StubURLProtocol.requests.count == 4 }
            let dates = StubURLProtocol.requests.map(\.date)
            guard dates.count == 4 else {
                return XCTFail("\(error): \(dates.count) requests")
            }
            /// two attempts, then the pause of the host or of the offline device
            for (i, gap) in [0.3, 0.6, 0.6].enumerated() {
                XCTAssertEqual(dates[i + 1].timeIntervalSince(dates[i]), gap, accuracy: 0.14, "\(error): gap \(i)")
            }
        }
    }

    func testPauseGrowsUntilDelivery() {
        var policy = self.policy
        policy.minPause = 0.5
        policy.maxPause = 4
        let error = StubURLProtocol.Reply.status(500, [:])
        StubURLProtocol.reset(Array(repeating: error, count: 6) + [.status(200, [:])] + Array(repeating: error, count: 3) + [.status(200, [:])])
        let step = makeStep(policy: policy)
        send(step, makeModel(["a"]))
        waitUntil { StubURLProtocol.requests.count == 7 }
        send(step, makeModel(["b"]))
        waitUntil { StubURLProtocol.requests.count == 11 }

        let dates = StubURLProtocol.requests.map(\.date)
        guard dates.count >= 11 else {
            return XCTFail("only \(dates.count) requests")
        }
        /// at least 0.5 s, then at least twice as long, then back to 0.5-0.75 s after a delivery instead of 2-3 s
        XCTAssertGreaterThanOrEqual(dates[3].timeIntervalSince(dates[2]), 0.45)
        XCTAssertGreaterThanOrEqual(dates[6].timeIntervalSince(dates[5]), 0.95)
        XCTAssertLessThan(dates[10].timeIntervalSince(dates[9]), 1.5)
        XCTAssertEqual(sentFiles(), Array(repeating: "a", count: 7) + Array(repeating: "b", count: 4))
    }

    func testPauseDoesNotGrowBeyondTheLongestOne() {
        var policy = self.policy
        policy.minPause = 0.3
        policy.maxPause = 0.3
        policy.jitter = 1...1
        StubURLProtocol.reset(Array(repeating: .status(500, [:]), count: 9) + [.status(200, [:])])
        send(makeStep(policy: policy), makeModel(["a"]))

        waitUntil { StubURLProtocol.requests.count == 10 }
        let dates = StubURLProtocol.requests.map(\.date)
        guard dates.count >= 10 else {
            return XCTFail("only \(dates.count) requests")
        }
        /// the third pause would last 1.2 s
        XCTAssertLessThan(dates[9].timeIntervalSince(dates[8]), 0.9)
    }

    func testRequestThatKeepsFailingDoesNotBlockTheOthers() {
        let failing = StorageStep.shared.makeFileName(date: Date().addingTimeInterval(-120))
        let other = StorageStep.shared.makeFileName(date: Date().addingTimeInterval(-60))
        StubURLProtocol.reset([.status(200, [:])], failing: [failing])
        let step = makeStep()
        send(step, makeModel([failing, other]))

        /// after its attempts the failing request moves to the end of the queue
        waitUntil { self.sentFiles().contains(other) }
        XCTAssertEqual(Array(sentFiles().prefix(4)), [failing, failing, failing, other])

        deleteOfflineData(step)
        waitUntil { step.pendingCount == 0 }
    }

    func testFailingHostDoesNotHoldBackOtherHosts() {
        var policy = self.policy
        policy.retryDelay = 1
        policy.minPause = 5
        let failing = (1...3).map { StorageStep.shared.makeFileName(date: Date().addingTimeInterval(TimeInterval(-300 + $0))) }
        let other = StorageStep.shared.makeFileName(date: Date().addingTimeInterval(-60))
        StubURLProtocol.reset([.status(200, [:])], failing: Set(failing))
        let step = makeStep(policy: policy)
        send(step, makeModel(failing, host: "https://failing.test"))
        send(step, makeModel([other]))

        /// each host has its own queue: the other host does not wait for the attempts nor the pause of the failing one
        waitUntil(timeout: 0.5) { self.sentFiles().contains(other) }
        waitUntil(timeout: 5) { self.sentFiles().filter { $0 == failing[0] }.count == 3 }
        XCTAssertEqual(sentFiles().filter { $0 != other }, [failing[0], failing[0], failing[0]])

        deleteOfflineData(step)
        waitUntil { step.pendingCount == 0 }
    }

    func testRequestsToDifferentHostsGoInParallel() {
        StubURLProtocol.reset([.status(200, [:])], delay: 0.3)
        let step = makeStep()
        send(step, makeModel(["a1", "a2"], host: "https://a.test"))
        send(step, makeModel(["b1", "b2"], host: "https://b.test"))

        waitUntil { StubURLProtocol.requests.count == 4 }
        settle()
        /// one request at a time per host
        XCTAssertEqual(StubURLProtocol.maxConcurrentRequests, 2)
        XCTAssertEqual(sentFiles().filter { $0.hasPrefix("a") }, ["a1", "a2"])
        XCTAssertEqual(sentFiles().filter { $0.hasPrefix("b") }, ["b1", "b2"])
    }

    func testAppSessionDelegateStillGetsMetrics() {
        final class Recorder: NSObject, URLSessionTaskDelegate {
            private let lock = NSLock()
            private var count = 0
            var collected: Int {
                lock.lock()
                defer { lock.unlock() }
                return count
            }
            func urlSession(_ session: URLSession, task: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics) {
                lock.lock()
                count += 1
                lock.unlock()
            }
        }
        let recorder = Recorder()
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubURLProtocol.self]
        let appSession = URLSession(configuration: config, delegate: recorder, delegateQueue: nil)
        send(makeStep { $0.urlSession = { appSession } }, makeModel(["a"]))

        waitUntil { recorder.collected == 1 }
        settle()
        XCTAssertEqual(recorder.collected, 1)
    }

    func testTimerOfAnEarlierPauseDoesNotEndTheCurrentOne() {
        var policy = self.policy
        policy.minPause = 1
        /// with a random pause, the first timer could fire close to the end of the second pause
        policy.jitter = 1...1
        let offline = StubURLProtocol.Reply.failure(.notConnectedToInternet)
        StubURLProtocol.reset(Array(repeating: offline, count: 6) + [.status(200, [:])])
        let step = makeStep(policy: policy)
        send(step, makeModel(["a"]))
        waitUntil { StubURLProtocol.requests.count == 3 }
        Thread.sleep(forTimeInterval: 0.5)

        /// the flush ends the first pause early, "a" fails again and a second pause begins
        send(step, makeModel(["b"]))
        waitUntil { StubURLProtocol.requests.count == 8 }

        /// the timer of the first pause fires during the second one and must not end it
        let requests = StubURLProtocol.requests
        guard requests.count >= 7 else {
            return XCTFail("only \(requests.count) requests")
        }
        XCTAssertGreaterThanOrEqual(requests[6].date.timeIntervalSince(requests[5].date), 0.9)
        XCTAssertEqual(sentFiles(), Array(repeating: "a", count: 7) + ["b"])
    }

    func testRequestIsKeptInStorageBetweenAttempts() {
        var policy = self.policy
        policy.retryDelay = 1.5
        StubURLProtocol.reset([.failure(.cannotConnectToHost), .status(200, [:])])
        send(makeStep(policy: policy), makeModel(["a"]))

        /// written back while it waits for the next attempt, so that it survives an app kill
        waitUntil { StubURLProtocol.requests.count == 1 }
        waitUntil(timeout: 1.2) { fileExists("a") }
        waitUntil { StubURLProtocol.requests.count == 2 }
        settle()
        XCTAssertFalse(fileExists("a"))
    }

    func testRequestThatCanNotBeWrittenBackIsRetried() throws {
        var policy = self.policy
        policy.retryDelay = 0.3
        StubURLProtocol.reset([.failure(.cannotConnectToHost), .status(200, [:])], delay: 0.2)
        let step = makeStep(policy: policy)
        send(step, makeModel(["a"]))
        waitUntil { StubURLProtocol.requests.count == 1 }

        /// as with a full disk
        try FileManager.default.removeItem(at: directory)
        waitUntil { StubURLProtocol.requests.count == 2 }
        waitUntil { step.pendingCount == 0 }
        XCTAssertEqual(sentFiles(), ["a", "a"])
    }

    func testNotDeliveredRequestIsRestoredThenSentAfterPause() throws {
        var policy = self.policy
        policy.minPause = 1
        StubURLProtocol.reset([.failure(.cannotConnectToHost), .failure(.cannotConnectToHost), .failure(.cannotConnectToHost), .status(200, [:])])
        let step = makeStep(policy: policy)
        send(step, makeModel(["a", "b"]))

        /// after the last attempt the request stays stored, moves to the end of the queue, and its host pauses
        waitUntil { StubURLProtocol.requests.count == 3 }
        waitUntil { fileExists("a") }
        let restored = try XCTUnwrap(PianoAnalyticsUtils.fromJSONData(Data(contentsOf: fileURL("a"))))
        XCTAssertEqual(restored["uri"], "https://collect.test/event?file=a")
        XCTAssertEqual(restored["body"], "{\"events\":[]}")
        XCTAssertTrue(fileExists("b"))

        waitUntil { StubURLProtocol.requests.count == 5 }
        let requests = StubURLProtocol.requests
        guard requests.count >= 4 else {
            return XCTFail("only \(requests.count) requests")
        }
        XCTAssertGreaterThanOrEqual(requests[3].date.timeIntervalSince(requests[2].date), policy.minPause * 0.9)
        XCTAssertEqual(sentFiles(), ["a", "a", "a", "b", "a"])
        XCTAssertFalse(fileExists("a"))
        XCTAssertFalse(fileExists("b"))
    }

    func testRequestIsWrittenBackWithTheEncryptionModeOfItsCall() {
        /// stands for Crypt
        let storage = StorageStep(encrypt: { data, mode in mode == .Force ? "sealed" + data : data })
        var policy = self.policy
        policy.minPause = 5
        StubURLProtocol.reset([.failure(.cannotConnectToHost)])
        let step = makeStep(policy: policy, storage: storage)
        let name = fileName(daysAgo: 0.1)
        let model = makeModel([name])
        model.configuration.set(ConfigurationKey.OfflineEncryptionMode, value: EncryptionMode.Force.rawValue)
        send(step, model)

        waitUntil { StubURLProtocol.requests.count == 3 }
        waitUntil { (try? String(contentsOf: fileURL(name), encoding: .utf8))?.hasPrefix("sealed{") ?? false }

        deleteOfflineData(step)
        waitUntil { step.pendingCount == 0 }
    }

    func testRequestRestoredDuringPauseIsQueuedOnce() {
        var policy = self.policy
        policy.minPause = 1
        StubURLProtocol.reset([.failure(.cannotConnectToHost), .failure(.cannotConnectToHost), .failure(.cannotConnectToHost), .status(200, [:])])
        let step = makeStep(policy: policy)
        let model = makeModel(["a"])
        send(step, model)

        waitUntil { StubURLProtocol.requests.count == 3 }
        waitUntil { fileExists("a") }
        /// a new flush reads the restored file again
        send(step, model)
        XCTAssertEqual(step.pendingCount, 1)

        waitUntil { StubURLProtocol.requests.count == 4 }
        settle()
        XCTAssertEqual(StubURLProtocol.requests.count, 4)
        XCTAssertFalse(fileExists("a"))
    }

    func testOfflinePauseEndsWithNextFlush() {
        var policy = self.policy
        policy.minPause = 5
        StubURLProtocol.reset([.failure(.notConnectedToInternet), .failure(.notConnectedToInternet), .failure(.notConnectedToInternet), .status(200, [:])])
        let step = makeStep(policy: policy)
        send(step, makeModel(["a"]))
        waitUntil { StubURLProtocol.requests.count == 3 }
        waitUntil { fileExists("a") }
        _ = step.pendingCount

        /// a new event means the network may be back
        send(step, makeModel(["b"]))
        waitUntil(timeout: 2) { StubURLProtocol.requests.count == 5 }
        XCTAssertEqual(sentFiles(), ["a", "a", "a", "a", "b"])
    }

    func testOfflinePauseStopsEveryHost() {
        var policy = self.policy
        policy.minPause = 1
        let names = (0..<3).map { _ in StorageStep.shared.makeFileName(date: Date().addingTimeInterval(-60)) }
        let (a, b1, b2) = (names[0], names[1], names[2])
        StubURLProtocol.reset([.status(200, [:])], delay: 0.3, offline: [a])
        let step = makeStep(policy: policy)
        let model = makeModel([a], host: "https://one.test")
        makeModel([b1, b2], host: "https://two.test").storage.forEach { model.storage[$0] = $1 }
        send(step, model)

        /// "a" finds the device offline while "b1" is being sent: "b2" waits for the end of the offline pause
        waitUntil { self.sentFiles().contains(b2) }
        let dates = Dictionary(zip(sentFiles(), StubURLProtocol.requests.map(\.date)), uniquingKeysWith: { first, _ in first })
        if let b1Date = dates[b1], let b2Date = dates[b2] {
            XCTAssertGreaterThanOrEqual(b2Date.timeIntervalSince(b1Date), 0.9)
        } else {
            XCTFail("sent \(sentFiles())")
        }

        /// "a" is still queued and "b2" still loading: neither may reach the next test
        deleteOfflineData(step)
        waitUntil { step.pendingCount == 0 }
    }

    func testNextFlushEndsTheOfflinePauseOfEveryHost() {
        var policy = self.policy
        policy.minPause = 5
        let names = (0..<3).map { _ in fileName(daysAgo: 0.1) }
        StubURLProtocol.reset([.failure(.notConnectedToInternet)])
        let step = makeStep(policy: policy)
        for (index, name) in names.dropLast().enumerated() {
            send(step, makeModel([name], host: "https://host\(index).test"))
        }
        waitUntil { names.dropLast().allSatisfy { name in self.sentFiles().filter { $0 == name }.count == 3 } }
        waitUntil { names.dropLast().allSatisfy { fileExists($0) } }
        _ = step.pendingCount

        /// an event for one more host
        StubURLProtocol.reset([.status(200, [:])])
        send(step, makeModel([names[2]], host: "https://host2.test"), new: true)
        waitUntil(timeout: 2) { step.pendingCount == 0 }
        XCTAssertEqual(Set(sentFiles()), Set(names))
    }

    // MARK: Undelivered event lifetime

    func testBacklogOlderThanLifetimeIsKeptAfterTheFirstFailure() {
        var policy = self.policy
        policy.minPause = 5
        policy.maxRetryDelay = 0.5
        StubURLProtocol.reset([.status(503, ["Retry-After": "1"])])
        let step = makeStep(policy: policy)
        /// stored during two days without network
        let backlog = (0..<3).map { _ in fileName(daysAgo: 2) }
        send(step, makeModel(backlog))

        waitUntil { StubURLProtocol.requests.count == 1 }
        waitUntil { fileExists(backlog[0]) }
        XCTAssertEqual(step.pendingCount, 3)
        XCTAssertEqual(backlog.filter { fileExists($0) }, backlog)

        deleteOfflineData(step)
        waitUntil { step.pendingCount == 0 }
        XCTAssertEqual(StubURLProtocol.requests.count, 1)
    }

    func testRequestsAreDeletedOnceTheirHostFailsForLifetime() {
        StubURLProtocol.reset([.status(503, [:])])
        let step = makeStep { $0.undeliveredEventLifetime = 1 }
        let names = [2, 1, 0].map { fileName(daysAgo: $0) }
        let begin = Date()
        send(step, makeModel(names))

        /// the first failure starts the lifetime of every request, whatever its age
        waitUntil { self.failureDates.count == 1 }
        XCTAssertEqual(step.pendingCount, 3)
        waitUntil { step.pendingCount == 0 }
        XCTAssertGreaterThanOrEqual(Date().timeIntervalSince(begin), 1)
        XCTAssertEqual(names.filter { fileExists($0) }, [])
        XCTAssertEqual(failureDates, [:])
    }

    func testBacklogIsKeptWhenItsHostWorkedSinceTheFailure() {
        var policy = self.policy
        policy.minPause = 5
        policy.maxRetryDelay = 0.5
        /// the server asks to wait twice, a lifetime apart, and accepts requests in between
        let wait = StubURLProtocol.Reply.status(429, ["Retry-After": "1"])
        StubURLProtocol.reset([.status(200, [:]), wait])
        failureDates = ["collect.test:": Date().addingTimeInterval(-1.5 * 86_400)]
        let step = makeStep(policy: policy)
        let backlog = (0..<5).map { _ in fileName(daysAgo: 3) }
        send(step, makeModel(backlog))

        waitUntil { StubURLProtocol.requests.count == 2 }
        waitUntil { fileExists(backlog[1]) }
        XCTAssertEqual(step.pendingCount, 4)
        XCTAssertEqual(backlog.filter { fileExists($0) }, Array(backlog.dropFirst()))
        /// the lifetime starts again from the second failure
        XCTAssertEqual(failureDates["collect.test:"]?.timeIntervalSinceNow ?? -.infinity, 0, accuracy: 5)

        deleteOfflineData(step)
        waitUntil { step.pendingCount == 0 }
    }

    func testRequestThatKeepsFailingIsDeletedThoughItsHostWorks() {
        let failing = fileName(daysAgo: 0)
        StubURLProtocol.reset([.status(200, [:])], failing: [failing])
        let step = makeStep { $0.undeliveredEventLifetime = 1 }
        let begin = Date()
        send(step, makeModel([failing]))
        waitUntil { self.failureDates.count == 1 }

        /// the host accepts other requests all along
        var delivered: [String] = []
        while step.pendingCount > 0 && Date().timeIntervalSince(begin) < 5 {
            delivered.append(fileName(daysAgo: 0))
            send(step, makeModel([delivered.last!]))
            Thread.sleep(forTimeInterval: 0.1)
        }
        /// without deliveries, the failures of the host would end up deleting it too
        XCTAssertLessThan(Date().timeIntervalSince(begin), 5)
        XCTAssertFalse(fileExists(failing))
        XCTAssertGreaterThanOrEqual(Date().timeIntervalSince(begin), 1)
        XCTAssertGreaterThan(sentFiles().filter { $0 == failing }.count, 3)
        XCTAssertEqual(sentFiles().filter { $0 != failing }, delivered)
    }

    func testFailureDateOfARequestSurvivesARelaunch() {
        /// no attempt after the third one of each step during the test
        var policy = self.policy
        policy.minPause = 5
        let failing = fileName(daysAgo: 0)
        StubURLProtocol.reset([.status(200, [:])], failing: [failing])
        let first = makeStep(policy: policy) { $0.undeliveredEventLifetime = 0.5 }
        send(first, makeModel([failing]))
        waitUntil { self.failureDates.count == 1 }
        waitUntil { fileExists(failing) }
        Thread.sleep(forTimeInterval: 0.6)

        /// a delivery clears the failure date of the host, but not the one in the file
        let second = makeStep(policy: policy) { $0.undeliveredEventLifetime = 0.5 }
        send(second, makeModel(["other"]))
        waitUntil { self.failureDates.isEmpty }
        send(second, readModel([failing]))
        XCTAssertEqual(second.pendingCount, 1)
        waitUntil { second.pendingCount == 0 }
        XCTAssertEqual(sentFiles().filter { $0 == failing }.count, 6)
        XCTAssertFalse(fileExists(failing))

        deleteOfflineData(first)
        waitUntil { first.pendingCount == 0 }
    }

    func testHostThatKeepsLosingRequestsDoesNotKeepOldOnes() {
        /// no attempt after the second one during the test
        var policy = self.policy
        policy.minPause = 5
        StubURLProtocol.reset([.failure(.networkConnectionLost)])
        failureDates = ["collect.test:": Date().addingTimeInterval(-1.5 * 86_400)]
        let step = makeStep(policy: policy)
        let old = (0..<4).map { _ in fileName(daysAgo: 2) }
        let recent = fileName(daysAgo: 1)
        send(step, makeModel(old + [recent]))

        waitUntil { step.pendingCount == 1 }
        XCTAssertEqual(sentFiles(), Array(old.prefix(2)))
        XCTAssertEqual((old + [recent]).filter { fileExists($0) }, [recent])

        deleteOfflineData(step)
        waitUntil { step.pendingCount == 0 }
    }

    func testRequestsCreatedAfterTheFailureAreKept() {
        /// no attempt after the third one during the test
        var policy = self.policy
        policy.minPause = 5
        StubURLProtocol.reset([.status(503, [:])])
        /// the host failed three days ago, then the device was offline
        failureDates = ["collect.test:": Date().addingTimeInterval(-3 * 86_400)]
        let step = makeStep(policy: policy)
        let old = [5, 4].map { fileName(daysAgo: $0) }
        let recent = [2, 1].map { fileName(daysAgo: $0) }
        send(step, makeModel(old + recent))

        waitUntil { step.pendingCount == 2 }
        XCTAssertEqual(sentFiles(), [old[0], old[0], old[0]])
        XCTAssertEqual((old + recent).filter { fileExists($0) }, recent)
        /// the requests left get the whole lifetime from now on
        XCTAssertEqual(failureDates["collect.test:"]?.timeIntervalSinceNow ?? -.infinity, 0, accuracy: 5)
        /// the deleted ones are not remembered as queued
        send(step, makeModel([old[1]]))
        XCTAssertEqual(step.pendingCount, 3)

        deleteOfflineData(step)
        waitUntil { step.pendingCount == 0 }
    }

    func testFailureDateSurvivesARelaunch() {
        /// no attempt after the third one of each step during the test
        var policy = self.policy
        policy.minPause = 5
        StubURLProtocol.reset([.status(503, [:])])
        let name = fileName(daysAgo: 0)
        let first = makeStep(policy: policy) { $0.undeliveredEventLifetime = 0.5 }
        send(first, makeModel([name]))
        waitUntil { self.failureDates.count == 1 }
        waitUntil { fileExists(name) }
        Thread.sleep(forTimeInterval: 0.6)

        let second = makeStep(policy: policy) { $0.undeliveredEventLifetime = 0.5 }
        send(second, makeModel([name]))
        waitUntil { StubURLProtocol.requests.count == 6 }
        waitUntil { second.pendingCount == 0 }
        XCTAssertFalse(fileExists(name))

        deleteOfflineData(first)
        waitUntil { first.pendingCount == 0 }
    }

    func testFailureDateIsRemovedOnceEverythingIsDelivered() {
        let error = StubURLProtocol.Reply.status(503, [:])
        StubURLProtocol.reset([error, error, error, .status(200, [:])])
        let step = makeStep()
        send(step, makeModel(["a", "b"]))

        waitUntil { self.failureDates.count == 1 }
        waitUntil { step.pendingCount == 0 }
        XCTAssertEqual(sentFiles(), ["a", "a", "a", "b", "a"])
        XCTAssertEqual(failureDates, [:])
    }

    func testFailureDateAheadOfNowIsReplaced() {
        var policy = self.policy
        policy.minPause = 5
        StubURLProtocol.reset([.status(503, [:])])
        /// the clock was set back since the failure
        failureDates = ["collect.test:": Date().addingTimeInterval(86_400)]
        let step = makeStep(policy: policy)
        let name = fileName(daysAgo: 2)
        let model = BuiltModel(uri: "https://collect.test/event", body: "{\"events\":[]}", chunks: nil, mustBeSaved: false)
        XCTAssertTrue(StorageStep.shared.restoreData(model, key: fileURL(name).absoluteString, encryptionMode: .None, failureDate: Date().addingTimeInterval(86_400)))
        send(step, readModel([name]))

        waitUntil { (self.failureDates["collect.test:"] ?? .distantFuture) <= Date() }
        waitUntil { fileExists(name) }
        XCTAssertEqual(step.pendingCount, 1)
        XCTAssertLessThanOrEqual(readModel([name]).storage.values.first?.failureDate ?? .distantFuture, Date())

        deleteOfflineData(step)
        waitUntil { step.pendingCount == 0 }
    }

    func testOldRequestsOfOtherHostsAreKept() {
        let failing = fileName(daysAgo: 2)
        let other = (0..<6).map { _ in fileName(daysAgo: 2) }
        failureDates = ["failing.test:": Date().addingTimeInterval(-1.5 * 86_400), "collect.test:": Date().addingTimeInterval(-1.5 * 86_400)]
        StubURLProtocol.reset([.status(200, [:])], delay: 0.3, failing: [failing])
        let step = makeStep()
        send(step, makeModel([failing], host: "https://failing.test"))
        send(step, makeModel(other))

        /// the failing host gives up after about 0.9 s, while the other host still has old requests to send
        waitUntil { step.pendingCount == 0 }
        XCTAssertEqual(sentFiles().filter { $0 == failing }, [failing, failing, failing])
        XCTAssertEqual(sentFiles().filter { $0 != failing }, other)
        XCTAssertFalse(fileExists(failing))
    }

    func testUndeliveredEventLifetimeIsConfigurable() {
        /// no attempt after the third one during the test
        var policy = self.policy
        policy.minPause = 5
        StubURLProtocol.reset([.failure(.cannotFindHost)])
        failureDates = ["one.test:": Date().addingTimeInterval(-40), "two.test:": Date().addingTimeInterval(-364 * 86_400)]
        let step = makeStep(policy: policy) { $0.undeliveredEventLifetime = 30 }
        let kept = makeStep(policy: policy) { $0.undeliveredEventLifetime = nil }
        let old = StorageStep.shared.makeFileName(date: Date().addingTimeInterval(-60))
        let older = fileName(daysAgo: 365)
        send(step, makeModel([old], host: "https://one.test"))
        send(kept, makeModel([older], host: "https://two.test"))

        waitUntil { StubURLProtocol.requests.count == 6 }
        waitUntil { step.pendingCount == 0 }
        settle()
        XCTAssertFalse(fileExists(old))
        XCTAssertTrue(fileExists(older))
        XCTAssertEqual(kept.pendingCount, 1)

        deleteOfflineData(kept)
        waitUntil { kept.pendingCount == 0 }
    }

    func testOldRequestIsKeptWhileOffline() {
        /// no attempt after the third one during the test
        var policy = self.policy
        policy.minPause = 5
        StubURLProtocol.reset([.failure(.notConnectedToInternet)])
        failureDates = ["collect.test:": Date().addingTimeInterval(-1.5 * 86_400)]
        let step = makeStep(policy: policy)
        let old = fileName(daysAgo: 2)
        send(step, makeModel([old]))

        /// it waits for the network to come back
        waitUntil { StubURLProtocol.requests.count == 3 }
        settle()
        XCTAssertTrue(fileExists(old))
        XCTAssertEqual(step.pendingCount, 1)

        deleteOfflineData(step)
        waitUntil { step.pendingCount == 0 }
    }

    func testHostBlockedByTheSystemIsNotTakenForAnOfflineDevice() {
        /// "offline" for one host while the app has a network
        let blocked = (0..<2).map { _ in fileName(daysAgo: 1) }
        let other = fileName(daysAgo: 1)
        StubURLProtocol.reset([.status(200, [:])], offline: Set(blocked))
        let step = makeStep(hasNetwork: true) { $0.undeliveredEventLifetime = 1 }
        send(step, makeModel(blocked, host: "https://blocked.test"))
        waitUntil { self.failureDates.count == 1 }

        /// other hosts do not pause, and the events do not pile up forever
        send(step, makeModel([other]))
        waitUntil(timeout: 0.2) { self.sentFiles().contains(other) }
        waitUntil { step.pendingCount == 0 }
        XCTAssertEqual(blocked.filter { fileExists($0) }, [])
    }

    func testNetworkTheSessionMustNotUseIsNotTakenForABlockedHost() {
        /// e.g. on a cellular network, when the app only lets the SDK use Wi-Fi
        StubURLProtocol.reset([.restricted(.cellular)])
        failureDates = ["collect.test:": Date().addingTimeInterval(-1.5 * 86_400)]
        let step = makeStep(hasNetwork: true)
        let old = fileName(daysAgo: 2)
        send(step, makeModel([old]))

        /// the event is kept until the next Wi-Fi, however long it takes
        waitUntil { StubURLProtocol.requests.count >= 6 }
        waitUntil { fileExists(old) }
        XCTAssertEqual(step.pendingCount, 1)

        StubURLProtocol.reset([.status(200, [:])])
        send(step, makeModel(["new"]), new: true)
        waitUntil(timeout: 2) { step.pendingCount == 0 }
        XCTAssertEqual(Set(sentFiles()), ["new", old])
    }

    func testTimeoutOfASessionThatWaitsForANetworkMeansOffline() throws {
        /// the TLS handshake never completes: the request times out before any of it goes out
        let server = try LocalServer(.silent)
        waitUntil { server.port != nil }
        var policy = self.policy
        policy.maxAttempts = 1
        for hasNetwork in [true, false] {
            let step = makeStep(policy: policy, stub: false, hasNetwork: hasNetwork) { ec in
                ec.configureURLSession = {
                    $0.connectionProxyDictionary = [:]
                    $0.waitsForConnectivity = true
                    /// the request timeout only starts once connected
                    $0.timeoutIntervalForResource = 0.4
                }
            }
            send(step, makeModel([fileName(daysAgo: 0.1)], host: "https://127.0.0.1:\(try XCTUnwrap(server.port))"))

            if hasNetwork {
                waitUntil { self.failureDates.count == 1 }
            } else {
                /// the failure does not count against the host, whose events would be deleted if it lasted
                Thread.sleep(forTimeInterval: 1.5)
                XCTAssertEqual(failureDates, [:])
            }
            XCTAssertEqual(step.pendingCount, 1)
            deleteOfflineData(step)
            waitUntil { step.pendingCount == 0 }
        }
    }

    func testTheSystemTellsWhetherTheAppHasANetwork() {
        let monitor = NWPathMonitor()
        let updated = expectation(description: "updated")
        updated.assertForOverFulfill = false
        var hasNetwork = false
        monitor.pathUpdateHandler = {
            hasNetwork = $0.status == .satisfied
            updated.fulfill()
        }
        monitor.start(queue: .main)
        wait(for: [updated], timeout: 5)
        monitor.cancel()

        StubURLProtocol.reset([.failure(.notConnectedToInternet)])
        var ec = PA.ExtendedConfiguration()
        ec.configureURLSession = { $0.protocolClasses = [StubURLProtocol.self] }
        let step = SendStep(ec: ec, policy: policy, userDefaults: userDefaults)
        send(step, makeModel([fileName(daysAgo: 1)]))
        waitUntil { StubURLProtocol.requests.count >= 6 }
        /// only a failure of the host has a date
        XCTAssertEqual(failureDates.count, hasNetwork ? 1 : 0)

        deleteOfflineData(step)
        waitUntil { step.pendingCount == 0 }
    }

    func testServerErrorPauseDoesNotEndWithNextFlush() {
        var policy = self.policy
        policy.minPause = 1
        StubURLProtocol.reset([.status(503, [:]), .status(503, [:]), .status(503, [:]), .status(200, [:])])
        let step = makeStep(policy: policy)
        send(step, makeModel(["a"]))
        waitUntil { StubURLProtocol.requests.count == 3 }
        waitUntil { fileExists("a") }
        _ = step.pendingCount

        send(step, makeModel(["b"]))
        settle()
        XCTAssertEqual(StubURLProtocol.requests.count, 3)
        waitUntil { StubURLProtocol.requests.count == 5 }
        XCTAssertEqual(sentFiles(), ["a", "a", "a", "a", "b"])
    }

    // MARK: Events that must not be stored

    func testMemoryOnlyRequestsAreNeverStored() {
        for error: URLError.Code in [.cannotConnectToHost, .notConnectedToInternet] {
            var policy = self.policy
            policy.retryDelay = 0.2
            policy.minPause = 5
            let failure = StubURLProtocol.Reply.failure(error)
            StubURLProtocol.reset([failure, failure, failure, .status(200, [:])])
            let step = makeStep(policy: policy)
            send(step, makeModel(["a", "b"], memoryOnly: true))

            /// while "a" waits for its next attempt
            waitUntil { StubURLProtocol.requests.count == 1 }
            while step.pendingCount == 2 {
                XCTAssertFalse(fileExists("a"), "\(error)")
                XCTAssertFalse(fileExists("b"), "\(error)")
                Thread.sleep(forTimeInterval: 0.01)
            }
            XCTAssertFalse(fileExists("a"), "\(error)")
            XCTAssertFalse(fileExists("b"), "\(error)")

            /// "a" is dropped after its last attempt, "b" does not wait for the end of the pause
            waitUntil(timeout: 1) { step.pendingCount == 0 }
            XCTAssertEqual(sentFiles(), ["a", "a", "a", "b"], "\(error)")
            XCTAssertEqual(failureDates, [:], "\(error)")
        }
    }

    func testMemoryOnlyRequestsGetOneAttemptEachWhileTheHostFails() {
        for error: URLError.Code in [.cannotFindHost, .notConnectedToInternet] {
            var policy = self.policy
            policy.minPause = 5
            StubURLProtocol.reset([.failure(error)])
            let step = makeStep(policy: policy)
            /// one call, then one call per event
            send(step, makeModel(["a", "b", "c"], memoryOnly: true), new: true)
            waitUntil(timeout: 1) { step.pendingCount == 0 }
            XCTAssertEqual(sentFiles(), ["a", "a", "a", "b", "c"], "\(error)")
            send(step, makeModel(["d"], memoryOnly: true), new: true)
            waitUntil(timeout: 1) { step.pendingCount == 0 }
            XCTAssertEqual(sentFiles(), ["a", "a", "a", "b", "c", "d"], "\(error)")

            /// the host works again: a request that fails later gets all its attempts
            let failure = StubURLProtocol.Reply.failure(error)
            StubURLProtocol.reset([.status(200, [:]), failure, failure, .status(200, [:])])
            send(step, makeModel(["e"], memoryOnly: true), new: true)
            waitUntil(timeout: 1) { step.pendingCount == 0 }
            send(step, makeModel(["f"], memoryOnly: true), new: true)
            waitUntil(timeout: 1) { step.pendingCount == 0 }
            XCTAssertEqual(sentFiles(), ["e", "f", "f", "f"], "\(error)")
        }
    }

    func testStoredRequestsWaitForThePauseWhileMemoryOnlyOnesGo() {
        var policy = self.policy
        policy.minPause = 1
        policy.jitter = 1...1
        let failure = StubURLProtocol.Reply.status(503, [:])
        StubURLProtocol.reset([failure, failure, failure, failure, .status(200, [:])])
        let step = makeStep(policy: policy)
        send(step, makeModel(["stored"]))
        waitUntil { StubURLProtocol.requests.count == 3 }
        waitUntil { fileExists("stored") }

        /// neither the failure of "a" nor the delivery of "b" changes the pause
        send(step, makeModel(["a", "b"], memoryOnly: true), new: true)
        waitUntil(timeout: 0.5) { step.pendingCount == 1 }
        XCTAssertEqual(sentFiles(), ["stored", "stored", "stored", "a", "b"])
        XCTAssertTrue(fileExists("stored"))

        waitUntil { step.pendingCount == 0 }
        let dates = StubURLProtocol.requests.map(\.date)
        guard dates.count == 6 else {
            return XCTFail("\(dates.count) requests")
        }
        XCTAssertGreaterThanOrEqual(dates[5].timeIntervalSince(dates[2]), 0.95)
        XCTAssertLessThan(dates[5].timeIntervalSince(dates[2]), 1.8)
    }

    func testMemoryOnlyRequestsWaitWhenTheServerAsksTo() {
        var policy = self.policy
        policy.maxRetryDelay = 0.5
        policy.minPause = 5
        policy.jitter = 1...1
        StubURLProtocol.reset([.status(503, ["Retry-After": "1"]), .status(200, [:])])
        let step = makeStep(policy: policy)
        send(step, makeModel(["a"], memoryOnly: true), new: true)
        waitUntil { self.retryDates.count == 1 }
        send(step, makeModel(["b"], memoryOnly: true), new: true)

        /// as long as the server asked, not until the end of the longer pause of the SDK
        waitUntil(timeout: 3) { step.pendingCount == 0 }
        XCTAssertEqual(sentFiles(), ["a", "a", "b"])
        let dates = StubURLProtocol.requests.map(\.date)
        XCTAssertGreaterThanOrEqual(dates[1].timeIntervalSince(dates[0]), 0.95)
        XCTAssertEqual(retryDates, [:])
    }

    func testRetryAfterReceivedDuringAPauseIsRespected() {
        var policy = self.policy
        policy.maxRetryDelay = 0.5
        policy.jitter = 1...1
        let failure = StubURLProtocol.Reply.status(503, [:])
        StubURLProtocol.reset([failure, failure, failure, .status(503, ["Retry-After": "1"]), .status(200, [:])])
        let step = makeStep(policy: policy)
        send(step, makeModel(["stored"]))
        waitUntil { StubURLProtocol.requests.count == 3 }
        waitUntil { fileExists("stored") }

        /// the pause of the SDK ends first, after 0.3 s
        send(step, makeModel(["a"], memoryOnly: true), new: true)
        waitUntil { step.pendingCount == 0 }
        XCTAssertEqual(sentFiles(), ["stored", "stored", "stored", "a", "stored"])
        let dates = StubURLProtocol.requests.map(\.date)
        guard dates.count == 5 else {
            return XCTFail("\(dates.count) requests")
        }
        XCTAssertGreaterThanOrEqual(dates[4].timeIntervalSince(dates[3]), 0.95)
    }

    func testMemoryOnlyRequestsAreNotSpacedAfterAPauseThatDidNotHoldThemBack() {
        let failure = StubURLProtocol.Reply.status(503, [:])
        StubURLProtocol.reset([failure, failure, failure, .status(200, [:])], delay: 0.05)
        let step = makeStep()
        let names = (0..<15).map { "e\($0)" }
        for name in names {
            send(step, makeModel([name], intervalMs: 2000, memoryOnly: true), new: true)
        }

        /// the pause ends after 0.3 to 0.45 s, while they wait for one another
        waitUntil(timeout: 2.5) { step.pendingCount == 0 }
        XCTAssertEqual(sentFiles(), ["e0", "e0"] + names)
    }

    func testMemoryOnlyRequestsAreNotSpacedByTheEndOfAnOfflinePause() {
        var policy = self.policy
        policy.minPause = 30
        StubURLProtocol.reset([.failure(.notConnectedToInternet)], delay: 0.05)
        let step = makeStep(policy: policy)
        /// each new event ends the pause, while the previous ones wait for one another
        let names = (0..<8).map { "e\($0)" }
        for name in names {
            send(step, makeModel([name], intervalMs: 2000, memoryOnly: true), new: true)
            Thread.sleep(forTimeInterval: 0.03)
        }

        waitUntil(timeout: 2) { step.pendingCount == 0 }
        XCTAssertEqual(sentFiles(), ["e0", "e0"] + names)
    }

    func testMemoryOnlyRequestsWaitForTheServerOnlyOnce() {
        var policy = self.policy
        policy.maxRetryDelay = 0.1
        policy.maxRetryAfter = 0.5
        policy.jitter = 1...1
        /// the pauses of the SDK end first
        policy.maxPause = 0.3
        let wait = StubURLProtocol.Reply.status(503, ["Retry-After": "1"])
        StubURLProtocol.reset([wait, wait, .status(200, [:])])
        let step = makeStep(policy: policy)
        send(step, makeModel(["a"], memoryOnly: true), new: true)
        waitUntil { self.retryDates.count == 1 }
        for name in ["b", "c"] {
            send(step, makeModel([name], memoryOnly: true), new: true)
        }
        send(step, makeModel(["stored"]), new: true)
        XCTAssertEqual(step.pendingCount, 4)

        /// "a" is asked to wait again: the events that waited with it are dropped, unlike the stored one
        waitUntil { StubURLProtocol.requests.count == 2 }
        waitUntil { step.pendingCount == 1 }
        XCTAssertTrue(fileExists("stored"))
        /// this one only waits now
        send(step, makeModel(["d"], memoryOnly: true), new: true)

        waitUntil { step.pendingCount == 0 }
        XCTAssertEqual(sentFiles(), ["a", "a", "stored", "d"])
    }

    /// Events of a privacy mode that allows to store no visitor data, stored while the device was offline
    func testStoredMemoryOnlyRequestsAlsoWaitForTheServerOnce() {
        var policy = self.policy
        policy.maxRetryDelay = 0.1
        policy.maxRetryAfter = 0.3
        policy.jitter = 1...1
        StubURLProtocol.reset([.status(503, ["Retry-After": "1"]), .status(200, [:])])
        let step = makeStep(policy: policy)
        send(step, makeModel(["a", "b", "c"], memoryOnly: true))
        waitUntil { step.pendingCount == 0 }
        /// the one that failed goes last
        XCTAssertEqual(sentFiles(), ["a", "b", "c", "a"])
    }

    func testMemoryOnlyRequestsGetAllTheirAttemptsAgainOnceTheHostRejectsOne() {
        var policy = self.policy
        policy.minPause = 5
        let failure = StubURLProtocol.Reply.failure(.cannotFindHost)
        StubURLProtocol.reset([failure, failure, failure, .status(400, [:]), failure, failure, .status(200, [:])])
        let step = makeStep(policy: policy)
        for name in ["a", "b", "c"] {
            send(step, makeModel([name], memoryOnly: true), new: true)
        }

        /// the host answers "b": it can be reached again
        waitUntil(timeout: 2) { step.pendingCount == 0 }
        XCTAssertEqual(sentFiles(), ["a", "a", "a", "b", "c", "c", "c"])
    }

    func testMemoryOnlyRequestsGetOneAttemptAfterLostRequestsInARow() {
        var policy = self.policy
        policy.minPause = 5
        let lost = StubURLProtocol.Reply.failure(.networkConnectionLost)
        StubURLProtocol.reset([lost, lost, .failure(.cannotFindHost), .status(200, [:])])
        let step = makeStep(policy: policy)
        for name in ["a", "b", "c", "d"] {
            send(step, makeModel([name], memoryOnly: true), new: true)
        }

        waitUntil(timeout: 2) { step.pendingCount == 0 }
        XCTAssertEqual(sentFiles(), ["a", "b", "c", "d"])
    }

    func testMemoryOnlyRequestIsSentAgainAfterALongRetryAfter() {
        var policy = self.policy
        policy.maxRetryDelay = 0.1
        let wait = StubURLProtocol.Reply.status(429, ["Retry-After": "1"])
        policy.jitter = 1...1
        policy.maxRetryAfter = 0.3
        StubURLProtocol.reset([wait, .status(200, [:])])
        let step = makeStep(policy: policy)
        send(step, makeModel(["a"], memoryOnly: true), new: true)
        waitUntil { step.pendingCount == 0 }
        XCTAssertEqual(sentFiles(), ["a", "a"])

        /// dropped when the server asks to wait again
        StubURLProtocol.reset([wait])
        send(step, makeModel(["b"], memoryOnly: true), new: true)
        waitUntil { step.pendingCount == 0 }
        XCTAssertEqual(sentFiles(), ["b", "b"])
        XCTAssertFalse(fileExists("b"))
    }

    // MARK: Data given to the app

    func testQueuedOrSentRequestsAreNotGivenToTheApp() {
        StubURLProtocol.reset([.status(200, [:])], delay: 0.3)
        let step = makeStep()
        let model = makeModel(["sent", "sending", "waiting"])
        send(step, model)
        waitUntil { self.sentFiles().contains("sending") }
        let new = makeModel(["new"])
        /// as read before the first request was sent
        let read = model.storage.merging(new.storage) { first, _ in first }

        XCTAssertEqual(Set(step.notQueued(read).keys), Set(new.storage.keys))
        waitUntil { step.pendingCount == 0 }
        XCTAssertEqual(Set(step.notQueued(read).keys), Set(new.storage.keys))
    }

    func testRequestsAreFilteredForTheAppWhileItsCodeRuns() {
        /// the HTTP provider runs in the send queue, and may wait for the thread that tracks events
        final class Provider: CustomHTTPProvider {
            let called = DispatchSemaphore(value: 0)
            let done = DispatchSemaphore(value: 0)
            var headers: [String: String] {
                called.signal()
                done.wait()
                return [:]
            }
            let query: [String: String] = [:]
        }
        let provider = Provider()
        let step = makeStep { $0.httpProvider = provider }
        send(step, makeModel(["a"]))
        XCTAssertEqual(provider.called.wait(timeout: .now() + 5), .success)

        let filtered = expectation(description: "filtered")
        let new = makeModel(["new"])
        DispatchQueue.global().async {
            XCTAssertEqual(step.notQueued(new.storage).count, 1)
            filtered.fulfill()
        }
        wait(for: [filtered], timeout: 2)
        provider.done.signal()
        waitUntil { step.pendingCount == 0 }
    }

    // MARK: Deleting offline data

    func testDeleteOfflineDataDropsQueuedRequests() {
        var policy = self.policy
        policy.minPause = 1
        StubURLProtocol.reset([.failure(.cannotConnectToHost)])
        let step = makeStep(policy: policy)
        let name = StorageStep.shared.makeFileName(date: Date().addingTimeInterval(-60))
        send(step, makeModel([name]))
        waitUntil { StubURLProtocol.requests.count == 3 }
        waitUntil { self.failureDates.count == 1 }
        waitUntil { fileExists(name) }

        deleteOfflineData(step)
        waitUntil { step.pendingCount == 0 }
        XCTAssertEqual(StubURLProtocol.requests.count, 3)
        XCTAssertFalse(fileExists(name))
        /// nothing waits for the host any more
        XCTAssertEqual(failureDates, [:])
    }

    func testDeleteOfflineDataKeepsRecentQueuedRequests() {
        var policy = self.policy
        policy.minPause = 5
        StubURLProtocol.reset([.failure(.cannotConnectToHost)])
        let step = makeStep(policy: policy)
        let (old, recent) = (fileName(daysAgo: 2), fileName(daysAgo: 0.1))
        send(step, makeModel([old, recent]))
        waitUntil { StubURLProtocol.requests.count == 3 }
        waitUntil { fileExists(old) }

        deleteOfflineData(step, remaining: 1)
        waitUntil { step.pendingCount == 1 }
        settle()
        XCTAssertEqual(step.pendingCount, 1)
        XCTAssertFalse(fileExists(old))
        XCTAssertTrue(fileExists(recent))

        deleteOfflineData(step)
        waitUntil { step.pendingCount == 0 }
    }

    func testDeletedRequestKeptInMemoryIsNotSentAgain() throws {
        var policy = self.policy
        policy.retryDelay = 0.5
        StubURLProtocol.reset([.failure(.cannotConnectToHost)], delay: 0.2)
        let step = makeStep(policy: policy)
        let name = StorageStep.shared.makeFileName(date: Date().addingTimeInterval(-60))
        send(step, makeModel([name]))
        waitUntil { StubURLProtocol.requests.count == 1 }

        /// the request can't be written back, so it waits for its next attempt in memory only
        try FileManager.default.removeItem(at: directory)
        Thread.sleep(forTimeInterval: 0.3)
        deleteOfflineData(step)

        waitUntil { step.pendingCount == 0 }
        settle()
        XCTAssertEqual(StubURLProtocol.requests.count, 1)
    }

    func testDeleteOfflineDataDropsRequestsKeptInMemoryOnly() {
        var policy = self.policy
        policy.retryDelay = 0.5
        StubURLProtocol.reset([.failure(.cannotConnectToHost)])
        let step = makeStep(policy: policy)
        send(step, makeModel((0..<2).map { _ in fileName(daysAgo: 0.1) }, memoryOnly: true))
        waitUntil { StubURLProtocol.requests.count == 1 }
        waitUntil { StubURLProtocol.isIdle }

        /// one waits for its next attempt, the other one for its first
        deleteOfflineData(step)
        waitUntil { step.pendingCount == 0 }
        settle()
        XCTAssertEqual(StubURLProtocol.requests.count, 1)
    }

    func testDeleteOfflineDataDuringOfflinePauseDropsRequestsAtOnce() {
        var policy = self.policy
        policy.minPause = 5
        StubURLProtocol.reset([.failure(.notConnectedToInternet)])
        let step = makeStep(policy: policy)
        let name = StorageStep.shared.makeFileName(date: Date().addingTimeInterval(-60))
        send(step, makeModel([name]))
        waitUntil { StubURLProtocol.requests.count == 3 }
        waitUntil { fileExists(name) }
        _ = step.pendingCount

        deleteOfflineData(step)
        waitUntil(timeout: 1) { step.pendingCount == 0 }
        XCTAssertFalse(fileExists(name))
        XCTAssertEqual(StubURLProtocol.requests.count, 3)
    }

    func testDeleteOfflineDataStopsARequestThatIsStillConnecting() throws {
        /// the TLS handshake never completes: without a cancellation, the request would go on until its timeout
        let server = try LocalServer(.silent)
        waitUntil { server.port != nil }
        let step = makeStep(stub: false)
        let name = StorageStep.shared.makeFileName(date: Date().addingTimeInterval(-60))
        send(step, makeModel([name], host: "https://127.0.0.1:\(try XCTUnwrap(server.port))"))
        waitUntil { server.connectionCount == 1 }

        deleteOfflineData(step)
        waitUntil(timeout: 2) { step.pendingCount == 0 }
        settle()
        XCTAssertEqual(server.connectionCount, 1)
        XCTAssertFalse(fileExists(name))
    }

    func testDeleteOfflineDataDuringRequestDoesNotStoreItAgain() {
        StubURLProtocol.reset([.failure(.cannotConnectToHost)], delay: 0.3)
        let step = makeStep()
        let name = StorageStep.shared.makeFileName(date: Date().addingTimeInterval(-60))
        send(step, makeModel([name]))
        waitUntil { StubURLProtocol.requests.count == 1 }

        deleteOfflineData(step)
        waitUntil { step.pendingCount == 0 }
        settle()
        XCTAssertEqual(StubURLProtocol.requests.count, 1)
        XCTAssertFalse(fileExists(name))
    }
}

class StorageStepTests: XCTestCase {

    private let prefix = "PianoAnalytics-Offline-File_"
    private let directory = "file:///var/mobile/Documents/"
    /// Neither UTC nor, most likely, the zone of the machine, so that reading legacy names in another zone fails
    private let legacyTimeZone = TimeZone(identifier: "Asia/Kathmandu")!

    private func legacyName(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd-HH:mm:ss.SSS"
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = legacyTimeZone
        return prefix + formatter.string(from: date)
    }

    func testFileNamesAreUniqueAndChronological() {
        let names = (0..<1000).map { _ in StorageStep.shared.makeFileName() }

        XCTAssertEqual(Set(names).count, names.count)
        XCTAssertEqual(names, names.sorted())
    }

    func testFileNamesUseUTC() {
        let name = StorageStep.shared.makeFileName(date: Date(timeIntervalSince1970: 1_797_408_832.5))

        XCTAssertTrue(name.hasPrefix(prefix + "2026-12-16-08:13:52.500Z_"), name)
    }

    func testFileDateIsReadFromLegacyAndCurrentNames() throws {
        let storage = StorageStep(legacyTimeZone: legacyTimeZone)
        let date = Date(timeIntervalSince1970: 1_797_408_832.5)
        let legacy = directory + legacyName(date)
        let current = directory + storage.makeFileName(date: date)

        XCTAssertEqual(try XCTUnwrap(storage.fileDate(legacy)).timeIntervalSince1970, date.timeIntervalSince1970, accuracy: 0.001)
        XCTAssertEqual(try XCTUnwrap(storage.fileDate(current)).timeIntervalSince1970, date.timeIntervalSince1970, accuracy: 0.001)
        XCTAssertNil(storage.fileDate(directory + "other-file"))
    }

    func testFilesStayWhereEarlierVersionsStoredThem() throws {
        #if os(tvOS)
        let path = "/Library/Caches"
        #else
        let path = "/Documents"
        #endif
        let stored = try XCTUnwrap(StorageStep().getDocumentsDirectory())
        XCTAssertTrue(stored.path.hasSuffix(path), stored.path)
    }

    func testFilesAreOrderedByDate() {
        let storage = StorageStep(legacyTimeZone: legacyTimeZone)
        let now = Date()
        let legacy = directory + legacyName(now.addingTimeInterval(-3600))
        let older = directory + storage.makeFileName(date: now.addingTimeInterval(-7200))
        let newest = directory + storage.makeFileName(date: now)
        let other = directory + "other-file"

        XCTAssertEqual(storage.chronologicalOrder([newest, legacy, other, older]).map(\.key), [other, older, legacy, newest])
    }

    func testExpiredFiles() {
        let storage = StorageStep(legacyTimeZone: legacyTimeZone)
        let now = Date()
        let limit = storage.expiryDate(remainingDays: 1)

        XCTAssertTrue(storage.isExpired(directory + storage.makeFileName(date: now.addingTimeInterval(-2 * 86_400)), limit: limit))
        XCTAssertTrue(storage.isExpired(directory + legacyName(now.addingTimeInterval(-2 * 86_400)), limit: limit))
        XCTAssertFalse(storage.isExpired(directory + storage.makeFileName(date: now), limit: limit))
        XCTAssertTrue(storage.isExpired(directory + prefix + "unreadable", limit: limit))
        XCTAssertFalse(storage.isExpired(directory + "other-file", limit: limit))

        /// deleting all offline data deletes files dated ahead too, e.g. legacy local time names after a time zone change
        let all = storage.expiryDate(remainingDays: nil)
        XCTAssertTrue(storage.isExpired(directory + storage.makeFileName(date: now.addingTimeInterval(3600)), limit: all))
        XCTAssertTrue(storage.isExpired(directory + legacyName(now.addingTimeInterval(8 * 3600)), limit: all))
        XCTAssertFalse(storage.isExpired(directory + "other-file", limit: all))
    }

    /// A flush may read a file while SendStep writes it back. It would take half a file for a damaged one and delete it
    func testFileIsNeverSeenHalfWritten() throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let storage = StorageStep(directory: directory)
        let file = directory.appendingPathComponent(storage.makeFileName())
        let model = BuiltModel(uri: "https://collect.test/event", body: String(repeating: "e", count: 2_000_000), chunks: nil, mustBeSaved: false)

        let writes = DispatchGroup()
        DispatchQueue.global().async(group: writes) {
            for _ in 0..<100 {
                try? FileManager.default.removeItem(at: file)
                _ = storage.restoreData(model, key: file.absoluteString, encryptionMode: .None)
            }
        }
        var seen = Set<Int>()
        while writes.wait(timeout: .now()) == .timedOut {
            if let data = try? Data(contentsOf: file) {
                seen.insert(data.count)
            }
        }
        XCTAssertEqual(seen, [try Data(contentsOf: file).count])
    }

    func testWrittenFileIsNeverSeenUnderATemporaryName() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("StorageStepTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let storage = StorageStep()
        let name = storage.makeFileName()
        let file = directory.appendingPathComponent(name)
        let model = BuiltModel(uri: "https://collect.test/event", body: String(repeating: "e", count: 2_000_000), chunks: nil, mustBeSaved: false)

        /// SendStep writes files back while flushes list the directory
        let writes = DispatchGroup()
        DispatchQueue.global().async(group: writes) {
            for _ in 0..<50 {
                _ = storage.restoreData(model, key: file.absoluteString, encryptionMode: .None)
            }
        }
        var seen = Set<String>()
        while writes.wait(timeout: .now()) == .timedOut {
            let names = try FileManager.default.contentsOfDirectory(atPath: directory.path)
            seen.formUnion(names.filter { $0.hasPrefix(self.prefix) })
        }

        XCTAssertEqual(seen, [name])
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), [name])
    }

    func testStoredFileIsDecryptedOnce() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("StorageStepTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let storage = StorageStep()
        let file = directory.appendingPathComponent(storage.makeFileName())
        func write(_ body: String) throws {
            try Data("{\"uri\":\"https://collect.test/event\",\"body\":\"\(body)\"}".utf8).write(to: file)
        }

        try write("first")
        /// as SendStep holds it while it is pending
        var pending = storage.readData(in: directory)
        XCTAssertEqual(pending.values.first?.body, "first")

        /// a file does not change once written, so it is not read again
        try write("second")
        XCTAssertEqual(storage.readData(in: directory).values.first?.body, "first")

        /// a deleted file leaves the cache
        try FileManager.default.removeItem(at: file)
        XCTAssertTrue(storage.readData(in: directory).isEmpty)
        try write("second")
        XCTAssertEqual(storage.readData(in: directory).values.first?.body, "second")
        pending = [:]
    }

    func testFilesAreEncryptedByDefault() throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let storage = StorageStep(directory: directory)
        let file = directory.appendingPathComponent(storage.makeFileName())
        let model = BuiltModel(uri: "https://collect.test/event", body: "{\"events\":[\"secret\"]}", chunks: nil, mustBeSaved: false)

        if storage.restoreData(model, key: file.absoluteString, encryptionMode: .Force) {
            XCTAssertFalse(try String(contentsOf: file, encoding: .utf8).contains("secret"))
            XCTAssertEqual(StorageStep(directory: directory).readData(in: directory).values.first?.body, model.body)
        } else {
            /// no key, e.g. in an unsigned macOS process
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), [])
        }
    }

    func testFileWhoseKeyMayComeBackIsKept() throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let storage = StorageStep(directory: directory)
        let file = directory.appendingPathComponent(storage.makeFileName())
        let sealed = try XCTUnwrap(Crypt.seal("{\"uri\":\"https://collect.test/event\",\"body\":\"{}\"}", using: SymmetricKey(size: .bits256)))
        try Data(sealed.utf8).write(to: file)

        XCTAssertTrue(storage.readData(in: directory).isEmpty)
        /// with a keychain, the key is known to be another one, and the file can never be read. An unsigned macOS process has none
        XCTAssertEqual(FileManager.default.fileExists(atPath: file.path), Crypt.decrypt(data: sealed) == .keyUnavailable)
    }

    func testFileWrittenBackIsNotDecryptedAgain() throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        var decryptions = 0
        let storage = StorageStep(directory: directory, decrypt: { data in
            decryptions += 1
            return .data(data)
        })
        let file = directory.appendingPathComponent(storage.makeFileName())
        try Data("{\"uri\":\"https://collect.test/event\",\"body\":\"{}\"}".utf8).write(to: file)
        /// as SendStep holds it while it is pending
        let (key, pending) = try XCTUnwrap(storage.readData(in: directory).first)
        XCTAssertEqual(decryptions, 1)

        /// another event is tracked while the request is being sent
        try FileManager.default.removeItem(at: file)
        XCTAssertTrue(storage.readData(in: directory).isEmpty)

        XCTAssertTrue(storage.restoreData(pending, key: key, encryptionMode: .None))
        for _ in 0..<3 {
            XCTAssertTrue(storage.readData(in: directory)[key] === pending)
        }
        XCTAssertEqual(decryptions, 1)
    }

    func testEventsDoNotStayInMemoryOnceTheyAreNotPending() throws {
        let directory = try makeDirectory()
        let storage = StorageStep()
        try Data("{\"uri\":\"https://collect.test/event\",\"body\":\"{}\"}".utf8).write(to: directory.appendingPathComponent(storage.makeFileName()))
        weak var model: BuiltModel?
        autoreleasepool {
            let pending = storage.readData(in: directory)
            model = pending.values.first
            XCTAssertNotNil(model)
        }
        XCTAssertNil(model)
    }

    func testStoredEventsAreLeftOutOfBackups() throws {
        /// restoring a backup would send again the events delivered since
        let directory = try makeDirectory()
        let storage = StorageStep(directory: directory)
        var m = Model()
        m.builtModel = BuiltModel(uri: "https://collect.test/event", body: nil, chunks: ["{}"], mustBeSaved: true)
        _ = storage.processSendEvents(m: &m, p: nil)

        let file = directory.appendingPathComponent(try XCTUnwrap(try names(in: directory).first))
        XCTAssertEqual(try file.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true)
    }

    private func makeDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("StorageStepTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return directory
    }

    private func names(in directory: URL) throws -> Set<String> {
        return Set(try FileManager.default.contentsOfDirectory(atPath: directory.path))
    }

    func testNewEventsAreStoredWithTheEncryptionModeOfTheirCall() throws {
        for mode: EncryptionMode in [.Force, .None] {
            let directory = try makeDirectory()
            /// stands for Crypt
            let storage = StorageStep(directory: directory, encrypt: { data, mode in mode == .None ? data : "sealed" + data })
            var m = Model()
            m.configuration.set(ConfigurationKey.OfflineEncryptionMode, value: mode.rawValue)
            m.builtModel = BuiltModel(uri: "https://collect.test/event", body: nil, chunks: ["{}"], mustBeSaved: true)
            _ = storage.processSendEvents(m: &m, p: nil)

            let file = try XCTUnwrap(try names(in: directory).first)
            let content = try String(contentsOf: directory.appendingPathComponent(file), encoding: .utf8)
            XCTAssertTrue(content.hasPrefix(mode == .None ? "{" : "sealed{"), content)
        }
    }

    func testUnknownStorageModeCountsAsNever() throws {
        for (mode, memoryOnly) in [("unknown", true), (OfflineStorageMode.Never.rawValue, true), (OfflineStorageMode.Required.rawValue, false)] {
            let storage = StorageStep(directory: try makeDirectory())
            var m = Model()
            m.configuration.set(ConfigurationKey.OfflineStorageMode, value: mode)
            m.configuration.set(ConfigurationKey.OfflineEncryptionMode, value: EncryptionMode.None.rawValue)
            m.builtModel = BuiltModel(uri: "https://collect.test/event", body: nil, chunks: ["{}"], mustBeSaved: false)
            XCTAssertTrue(storage.processSendEvents(m: &m, p: nil))
            XCTAssertEqual(m.storage.values.map(\.memoryOnly), [memoryOnly], mode)
        }
    }

    func testDeleteOfflineDataKeepsTheRemainingDays() throws {
        let directory = try makeDirectory()
        let storage = StorageStep(directory: directory)
        let recent = storage.makeFileName()
        for name in [storage.makeFileName(date: Date().addingTimeInterval(-2 * 86_400)), recent] {
            try Data("{}".utf8).write(to: directory.appendingPathComponent(name))
        }

        var m = Model()
        m.storageDaysRemaining = 1
        storage.processDeleteOfflineData(m: &m)
        XCTAssertEqual(try names(in: directory), [recent])

        m.storageDaysRemaining = nil
        storage.processDeleteOfflineData(m: &m)
        XCTAssertEqual(try names(in: directory), [])
    }

    func testFailedWriteLeavesNoTemporaryFile() throws {
        let directory = try makeDirectory()
        let storage = StorageStep()
        let name = storage.makeFileName()
        let file = directory.appendingPathComponent(name)
        /// a file can't be renamed over a directory
        try FileManager.default.createDirectory(at: file, withIntermediateDirectories: true)
        let model = BuiltModel(uri: "https://collect.test/event", body: "{}", chunks: nil, mustBeSaved: false)

        XCTAssertFalse(storage.restoreData(model, key: file.absoluteString, encryptionMode: .None))
        XCTAssertEqual(try names(in: directory), [name])
    }

    func testFileThatCanNeverBeReadIsDeleted() throws {
        let directory = try makeDirectory()
        /// stands for Crypt: "sealed-*" files are encrypted
        let storage = StorageStep(decrypt: { content in
            switch content {
            case "sealed-locked": return .keyUnavailable
            case "sealed-lost-key": return .undecryptable
            default: return .data(content)
            }
        })
        let files = (0..<5).map { _ in storage.makeFileName() }
        try Data("{\"uri\":\"https://collect.test/event\",\"body\":\"kept\"}".utf8).write(to: directory.appendingPathComponent(files[0]))
        try Data("sealed-locked".utf8).write(to: directory.appendingPathComponent(files[1]))
        try Data("sealed-lost-key".utf8).write(to: directory.appendingPathComponent(files[2]))
        try Data("{\"uri\":\"https://coll".utf8).write(to: directory.appendingPathComponent(files[3]))
        /// not UTF-8
        try Data([0xff, 0xfe]).write(to: directory.appendingPathComponent(files[4]))

        let stored = storage.readData(in: directory)

        XCTAssertEqual(stored.values.map(\.body), ["kept"])
        /// a file that can't be read now stays for a later read
        XCTAssertEqual(try names(in: directory), [files[0], files[1]])
    }

    func testRequestWrittenBackKeepsItsEncryptionAndFailureDate() throws {
        let directory = try makeDirectory()
        /// stands for Crypt
        let storage = StorageStep(
            encrypt: { data, mode in mode == .None ? data : "sealed" + data },
            decrypt: { .data($0.hasPrefix("sealed") ? String($0.dropFirst(6)) : $0) }
        )
        let (sealed, plain) = (directory.appendingPathComponent(storage.makeFileName()), directory.appendingPathComponent(storage.makeFileName()))
        try Data("sealed{\"uri\":\"https://collect.test/event\",\"body\":\"sealed\"}".utf8).write(to: sealed)
        try Data("{\"uri\":\"https://collect.test/event\",\"body\":\"plain\"}".utf8).write(to: plain)
        let failureDate = Date(timeIntervalSince1970: 1_797_408_832.5)

        /// sent by a call whose configuration turns encryption off
        for (key, model) in storage.readData(in: directory) {
            XCTAssertNil(model.failureDate)
            XCTAssertTrue(storage.restoreData(model, key: key, encryptionMode: .None, failureDate: failureDate))
        }

        XCTAssertTrue(try String(contentsOf: sealed, encoding: .utf8).hasPrefix("sealed{"))
        XCTAssertTrue(try String(contentsOf: plain, encoding: .utf8).hasPrefix("{"))
        /// read again after the app is launched again
        let read = StorageStep(decrypt: { .data($0.hasPrefix("sealed") ? String($0.dropFirst(6)) : $0) }).readData(in: directory)
        XCTAssertEqual(Set(read.values.map(\.body)), ["sealed", "plain"])
        XCTAssertEqual(read.values.map(\.failureDate), [failureDate, failureDate])
    }

    func testDeleteOfflineDataDeletesFilesThatCanNotBeReadNow() throws {
        let directory = try makeDirectory()
        let storage = StorageStep(decrypt: { _ in .keyUnavailable })
        let old = storage.makeFileName(date: Date().addingTimeInterval(-2 * 86_400))
        let recent = storage.makeFileName()
        try Data("sealed".utf8).write(to: directory.appendingPathComponent(old))
        try Data("sealed".utf8).write(to: directory.appendingPathComponent(recent))

        storage.deleteFiles(in: directory, expiredBefore: storage.expiryDate(remainingDays: 1))

        XCTAssertEqual(try names(in: directory), [recent])
    }

    func testDeleteOfflineDataDeletesLeftoverTemporaryFiles() throws {
        let directory = try makeDirectory()
        let storage = StorageStep()
        let old = storage.makeFileName(date: Date().addingTimeInterval(-2 * 86_400))
        let recent = storage.makeFileName()
        try Data("{\"uri\":\"https://collect.test/event\",\"body\":\"deleted\"}".utf8).write(to: directory.appendingPathComponent("." + old))
        try Data("{\"uri\":\"https://collect.test/event\",\"body\":\"kept\"}".utf8).write(to: directory.appendingPathComponent("." + recent))

        storage.deleteFiles(in: directory, expiredBefore: storage.expiryDate(remainingDays: 1))

        XCTAssertEqual(try names(in: directory), ["." + recent])
        /// the next read does not bring the deleted event back
        XCTAssertEqual(storage.readData(in: directory).values.map(\.body), ["kept"])
        XCTAssertEqual(try names(in: directory), [recent])
    }

    func testLeftoverTemporaryFileIsRecoveredOnceReadable() throws {
        let directory = try makeDirectory()
        let storage = StorageStep()
        let name = storage.makeFileName()
        let temporary = directory.appendingPathComponent("." + name)
        try Data("{\"uri\":\"https://collect.test/event\",\"body\":\"kept\"}".utf8).write(to: temporary)
        /// as before the first unlock
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: temporary.path)

        XCTAssertTrue(storage.readData(in: directory).isEmpty)
        XCTAssertEqual(try names(in: directory), ["." + name])

        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: temporary.path)
        XCTAssertEqual(storage.readData(in: directory).values.map(\.body), ["kept"])
        XCTAssertEqual(try names(in: directory), [name])
    }

    func testTemporaryFileOfAWriteInProgressIsLeftAlone() throws {
        let directory = try makeDirectory()
        let storage = StorageStep()
        XCTAssertTrue(storage.readData(in: directory).isEmpty)

        /// written after the first read: it is not a leftover, SendStep is about to rename it
        let name = "." + storage.makeFileName()
        try Data("{\"uri\":\"https://collect.test/event\",\"body\":\"kept\"}".utf8).write(to: directory.appendingPathComponent(name))
        XCTAssertTrue(storage.readData(in: directory).isEmpty)
        XCTAssertEqual(try names(in: directory), [name])
    }

    func testTemporaryFileOfARecoveredEventIsLeftAlone() throws {
        let directory = try makeDirectory()
        let storage = StorageStep()
        let name = storage.makeFileName()
        let (file, temporary) = (directory.appendingPathComponent(name), directory.appendingPathComponent("." + name))
        let content = Data("{\"uri\":\"https://collect.test/event\",\"body\":\"kept\"}".utf8)
        try content.write(to: temporary)
        XCTAssertEqual(storage.readData(in: directory).count, 1)

        /// SendStep sent it, without success, and is writing it back under the same name
        try FileManager.default.removeItem(at: file)
        try content.write(to: temporary)
        XCTAssertTrue(storage.readData(in: directory).isEmpty)
        XCTAssertEqual(try names(in: directory), ["." + name])
    }

    func testLeftoverTemporaryFileDoesNotReplaceTheFinalOne() throws {
        let directory = try makeDirectory()
        let storage = StorageStep()
        let name = storage.makeFileName()
        try Data("{\"uri\":\"https://collect.test/event\",\"body\":\"final\"}".utf8).write(to: directory.appendingPathComponent(name))
        try Data("{\"uri\":\"https://collect.test/event\",\"body\":\"leftover\"}".utf8).write(to: directory.appendingPathComponent("." + name))

        XCTAssertEqual(storage.readData(in: directory).values.map(\.body), ["final"])
        XCTAssertEqual(try names(in: directory), [name])
    }

    func testLeftoverTemporaryFilesAreRecovered() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("StorageStepTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let storage = StorageStep()
        let complete = storage.makeFileName()
        let incomplete = storage.makeFileName()
        /// the app was killed after writing the first temporary file, and while writing the second one
        try Data("{\"uri\":\"https://collect.test/event\",\"body\":\"kept\"}".utf8).write(to: directory.appendingPathComponent("." + complete))
        try Data("{\"uri\":\"https://collect.test/ev".utf8).write(to: directory.appendingPathComponent("." + incomplete))

        let stored = storage.readData(in: directory)

        XCTAssertEqual(stored.count, 1)
        XCTAssertEqual(stored.values.first?.body, "kept")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), [complete])
    }
}
