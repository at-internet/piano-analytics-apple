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
///
/// A request is sent at most once: its stored file is deleted right before the request goes out.
/// It is retried, or written back to storage, only when the server surely did not get it.
final class SendStep: Step {

    /// Timing parameters of the send queue
    struct Policy {
        var requestTimeout: TimeInterval = 30
        var resourceTimeout: TimeInterval = 60
        var maxAttempts = 3
        /// Minimum delay before the second attempt, doubled for each next one
        var retryDelay: TimeInterval = 1
        /// A longer delay (from Retry-After) pauses the queue instead
        var maxRetryDelay: TimeInterval = 10
        /// Minimum pause of the queue after the last failed attempt, doubled after each failed pause
        var minPause: TimeInterval = 30
        var maxPause: TimeInterval = 600
        var maxRetryAfter: TimeInterval = 3600
    }

    enum Outcome: Equatable {
        /// Server accepted the events
        case delivered
        /// Server surely did not get the events: safe to send them again
        case notDelivered(retryAfter: TimeInterval?)
        /// Server rejected the events, or may have received them: never send them again
        case dropped
    }

    private final class Request {
        let key: String
        let model: BuiltModel
        let userAgent: String
        let encryptionMode: EncryptionMode
        var attempt = 0
        /// The stored file is deleted, the request lives in memory only
        var claimed = false

        init(key: String, model: BuiltModel, userAgent: String, encryptionMode: EncryptionMode) {
            self.key = key
            self.model = model
            self.userAgent = userAgent
            self.encryptionMode = encryptionMode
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
        nextPause = policy.minPause
    }

    // MARK: Queue state, accessed on sendStepWorkingQueue only

    /// Shared by all requests so connections are reused; never invalidated, as it may belong to the app
    private final lazy var session: URLSession = makeSession()
    private final var pending: [Request] = []
    private final var queuedKeys = Set<String>()
    private final var busy = false
    private final var paused = false
    private final var nextPause: TimeInterval
    /// Minimum idle time between two requests, from offlineSendInterval
    private final var interval: TimeInterval = 0
    /// End of the last request that went out
    private final var lastRequestEnd: DispatchTime?

    // MARK: Constants

    /// Errors raised before the request reaches the server
    private static let NotDeliveredErrors: Set<URLError.Code> = [
        .notConnectedToInternet,
        .cannotFindHost,
        .dnsLookupFailed,
        .cannotConnectToHost,
        .secureConnectionFailed,
        .serverCertificateUntrusted,
        .serverCertificateHasBadDate,
        .serverCertificateNotYetValid,
        .serverCertificateHasUnknownRoot,
        .internationalRoamingOff,
        .callIsActive,
        .dataNotAllowed
    ]

    // MARK: Package methods

    static func outcome(response: URLResponse?, error: Error?) -> Outcome {
        if let response = response as? HTTPURLResponse {
            switch response.statusCode {
            case 200...399:
                return .delivered
            case 408, 429, 503:
                return .notDelivered(retryAfter: retryAfter(response))
            default:
                /// other 4xx fail the same way every time; after other 5xx the events may have been processed
                return .dropped
            }
        }
        if let code = (error as? URLError)?.code, NotDeliveredErrors.contains(code) {
            return .notDelivered(retryAfter: nil)
        }
        /// timeout, lost connection...: the server may have received the events
        return .dropped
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
            /// file names start with their creation date, so sorting keys keeps the chronological order
            for (key, model) in stored.sorted(by: { $0.key < $1.key }) where !self.queuedKeys.contains(key) {
                self.queuedKeys.insert(key)
                self.pending.append(Request(key: key, model: model, userAgent: userAgent, encryptionMode: encryptionMode))
            }
            self.processNext()
        }
    }

    private final func processNext() {
        guard !busy, !paused, let request = pending.first else {
            return
        }
        busy = true
        /// a deadline in the past runs at once
        sendStepWorkingQueue.asyncAfter(deadline: lastRequestEnd.map { $0 + interval } ?? .now()) {
            self.send(request)
        }
    }

    private final func send(_ request: Request) {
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
        session.dataTask(with: urlRequest) { _, response, error in
            let outcome = SendStep.outcome(response: response, error: error)
            self.sendStepWorkingQueue.async {
                self.handle(outcome, of: request)
            }
        }.resume()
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
        switch outcome {
        case .delivered:
            nextPause = policy.minPause
            complete(request)
        case .dropped:
            complete(request)
        case .notDelivered(let retryAfter):
            let delay = max(policy.retryDelay * pow(2, Double(request.attempt - 1)), retryAfter ?? 0)
            if request.attempt < policy.maxAttempts && delay <= policy.maxRetryDelay {
                sendStepWorkingQueue.asyncAfter(deadline: .now() + max(jittered(delay), interval)) {
                    self.send(request)
                }
            } else {
                restore(request)
                pause(atLeast: retryAfter ?? 0)
            }
        }
    }

    /// Up to 50% longer, so that clients failed by the same outage do not come back in sync
    private final func jittered(_ delay: TimeInterval) -> TimeInterval {
        return delay * Double.random(in: 1...1.5)
    }

    /// Writes the request back under its original name, so it survives an app kill and keeps its place
    private final func restore(_ request: Request) {
        request.attempt = 0
        if StorageStep.shared.restoreData(request.model, key: request.key, encryptionMode: request.encryptionMode) {
            request.claimed = false
        }
    }

    private final func pause(atLeast minimum: TimeInterval) {
        let duration = min(jittered(max(nextPause, minimum)), policy.maxRetryAfter)
        nextPause = min(nextPause * 2, policy.maxPause)
        paused = true
        busy = false
        sendStepWorkingQueue.asyncAfter(deadline: .now() + duration) {
            self.paused = false
            self.processNext()
        }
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
}
