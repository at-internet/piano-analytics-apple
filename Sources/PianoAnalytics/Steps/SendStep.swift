//
//  SendStep.swift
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

import Foundation

/// Sends stored requests one at a time, in storage order, over a single long lived URLSession.
/// The next request waits at least `offlineSendInterval` after the end of the previous one.
/// A request the server or the network keeps failing moves to the end of the queue,
/// and the requests to its host wait for a while, without holding back the requests to other hosts.
///
/// A request is sent at most once: its stored file is deleted right before the request goes out.
/// It is sent again only when the server surely did not process it, and it stays in storage until then.
final class SendStep: Step {

    /// Timing parameters of the send queue
    struct Policy {
        var requestTimeout: TimeInterval = 30
        var resourceTimeout: TimeInterval = 120
        var maxAttempts = 3
        /// Minimum delay before the second attempt, doubled for each next one
        var retryDelay: TimeInterval = 1
        /// A longer delay (from Retry-After) pauses the host instead
        var maxRetryDelay: TimeInterval = 10
        /// Minimum pause of a host after the last failed attempt of a request, doubled until a request to it is delivered;
        /// also the pause of the queue while the device is offline
        var minPause: TimeInterval = 30
        var maxPause: TimeInterval = 600
        var maxRetryAfter: TimeInterval = 3600
    }

    enum Outcome: Equatable {
        /// Server accepted the events
        case delivered
        /// Server did not process the events, or never got them: safe to send them again
        case notDelivered(retryAfter: TimeInterval?)
        /// The device has no usable network: the request did not go out
        case offline
        /// Server rejected the events, or may have processed them: never send them again
        case dropped
    }

    private final class Request {
        let key: String
        let model: BuiltModel
        let host: String
        let userAgent: String
        let encryptionMode: EncryptionMode
        var attempt = 0
        /// The stored file is deleted, the request lives in memory only
        var claimed = false
        /// Offline data was deleted: never send or store the request again
        var discarded = false

        init(key: String, model: BuiltModel, userAgent: String, encryptionMode: EncryptionMode) {
            self.key = key
            self.model = model
            self.host = model.uri.flatMap { URLComponents(string: $0) }.map { "\($0.host ?? ""):\($0.port.map(String.init) ?? "")" } ?? ""
            self.userAgent = userAgent
            self.encryptionMode = encryptionMode
        }
    }

    /// Requests to a host the server or the network keeps failing wait until then
    private struct HostPause {
        let until: DispatchTime
        /// Pause after the next failure
        let next: TimeInterval
    }

    /// Tells whether a request started going out, from the metrics URLSession delivers before the completion handler
    private final class MetricsObserver: NSObject, URLSessionTaskDelegate {
        private let lock = NSLock()
        private var metrics: URLSessionTaskMetrics?
        /// The delegate of an app session may expect the metrics of every task
        private weak var sessionDelegate: URLSessionTaskDelegate?

        init(sessionDelegate: URLSessionDelegate?) {
            self.sessionDelegate = sessionDelegate as? URLSessionTaskDelegate
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics) {
            lock.lock()
            self.metrics = metrics
            lock.unlock()
            sessionDelegate?.urlSession?(session, task: task, didFinishCollecting: metrics)
        }

        /// nil when the metrics do not tell, e.g. for a request loaded by a custom URLProtocol
        var requestStarted: Bool? {
            lock.lock()
            defer { lock.unlock() }
            let loads = metrics?.transactionMetrics.filter { $0.resourceFetchType == .networkLoad } ?? []
            return loads.isEmpty ? nil : loads.contains { $0.requestStartDate != nil }
        }
    }

    // MARK: Constructors

    private static var _instance: SendStep?
    static let shared: (PA.ExtendedConfiguration) -> SendStep = { ec in
        if _instance == nil {
            _instance = SendStep(ec: ec)
        }
        return _instance ?? SendStep(ec: ec)
    }

    private final let extendedConfiguration: PA.ExtendedConfiguration
    private final let policy: Policy
    private final let sendStepWorkingQueue = DispatchQueue(label: "PianoSendStepWorkingQueue")

    init(ec: PA.ExtendedConfiguration, policy: Policy = Policy()) {
        extendedConfiguration = ec
        self.policy = policy
    }

    // MARK: Queue state, accessed on sendStepWorkingQueue only

    /// Shared by all requests so connections are reused; never invalidated, as it may belong to the app
    private final lazy var session: URLSession = makeSession()
    private final var pending: [Request] = []
    private final var queuedKeys = Set<String>()
    private final var busy = false
    /// Paused hosts, by "host:port"; a host stays until a request to it is delivered, so that its pause keeps growing
    private final var hostPauses: [String: HostPause] = [:]
    /// Identifies the latest wake-up timer, set when every pending request waits for its host
    private final var wakeID = 0
    /// The device is offline: the queue pauses until the next flush, or for a while
    private final var offline = false
    /// Identifies the current offline pause, so that the timer of an earlier one does not end it
    private final var offlineID = 0
    /// Minimum idle time between two requests, from offlineSendInterval
    private final var interval: TimeInterval = 0
    /// End of the last request that went out
    private final var lastRequestEnd: DispatchTime?

    // MARK: Constants

    /// Errors raised before the request goes out; used when the metrics do not tell
    private static let NotSentErrors: Set<URLError.Code> = [
        .notConnectedToInternet,
        .internationalRoamingOff,
        .callIsActive,
        .dataNotAllowed,
        .cannotFindHost,
        .dnsLookupFailed,
        .cannotConnectToHost
    ]

    /// Errors meaning the device has no usable network
    private static let OfflineErrors: Set<URLError.Code> = [
        .notConnectedToInternet,
        .internationalRoamingOff,
        .callIsActive,
        .dataNotAllowed
    ]

    // MARK: Package methods

    static func outcome(response: URLResponse?, error: Error?, requestStarted: Bool?) -> Outcome {
        if let response = response as? HTTPURLResponse {
            switch response.statusCode {
            case 200...399:
                return .delivered
            case 408, 429, 500...599:
                return .notDelivered(retryAfter: retryAfter(response))
            default:
                /// other 4xx: the request itself is wrong and fails the same way every time
                return .dropped
            }
        }

        let code = (error as? URLError)?.code
        let notSent: Bool
        if let requestStarted = requestStarted {
            notSent = !requestStarted
        } else {
            notSent = code.map { NotSentErrors.contains($0) } ?? false
        }
        guard notSent else {
            /// timeout, lost connection... after the request started going out: the server may have processed it
            return .dropped
        }
        if let code = code, OfflineErrors.contains(code) {
            return .offline
        }
        return .notDelivered(retryAfter: nil)
    }

    /// Number of requests waiting or being sent, for tests
    var pendingCount: Int {
        return sendStepWorkingQueue.sync { pending.count }
    }

    // MARK: Private methods

    private static func retryAfter(_ response: HTTPURLResponse) -> TimeInterval? {
        guard let value = response.value(forHTTPHeaderField: "Retry-After")?.trimmingCharacters(in: .whitespaces) else {
            return nil
        }
        if let seconds = Int(value) {
            return TimeInterval(max(seconds, 0))
        }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "GMT")
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        return formatter.date(from: value).map { max($0.timeIntervalSinceNow, 0) }
    }

    private final func makeSession() -> URLSession {
        if let urlSession = extendedConfiguration.urlSession {
            return urlSession()
        }
        let sessionConfig = URLSessionConfiguration.default
        sessionConfig.timeoutIntervalForRequest = policy.requestTimeout
        sessionConfig.timeoutIntervalForResource = policy.resourceTimeout
        extendedConfiguration.configureURLSession?(sessionConfig)
        return URLSession(configuration: sessionConfig)
    }

    private final func makeURLRequest(_ request: Request) -> URLRequest? {
        guard let uri = request.model.uri,
              let body = request.model.body,
              var urlComponents = URLComponents(string: uri) else {
            return nil
        }

        if let query = extendedConfiguration.httpProvider?.query {
            urlComponents.queryItems = (urlComponents.queryItems ?? []) + query.map { URLQueryItem(name: $0, value: $1) }
        }

        guard let url = urlComponents.url else {
            return nil
        }

        /// an explicit request timeout overrides the session one, so take it from the session
        var urlRequest = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: session.configuration.timeoutIntervalForRequest)
        if request.userAgent != "" {
            urlRequest.setValue(request.userAgent, forHTTPHeaderField: "User-Agent")
        }
        urlRequest.httpMethod = "POST"
        urlRequest.httpBody = Data(body.utf8)

        extendedConfiguration.httpProvider?.headers.forEach { urlRequest.setValue($1, forHTTPHeaderField: $0) }
        return urlRequest
    }

    private final func enqueue(_ stored: [String: BuiltModel], conf: Configuration) {
        let userAgent = conf.get(ConfigurationKey.CustomUserAgent)
        let interval = Double(conf.get(ConfigurationKey.OfflineSendInterval).toInt()) / 1000
        let encryptionMode = EncryptionMode(rawValue: conf.get(ConfigurationKey.OfflineEncryptionMode)) ?? EncryptionMode.IfCompatible

        sendStepWorkingQueue.async {
            self.interval = max(interval, 0)
            let added = stored.filter { !self.queuedKeys.contains($0.key) }
            for key in StorageStep.shared.chronologicalOrder(Array(added.keys)) {
                guard let model = added[key] else {
                    continue
                }
                self.queuedKeys.insert(key)
                self.pending.append(Request(key: key, model: model, userAgent: userAgent, encryptionMode: encryptionMode))
            }
            /// a flush comes from a new event or from the app: the network may be back
            if self.offline {
                self.endOfflinePause()
            } else {
                self.processNext()
            }
        }
    }

    private final func processNext() {
        guard !busy, !offline else {
            return
        }
        let now = DispatchTime.now()
        /// a discarded request completes without going out, so its host does not matter
        guard let request = pending.first(where: { $0.discarded || (hostPauses[$0.host]?.until ?? now) <= now }) else {
            wakeWhenAHostIsReady()
            return
        }
        busy = true
        /// a deadline in the past runs at once
        sendStepWorkingQueue.asyncAfter(deadline: lastRequestEnd.map { $0 + interval } ?? .now()) {
            self.send(request)
        }
    }

    /// Every pending request waits for its host: look again when the first pause ends
    private final func wakeWhenAHostIsReady() {
        guard let until = pending.compactMap({ hostPauses[$0.host]?.until }).min() else {
            return
        }
        wakeID += 1
        let id = wakeID
        sendStepWorkingQueue.asyncAfter(deadline: until) {
            if self.wakeID == id {
                self.processNext()
            }
        }
    }

    private final func send(_ request: Request) {
        guard !request.discarded else {
            complete(request)
            return
        }
        if !request.claimed {
            /// the file is already gone when another flush sent it or offline data was deleted
            guard claim(request.key) else {
                complete(request)
                return
            }
            request.claimed = true
        }
        guard let urlRequest = makeURLRequest(request) else {
            complete(request)
            return
        }

        request.attempt += 1
        let observer = MetricsObserver(sessionDelegate: session.delegate)
        let task = session.dataTask(with: urlRequest) { _, response, error in
            let outcome = SendStep.outcome(response: response, error: error, requestStarted: observer.requestStarted)
            self.sendStepWorkingQueue.async {
                self.handle(outcome, of: request)
            }
        }
        task.delegate = observer
        task.resume()
    }

    private final func claim(_ key: String) -> Bool {
        guard let url = URL(string: key) else {
            return false
        }
        do {
            try FileManager.default.removeItem(at: url)
            return true
        } catch {
            return false
        }
    }

    private final func handle(_ outcome: Outcome, of request: Request) {
        lastRequestEnd = .now()
        guard !request.discarded else {
            complete(request)
            return
        }
        switch outcome {
        case .delivered:
            hostPauses[request.host] = nil
            complete(request)
        case .dropped:
            complete(request)
        case .notDelivered(let retryAfter):
            retry(request, after: retryAfter ?? 0) {
                /// the request must not hold back the ones behind it, nor the requests to other hosts
                self.moveToEnd(request)
                self.pause(request.host, atLeast: retryAfter ?? 0)
                self.busy = false
                self.processNext()
            }
        case .offline:
            retry(request, after: 0) {
                self.pauseWhileOffline()
            }
        }
    }

    /// Keeps the request in storage while it waits, then sends it again soon, or gives up for now after the last attempt
    private final func retry(_ request: Request, after minimum: TimeInterval, orPause pause: () -> Void) {
        restore(request)
        let delay = max(policy.retryDelay * pow(2, Double(request.attempt - 1)), minimum)
        if request.attempt < policy.maxAttempts && delay <= policy.maxRetryDelay {
            sendStepWorkingQueue.asyncAfter(deadline: .now() + max(jittered(delay), interval)) {
                self.send(request)
            }
        } else {
            request.attempt = 0
            pause()
        }
    }

    private final func moveToEnd(_ request: Request) {
        pending.removeAll { $0 === request }
        pending.append(request)
    }

    /// Up to 50% longer, so that clients failed by the same outage do not come back in sync
    private final func jittered(_ delay: TimeInterval) -> TimeInterval {
        return delay * Double.random(in: 1...1.5)
    }

    /// Writes the request back under its original name, so it survives an app kill and keeps its place
    private final func restore(_ request: Request) {
        if StorageStep.shared.restoreData(request.model, key: request.key, encryptionMode: request.encryptionMode) {
            request.claimed = false
        }
    }

    private final func pause(_ host: String, atLeast minimum: TimeInterval) {
        let pause = hostPauses[host]?.next ?? policy.minPause
        let duration = min(jittered(max(pause, minimum)), policy.maxRetryAfter)
        hostPauses[host] = HostPause(until: .now() + duration, next: min(pause * 2, policy.maxPause))
    }

    private final func pauseWhileOffline() {
        offline = true
        busy = false
        offlineID += 1
        let id = offlineID
        sendStepWorkingQueue.asyncAfter(deadline: .now() + policy.minPause) {
            if self.offline && self.offlineID == id {
                self.endOfflinePause()
            }
        }
    }

    private final func endOfflinePause() {
        offline = false
        processNext()
    }

    private final func complete(_ request: Request) {
        pending.removeAll { $0 === request }
        queuedKeys.remove(request.key)
        busy = false
        processNext()
    }

    // MARK: Step Implementation

    func processSendOfflineData(m: inout Model, p: PianoAnalyticsWorkProtocol?) -> Bool {
        enqueue(m.storage, conf: m.configuration)
        return true
    }

    func processSendEvents(m: inout Model, p: PianoAnalyticsWorkProtocol?) -> Bool {
        return processSendOfflineData(m: &m, p: p)
    }

    /// Runs after StorageStep deleted the offline files: drops the queued requests of deleted files
    func processDeleteOfflineData(m: inout Model) {
        let storage = StorageStep.shared
        let limit = storage.expiryDate(remainingDays: m.storageDaysRemaining)
        sendStepWorkingQueue.async {
            for request in self.pending where storage.isExpired(request.key, limit: limit) {
                request.discarded = true
                /// the file was written back after StorageStep deleted the offline files
                if !request.claimed, let url = URL(string: request.key) {
                    try? FileManager.default.removeItem(at: url)
                }
            }
            /// discarded requests waiting for their host complete now
            self.processNext()
        }
    }
}
