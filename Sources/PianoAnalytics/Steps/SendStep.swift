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
import Network

/// Sends stored requests over long lived URLSessions, one per host: one request at a time per host.
/// Events just tracked go first, one after the other. The backlog, i.e. events stored earlier or held back by a pause,
/// follows in storage order, spread out: each of its requests waits for `offlineSendInterval` after the previous one.
/// A request the server or the network keeps failing moves to the end of its host queue, which pauses for a while,
/// while the queues of other hosts go on. A request that keeps failing longer than `undeliveredEventLifetime` is deleted,
/// and so are those waiting for a host that accepts nothing for that long.
/// While the device is offline, every queue pauses.
///
/// The stored file of a request is deleted right before the request goes out, so that an app kill can't make it go out twice.
/// The request is sent again, and stored until then, only when it surely never went out or when the server answered 307, 308, 408, 421, 429 or 5xx.
/// A server may have processed the events before a 5xx: this is the only case that may duplicate them.
/// The events of the `never` storage mode, and those of the privacy modes that allow to store no visitor data, wait in memory only
/// and are dropped after the last attempt.
/// They do not wait for the end of a pause, as an app kill would lose them, unless the server asked to wait.
final class SendStep: Step {

    /// Timing parameters of the send queues
    struct Policy {
        var requestTimeout: TimeInterval = 30
        var resourceTimeout: TimeInterval = 120
        var maxAttempts = 3
        /// Minimum delay before the second attempt, doubled for each next one
        var retryDelay: TimeInterval = 1
        /// A longer delay (from Retry-After) pauses the host queue instead
        var maxRetryDelay: TimeInterval = 10
        /// Minimum pause of a host queue after the last failed attempt of a request, doubled until a request is delivered;
        /// also the pause of every queue while the device is offline
        var minPause: TimeInterval = 30
        var maxPause: TimeInterval = 600
        /// Longest pause asked by Retry-After, before the jitter
        var maxRetryAfter: TimeInterval = 3600
        /// A connection idle for longer may be dead without URLSession knowing it, e.g. dropped by a NAT or while the app was suspended,
        /// or about to be closed by the server, which many do after 5 s: a request sent at that moment is lost
        var maxIdleTime: TimeInterval = 4
        /// Random factor of retry delays and pauses, so that clients failed by the same outage do not come back in sync
        var jitter: ClosedRange<Double> = 1...1.5
    }

    enum Outcome: Equatable {
        /// Server accepted the events
        case delivered
        /// The events never went out, or the server asks to send them again with a 307, 308, 408, 421, 429 or 5xx
        case notDelivered(retryAfter: TimeInterval?)
        /// The device has no usable network: the request did not go out
        case offline
        /// Server rejected the events: it would reject them again
        case rejected
        /// The request started going out but got no answer: the server may have processed the events, never send them again
        case lost
    }

    private final class Request {
        let key: String
        let model: BuiltModel
        /// "host:port" of the request, which picks its queue
        let host: String
        let userAgent: String
        let encryptionMode: EncryptionMode
        /// Creation date of the events, from the file name
        let created: Date?
        /// First time the request was given up for now, kept in its file
        var failureDate: Date?
        var attempt = 0
        /// The stored file is deleted, the request lives in memory only
        var claimed = false
        /// Offline data was deleted: never send or store the request again
        var discarded = false
        /// The last attempt, while it is being sent
        weak var task: URLSessionTask?
        /// Stored by an earlier call, or held back by a pause: goes after the new events, offlineSendInterval after the previous one
        var backlog: Bool
        /// Held back until the end of a wait the server asked for
        var waitedForServer = false

        init(key: String, model: BuiltModel, created: Date?, backlog: Bool, userAgent: String, encryptionMode: EncryptionMode) {
            self.key = key
            self.model = model
            self.host = model.uri.flatMap { URLComponents(string: $0) }.map { "\($0.host ?? ""):\($0.port.map(String.init) ?? "")" } ?? ""
            self.userAgent = userAgent
            self.encryptionMode = encryptionMode
            self.created = created
            self.backlog = backlog
            self.failureDate = model.failureDate
        }
    }

    /// Requests to one host, accessed on sendStepWorkingQueue only
    private final class HostQueue {
        /// "host:port"
        let host: String
        /// Not shared with other hosts: over HTTP/2, URLSession uses one connection for hosts with the same address and certificate,
        /// and some servers refuse the requests to the other host with a 421
        var session: URLSession?
        /// The session was made by the SDK, so nothing else invalidates it
        var ownsSession = false
        /// A request went over a connection, so no URLProtocol of the app loads them
        var usesConnections = false
        /// The last request got no answer, or a 421: over HTTP/2, the next ones would use the same connection
        var needsNewSession = false
        var pending: [Request] = []
        /// A request is being sent, or waits for its next attempt
        var busy = false
        /// Requests kept failing: the queue waits before sending again, except the events that must not be stored.
        /// Nothing ends the pause early, so a new one only begins after the timer of the previous one fired
        var paused = false
        /// The server asked to wait until then: nothing is sent to it. Kept in user defaults, as it holds after a relaunch
        var retryDate: Date?
        /// A request used up its attempts since the host last accepted or rejected one: the events that must not be stored
        /// get only one attempt each, as others would pile up in memory meanwhile
        var failing = false
        /// Pause after the next failure, reset by a delivery
        var nextPause: TimeInterval
        /// End of the last request of the backlog
        var lastBacklogEnd: DispatchTime?
        /// The backlog waits for offlineSendInterval
        var spacing = false
        /// Start of the last request. Its end may be handled long after its connection was used, when the app was suspended meanwhile
        var lastRequestDate: Date?
        /// Requests lost since the host last answered
        var lostRequests = 0
        /// Date of a failure since the last delivery: the requests created before it have been waiting for the host at least since then.
        /// Kept in user defaults, as an app may never run for as long as undeliveredEventLifetime
        var failureDate: Date?

        init(host: String, nextPause: TimeInterval, failureDate: Date?, retryDate: Date?) {
            self.host = host
            self.nextPause = nextPause
            self.failureDate = failureDate
            self.retryDate = retryDate
        }
    }

    /// Tells what happened to a request, from the metrics URLSession delivers before the completion handler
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

        /// The request itself, and one more for each redirect
        private var loads: [URLSessionTaskTransactionMetrics] {
            lock.lock()
            defer { lock.unlock() }
            return metrics?.transactionMetrics.filter { $0.resourceFetchType == .networkLoad } ?? []
        }

        /// nil when the metrics do not tell, e.g. for a request loaded by a custom URLProtocol.
        /// A server that answers with a 307 or a 308 did not process the request: it asks to send it to another address.
        /// A request that fails at the very moment its connection opens may go out without a start date. A known networkProtocolName
        /// does not tell either: it is also set when the certificate of the server is refused, and those events must be kept
        var requestStarted: Bool? {
            let loads = self.loads
            return loads.isEmpty ? nil : loads.contains {
                $0.requestStartDate != nil && ![307, 308].contains(($0.response as? HTTPURLResponse)?.statusCode)
            }
        }

        /// The answer of the server. The completion handler does not get it when the body breaks off or never ends.
        /// A redirect is not an answer: its target gave none
        var response: HTTPURLResponse? {
            guard let response = loads.last?.response as? HTTPURLResponse, [2, 4, 5].contains(response.statusCode / 100) else {
                return nil
            }
            return response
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
    private final let userDefaults: UserDefaults
    private final let storage: StorageStep
    private final let networkCheck: (() -> Bool)?
    private final let sendStepWorkingQueue = DispatchQueue(label: "PianoSendStepWorkingQueue")

    /// - Parameter networkCheck: tells whether the app has a network its session may use, by default asks the system
    init(ec: PA.ExtendedConfiguration, policy: Policy = Policy(), userDefaults: UserDefaults = .standard, storage: StorageStep = .shared,
         networkCheck: (() -> Bool)? = nil) {
        extendedConfiguration = ec
        self.policy = policy
        self.userDefaults = userDefaults
        self.storage = storage
        self.networkCheck = networkCheck
    }

    deinit {
        pathMonitor?.cancel()
    }

    // MARK: Queue state, accessed on sendStepWorkingQueue only

    /// Of the sessions made by the SDK, once the app changed it
    final lazy var sessionConfiguration: URLSessionConfiguration = {
        let sessionConfig = URLSessionConfiguration.default
        sessionConfig.timeoutIntervalForRequest = policy.requestTimeout
        sessionConfig.timeoutIntervalForResource = policy.resourceTimeout
        extendedConfiguration.configureURLSession?(sessionConfig)
        return sessionConfig
    }()
    /// By "host:port"
    private final var queues: [String: HostQueue] = [:]
    /// The device is offline: every queue pauses until the next flush, or for a while
    private final var offline = false
    /// Identifies the current offline pause, so that the timer of an earlier one does not end it
    private final var offlineID = 0
    /// Minimum time between two requests of the backlog, from offlineSendInterval
    private final var interval: TimeInterval = 0
    /// No request may go out once the visitor opted out through PianoConsents, not even those that wait since before this was set
    private final var stopsAfterOptout = false
    /// Started by the first request. Updated on sendStepWorkingQueue; without a usable network until the first update
    private final var pathMonitor: NWPathMonitor?

    // MARK: Queued requests

    /// Also used by the caller of the step, which must not wait for sendStepWorkingQueue: code of the app runs there, e.g. its HTTP provider
    private final let queuedKeysLock = NSLock()
    /// Keys of the requests handed over and not completed yet
    private final var queuedKeys = Set<String>()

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

    /// - Parameter hasNetwork: the app has a network, and its session may use it
    /// - Parameter waitsForConnectivity: the session waits for a network instead of failing without one
    static func outcome(response: URLResponse?, error: Error?, requestStarted: Bool?, hasNetwork: Bool = false,
                        waitsForConnectivity: Bool = false) -> Outcome {
        if let response = response as? HTTPURLResponse {
            switch response.statusCode {
            case 307, 308, 408, 421, 429, 500...599:
                /// a 307 or a 308 is the last answer when URLSession did not follow it: without an address, or when the app refused
                return .notDelivered(retryAfter: retryAfter(response))
            case 200...399:
                return .delivered
            default:
                /// other 4xx: the request itself is wrong and fails the same way every time
                return .rejected
            }
        }

        let error = error as? URLError
        let code = error?.code
        let notSent: Bool
        if let requestStarted = requestStarted {
            notSent = !requestStarted
        } else {
            notSent = code.map { NotSentErrors.contains($0) } ?? false
        }
        guard notSent else {
            /// timeout, lost connection... after the request started going out: the server may have processed it
            return .lost
        }
        if error?.networkUnavailableReason != nil {
            /// the app has a network that its session must not use, e.g. a cellular one: no host can be reached
            return .offline
        }
        if let code = code, OfflineErrors.contains(code) {
            /// iOS also gives this error for a host it blocks as a tracker, while other hosts can be reached
            let hostBlocked = code == .notConnectedToInternet && hasNetwork
            return hostBlocked ? .notDelivered(retryAfter: nil) : .offline
        }
        if code == .timedOut && waitsForConnectivity && !hasNetwork {
            return .offline
        }
        return .notDelivered(retryAfter: nil)
    }

    /// The system reports a network even when the session must not use it
    /// - Parameter uses: the network uses this type of interface
    static func allowsNetwork(_ configuration: URLSessionConfiguration, uses: (NWInterface.InterfaceType) -> Bool, expensive: Bool,
                              constrained: Bool) -> Bool {
        return (configuration.allowsCellularAccess || !uses(.cellular) || uses(.wifi) || uses(.wiredEthernet))
            && (configuration.allowsExpensiveNetworkAccess || !expensive)
            && (configuration.allowsConstrainedNetworkAccess || !constrained)
    }

    /// Number of requests waiting or being sent, for tests
    var pendingCount: Int {
        return sendStepWorkingQueue.sync { queues.values.reduce(0) { $0 + $1.pending.count } }
    }

    /// Session of the last request to "host:port", for tests
    func currentSession(of host: String) -> URLSession? {
        return sendStepWorkingQueue.sync { queues[host]?.session }
    }

    /// The stored requests that are not in a queue yet. One sent since the storage was read is in no queue any more, but its file is gone
    final func notQueued(_ stored: [String: BuiltModel]) -> [String: BuiltModel] {
        queuedKeysLock.lock()
        let queued = queuedKeys
        queuedKeysLock.unlock()
        return stored.filter { key, _ in
            !queued.contains(key) && URL(string: key).map { FileManager.default.fileExists(atPath: $0.path) } ?? false
        }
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

    /// The session of the next request. An app that provides sessions is asked each time: it may have invalidated the last one,
    /// which nothing tells, and creating a request on an invalidated session raises an exception.
    /// URLSession.shared can't be renewed, so the SDK uses its own session with the same configuration instead. But only the shared one
    /// loads requests with the URLProtocol classes the app registered, e.g. to answer them in its tests: it is kept as long as they do.
    /// The system does not tell which ones are registered, so one registered after a request went over a connection is not used.
    /// The SDK uses its own session again, except when the open connection may be dead: a request sent over it would fail
    /// as if it had gone out, so it could not be sent again.
    /// Only a new session surely opens a new connection: URLSession.flush and reset keep using the open ones
    private final func session(for queue: HostQueue) -> URLSession {
        let oldSession = queue.session
        let appSession = extendedConfiguration.urlSession?()
        let session: URLSession
        if let appSession = appSession, appSession !== URLSession.shared || !queue.usesConnections {
            session = appSession
            queue.ownsSession = false
        } else if let oldSession = oldSession, queue.ownsSession, let lastDate = queue.lastRequestDate, !queue.needsNewSession,
                  (0...policy.maxIdleTime).contains(Date().timeIntervalSince(lastDate)) {
            /// a negative time means that the clock was set back: the idle time is unknown
            session = oldSession
        } else {
            session = URLSession(configuration: appSession?.configuration ?? sessionConfiguration)
            queue.ownsSession = true
        }
        queue.session = session
        /// an app may return the same session every time, or for several hosts: it must stay valid as long as it is used
        if let oldSession = oldSession, !queues.values.contains(where: { $0.session === oldSession }) {
            oldSession.finishTasksAndInvalidate()
        }
        return session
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

        /// without a collect domain, the request could never be delivered
        guard let url = urlComponents.url, let host = url.host, !host.isEmpty else {
            return nil
        }

        var urlRequest = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
        if request.userAgent != "" {
            urlRequest.setValue(request.userAgent, forHTTPHeaderField: "User-Agent")
        }
        urlRequest.httpMethod = "POST"
        urlRequest.httpBody = Data(body.utf8)

        extendedConfiguration.httpProvider?.headers.forEach { urlRequest.setValue($1, forHTTPHeaderField: $0) }
        return urlRequest
    }

    /// - Parameter new: keys of the requests stored by this call
    private final func enqueue(_ stored: [String: BuiltModel], new: Set<String>, conf: Configuration) {
        let userAgent = conf.get(ConfigurationKey.CustomUserAgent)
        let interval = Double(conf.get(ConfigurationKey.OfflineSendInterval).toInt()) / 1000
        let encryptionMode = EncryptionMode(rawValue: conf.get(ConfigurationKey.OfflineEncryptionMode)) ?? EncryptionMode.IfCompatible

        queuedKeysLock.lock()
        let added = stored.filter { queuedKeys.insert($0.key).inserted }
        queuedKeysLock.unlock()

        sendStepWorkingQueue.async {
            self.interval = max(interval, 0)
            /// a flush comes from a new event or from the app: the network may be back
            self.endOfflinePause()
            for (key, created) in self.storage.chronologicalOrder(Array(added.keys)) {
                guard let model = added[key] else {
                    continue
                }
                let request = Request(key: key, model: model, created: created, backlog: !new.contains(key),
                                      userAgent: userAgent, encryptionMode: encryptionMode)
                if model.memoryOnly {
                    /// its file must not stay while it waits
                    guard self.claim(key) else {
                        self.forget(key)
                        continue
                    }
                    request.claimed = true
                }
                self.queue(for: request.host).pending.append(request)
            }
            self.processAll()
        }
    }

    private final func queue(for host: String) -> HostQueue {
        if let queue = queues[host] {
            return queue
        }
        let queue = HostQueue(host: host, nextPause: policy.minPause,
                              failureDate: hostDates(.FailureDates)[host], retryDate: hostDates(.RetryDates)[host])
        queues[host] = queue
        if let retryDate = queue.retryDate {
            /// before the app was launched again, the server asked to wait until then.
            /// More than the longest wait means that the clock was set back
            let remaining = retryDate.timeIntervalSinceNow
            if remaining > 0 && remaining <= policy.maxRetryAfter * policy.jitter.upperBound {
                wait(queue, for: remaining)
            } else {
                setRetryDate(nil, of: queue)
            }
        }
        return queue
    }

    /// Dates kept across launches, by "host:port"
    private final func hostDates(_ key: SendKeys) -> [String: Date] {
        return userDefaults.dictionary(forKey: key.rawValue) as? [String: Date] ?? [:]
    }

    private final func setHostDate(_ date: Date?, _ key: SendKeys, of host: String) {
        var dates = hostDates(key)
        dates[host] = date
        if dates.isEmpty {
            userDefaults.removeObject(forKey: key.rawValue)
        } else {
            userDefaults.set(dates, forKey: key.rawValue)
        }
    }

    private final func setFailureDate(_ date: Date?, of queue: HostQueue) {
        guard queue.failureDate != date else {
            return
        }
        queue.failureDate = date
        setHostDate(date, .FailureDates, of: queue.host)
    }

    /// - Parameter stored: also holds after the app is launched again
    private final func setRetryDate(_ date: Date?, of queue: HostQueue, stored: Bool = true) {
        queue.retryDate = date
        if stored {
            setHostDate(date, .RetryDates, of: queue.host)
        }
    }

    private final func processAll() {
        queues.values.forEach { processNext($0) }
    }

    private final func processNext(_ queue: HostQueue) {
        guard !queue.busy, let request = nextRequest(in: queue) else {
            return
        }
        if request.backlog && !request.discarded, let earliest = queue.lastBacklogEnd.map({ $0 + interval }), earliest > .now() {
            /// the queue is not busy meanwhile, so that an event just tracked goes out at once
            if !queue.spacing {
                queue.spacing = true
                sendStepWorkingQueue.asyncAfter(deadline: earliest) {
                    queue.spacing = false
                    self.processNext(queue)
                }
            }
            return
        }
        queue.busy = true
        /// calls would nest otherwise, as a request may complete without going out
        sendStepWorkingQueue.async {
            self.send(request, in: queue)
        }
    }

    private final func nextRequest(in queue: HostQueue) -> Request? {
        /// a discarded request completes without going out, so it does not wait for a pause to end
        if let discarded = queue.pending.first(where: { $0.discarded }) {
            return discarded
        }
        if queue.retryDate != nil {
            return nil
        }
        let ready = queue.paused || offline ? queue.pending.filter { $0.model.memoryOnly } : queue.pending
        return ready.first { !$0.backlog } ?? ready.first
    }

    private final func send(_ request: Request, in queue: HostQueue) {
        guard !request.discarded else {
            complete(request, in: queue)
            return
        }
        /// both calls run code of the app, which may take long: the file must still be there if the app is killed meanwhile
        guard var urlRequest = makeURLRequest(request),
              /// PianoConsents does not tell the SDK about an opt-out, and the request may have waited for long
              !(stopsAfterOptout && PrivacyStep.consentsMode() == PA.Privacy.Mode.OptOut.Name) else {
            /// it can never be sent, or must not be any more
            _ = request.claimed || claim(request.key)
            complete(request, in: queue)
            return
        }
        let session = self.session(for: queue)
        let configuration = session.configuration
        /// an explicit request timeout overrides the session one, so take it from the session
        urlRequest.timeoutInterval = configuration.timeoutIntervalForRequest
        if !request.claimed {
            /// the file is already gone when another flush sent it or offline data was deleted
            guard claim(request.key) else {
                complete(request, in: queue)
                return
            }
            request.claimed = true
        }

        startPathMonitor()
        queue.lastRequestDate = Date()
        request.attempt += 1
        let observer = MetricsObserver(sessionDelegate: session.delegate)
        let task = session.dataTask(with: urlRequest) { _, response, error in
            self.sendStepWorkingQueue.async {
                /// also after a request that was cancelled, or whose answer broke off: its connection may be dead
                let statusCode = (response as? HTTPURLResponse)?.statusCode
                queue.needsNewSession = statusCode == nil || statusCode == 421
                let requestStarted = observer.requestStarted
                if requestStarted != nil {
                    queue.usesConnections = true
                }
                let response = response ?? observer.response
                if response != nil {
                    queue.lostRequests = 0
                }
                let outcome = SendStep.outcome(response: response, error: error, requestStarted: requestStarted,
                                               hasNetwork: self.hasNetwork(for: configuration),
                                               waitsForConnectivity: configuration.waitsForConnectivity)
                self.handle(outcome, of: request, in: queue)
            }
        }
        task.delegate = observer
        request.task = task
        task.resume()
    }

    private final func startPathMonitor() {
        guard networkCheck == nil && pathMonitor == nil else {
            return
        }
        let monitor = NWPathMonitor()
        monitor.start(queue: sendStepWorkingQueue)
        pathMonitor = monitor
    }

    /// Always false on an Apple Watch, but not on its simulator: NWPathMonitor reports no network to most apps there (see TN3135 of Apple).
    /// So a host that blocks or never answers a session with waitsForConnectivity looks like an offline device: the events are kept
    private final func hasNetwork(for configuration: URLSessionConfiguration) -> Bool {
        if let networkCheck = networkCheck {
            return networkCheck()
        }
        guard let path = pathMonitor?.currentPath, path.status == .satisfied else {
            return false
        }
        return SendStep.allowsNetwork(configuration, uses: path.usesInterfaceType, expensive: path.isExpensive, constrained: path.isConstrained)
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

    private final func handle(_ outcome: Outcome, of request: Request, in queue: HostQueue) {
        if request.backlog {
            queue.lastBacklogEnd = .now()
        }
        guard !request.discarded else {
            complete(request, in: queue)
            return
        }
        switch outcome {
        case .delivered:
            queue.nextPause = policy.minPause
            queue.failing = false
            setFailureDate(nil, of: queue)
            complete(request, in: queue)
        case .rejected:
            queue.failing = false
            complete(request, in: queue)
        case .lost:
            queue.lostRequests += 1
            remove(request, from: queue)
            /// one connection may die at any time, but when a new one loses a request too,
            /// going on would lose the requests that wait one after the other
            if queue.lostRequests > 1 {
                queue.failing = true
                deleteOutdatedRequests(in: queue)
                pause(queue, retryAfter: nil)
            }
            complete(request, in: queue)
        case .notDelivered(let retryAfter):
            retry(request, in: queue, after: retryAfter ?? 0) {
                self.deleteOutdatedRequests(in: queue, failed: request)
                if queue.pending.contains(where: { $0 === request }) {
                    /// the requests behind it go first after the pause
                    queue.pending.removeAll { $0 === request }
                    queue.pending.append(request)
                    self.keepForLater(request)
                }
                self.pause(queue, retryAfter: retryAfter, leavesNoTrace: request.model.leavesNoTrace)
            }
        case .offline:
            retry(request, in: queue, after: 0) {
                self.keepForLater(request)
                self.pauseWhileOffline()
            }
        }
    }

    /// Sends the request again soon, keeping it in storage while it waits, or gives up for now after the last attempt
    private final func retry(_ request: Request, in queue: HostQueue, after minimum: TimeInterval, orGiveUp giveUp: () -> Void) {
        let delay = max(policy.retryDelay * pow(2, Double(request.attempt - 1)), minimum)
        let lastAttempt = request.attempt >= policy.maxAttempts || (request.model.memoryOnly && queue.failing)
        if !lastAttempt && delay <= policy.maxRetryDelay {
            restore(request)
            sendStepWorkingQueue.asyncAfter(deadline: .now() + max(jittered(delay), request.backlog ? interval : 0)) {
                self.send(request, in: queue)
            }
        } else {
            queue.busy = false
            if lastAttempt {
                queue.failing = true
                if request.model.memoryOnly {
                    remove(request, from: queue)
                }
            }
            giveUp()
            processNext(queue)
        }
    }

    private final func jittered(_ delay: TimeInterval) -> TimeInterval {
        return delay * Double.random(in: policy.jitter)
    }

    /// Sending to the host failed. A request is deleted when it already failed at least undeliveredEventLifetime ago.
    /// When the host accepted nothing since a failure that old, so are all the requests waiting since then,
    /// so that a host that never answers does not make the storage grow forever.
    /// The age of a request does not count: after a long time offline the whole backlog is old, but sending it was not tried yet
    private final func deleteOutdatedRequests(in queue: HostQueue, failed request: Request? = nil) {
        guard let lifetime = extendedConfiguration.undeliveredEventLifetime else {
            return
        }
        let now = Date()
        /// a failure ahead of now means that the clock was set back: start again from now
        if let request = request {
            if let failureDate = request.failureDate, failureDate <= now {
                if now.timeIntervalSince(failureDate) >= lifetime {
                    remove(request, from: queue)
                }
            } else {
                request.failureDate = now
            }
        }
        if let failureDate = queue.failureDate, failureDate <= now {
            guard now.timeIntervalSince(failureDate) >= lifetime else {
                return
            }
            queue.pending.removeAll { request in
                /// a file name without a date is never outdated
                guard let created = request.created, created <= failureDate else {
                    return false
                }
                /// the file of a request that is not being sent is still stored
                if !request.claimed {
                    _ = claim(request.key)
                }
                forget(request.key)
                return true
            }
        }
        /// the requests left were created after the previous failure: they have been waiting at least since this one.
        /// Those kept in memory only are dropped long before they are outdated
        setFailureDate(queue.pending.contains { !$0.model.memoryOnly } ? now : nil, of: queue)
    }

    /// Writes the request back under its original name, so it survives an app kill and keeps its place
    private final func restore(_ request: Request) {
        guard !request.model.memoryOnly else {
            return
        }
        if storage.restoreData(request.model, key: request.key, encryptionMode: request.encryptionMode, failureDate: request.failureDate) {
            request.claimed = false
        }
    }

    /// Stores a request until the end of a pause. When its events must not be stored, it waits in memory with the attempts it has left
    private final func keepForLater(_ request: Request) {
        if !request.model.memoryOnly {
            request.attempt = 0
            restore(request)
        }
    }

    /// - Parameter leavesNoTrace: the events that failed must leave nothing on the device
    private final func pause(_ queue: HostQueue, retryAfter: TimeInterval?, leavesNoTrace: Bool = false) {
        /// jittered after the cap, so that clients told to wait longer do not all come back at the cap
        let asked = jittered(min(retryAfter ?? 0, policy.maxRetryAfter))
        if asked > 0 {
            /// the events that must not be stored wait only once: they would pile up in memory while the server keeps asking
            queue.pending.filter { $0.model.memoryOnly && $0.waitedForServer }.forEach { remove($0, from: queue) }
            /// also holds after the app is launched again, unlike the pause the SDK chose, which may be longer
            setRetryDate(Date().addingTimeInterval(asked), of: queue, stored: !leavesNoTrace)
            wait(queue, for: asked)
        }
        /// an event that must not be stored may fail during a pause: it does not make it longer
        guard !queue.paused else {
            return
        }
        queue.paused = true
        let duration = jittered(queue.nextPause)
        queue.nextPause = min(queue.nextPause * 2, policy.maxPause)
        runOnce(after: duration) {
            queue.paused = false
            self.addHeldBackRequestsToBacklog(of: queue)
            self.processNext(queue)
        }
    }

    /// Ends the wait the server asked for after the duration
    private final func wait(_ queue: HostQueue, for duration: TimeInterval) {
        runOnce(after: duration) {
            self.setRetryDate(nil, of: queue)
            /// unlike a pause, it held back every request
            queue.pending.forEach {
                $0.backlog = true
                $0.waitedForServer = true
            }
            self.processNext(queue)
        }
    }

    /// The requests that waited for the end of a pause go out spread out. The events that must not be stored did not wait for it
    private final func addHeldBackRequestsToBacklog(of queue: HostQueue) {
        for request in queue.pending where !request.model.memoryOnly {
            request.backlog = true
        }
    }

    private final func pauseWhileOffline() {
        guard !offline else {
            return
        }
        offline = true
        offlineID += 1
        let id = offlineID
        runOnce(after: jittered(policy.minPause)) {
            if self.offline && self.offlineID == id {
                self.endOfflinePause()
                self.processAll()
            }
        }
    }

    private final func endOfflinePause() {
        guard offline else {
            return
        }
        offline = false
        queues.values.forEach { addHeldBackRequestsToBacklog(of: $0) }
    }

    /// Runs the block once the delay is over on either clock: DispatchTime stops while the device sleeps, and the wall clock may be set back
    private final func runOnce(after delay: TimeInterval, _ block: @escaping () -> Void) {
        var done = false
        let run = {
            if !done {
                done = true
                block()
            }
        }
        sendStepWorkingQueue.asyncAfter(wallDeadline: .now() + delay, execute: run)
        sendStepWorkingQueue.asyncAfter(deadline: .now() + delay, execute: run)
    }

    private final func forget(_ key: String) {
        queuedKeysLock.lock()
        queuedKeys.remove(key)
        queuedKeysLock.unlock()
    }

    private final func remove(_ request: Request, from queue: HostQueue) {
        queue.pending.removeAll { $0 === request }
        forget(request.key)
        if queue.pending.isEmpty {
            setFailureDate(nil, of: queue)
        }
    }

    private final func complete(_ request: Request, in queue: HostQueue) {
        remove(request, from: queue)
        queue.busy = false
        processNext(queue)
    }

    /// PrivacyStep runs first and tells it for each call
    private final func updateStopsAfterOptout(_ m: Model) {
        let stopsAfterOptout = m.stopsAfterOptout
        sendStepWorkingQueue.async {
            self.stopsAfterOptout = stopsAfterOptout
        }
    }

    // MARK: Step Implementation

    func processSetConfig(m: inout Model) {
        updateStopsAfterOptout(m)
        if m.deletesOfflineData {
            /// only the queued events: the app may initialize PianoConsents after it set the configuration,
            /// and the stored events of a visitor who accepted there must stay
            processDeleteOfflineData(m: &m)
        }
    }

    func processUpdatePrivacyContext(m: inout Model) {
        updateStopsAfterOptout(m)
    }

    func processSendOfflineData(m: inout Model, p: PianoAnalyticsWorkProtocol?) -> Bool {
        updateStopsAfterOptout(m)
        enqueue(m.storage, new: m.newStorageKeys, conf: m.configuration)
        return true
    }

    func processSendEvents(m: inout Model, p: PianoAnalyticsWorkProtocol?) -> Bool {
        return processSendOfflineData(m: &m, p: p)
    }

    /// Runs after StorageStep deleted the offline files: drops the queued requests of deleted files
    func processDeleteOfflineData(m: inout Model) {
        let storage = self.storage
        let limit = storage.expiryDate(remainingDays: m.storageDaysRemaining)
        sendStepWorkingQueue.async {
            for queue in self.queues.values {
                for request in queue.pending where storage.isExpired(request.key, limit: limit) {
                    request.discarded = true
                    /// it may still be connecting, and would go out much later
                    request.task?.cancel()
                    /// the file was written back after StorageStep deleted the offline files
                    if !request.claimed, let url = URL(string: request.key) {
                        try? FileManager.default.removeItem(at: url)
                    }
                }
            }
            /// discarded requests that wait for a pause to end complete now
            self.processAll()
        }
    }
}
