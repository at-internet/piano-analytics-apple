//
//  ExtendedConfiguration.swift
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

extension PA {
    
    /// Extended configuration parameters
    public struct ExtendedConfiguration {
        
        /// Create custom URLSession
        ///
        /// Called before each request, also when the SDK sends one again. Return either:
        /// - a new session each time. Each request then opens a new connection, as up to version 3.2.
        ///   The SDK invalidates a session when it gets the next one, so never return an earlier session again;
        /// - or the same session every time, so that its open connections are used again. The SDK never invalidates it.
        ///   But then the SDK can't make it open a new connection: an event sent over a connection that died is lost,
        ///   and with HTTP/2 so may be the next ones, until the session notices. The same happens to an event sent just when the server
        ///   closes the idle connection: with one event every 5 s and a server that closes after 5 s, a quarter of them or more may be lost.
        ///   With several collect domains on one address, a server may also refuse the events to one of them.
        ///
        /// `URLSession.shared` has none of these problems: after the first request to a host, the SDK uses a session of its own
        /// with the same configuration, unless a `URLProtocol` the app registered loads the requests. Register it before that request,
        /// i.e. before the first event: one registered later is not used, and the events go to the server.
        /// An app may invalidate a session it returned, but must not return it any more: creating a request on it raises an exception.
        /// With `waitsForConnectivity`, set a short `timeoutIntervalForResource`: it is the only limit of the wait, 7 days by default,
        /// and the other events to the host wait meanwhile. On an Apple Watch, the SDK then can't tell a host that does not answer
        /// from a device without network: it keeps the events whatever `undeliveredEventLifetime`, and the other hosts wait too.
        /// When set, `configureURLSession` is not used. Prefer `configureURLSession` when a session configuration is enough.
        /// The timeouts of the session apply: see `configureURLSession`.
        public var urlSession: (() -> URLSession)? = nil

        /// Configure URL session
        ///
        /// Called once, before the first request, with a configuration that has a 30 s request timeout and a 120 s resource timeout.
        /// Shorter timeouts may lose events on slow networks: an event whose request times out after it started going out is not sent again,
        /// as the server may have processed it. Up to version 3.2, `timeoutIntervalForRequest` had no effect.
        public var configureURLSession: ((URLSessionConfiguration) -> Void)? = nil
        
        /// How long the SDK keeps trying to deliver events after sending to their host failed while the device is online, in seconds
        ///
        /// Such events stay stored and are sent again later, e.g. when the server is down, or when a DNS filter
        /// or the tracking protection of the system blocks the collection domain.
        /// After a 5xx answer the server may have processed an event already, so sending it again may duplicate it.
        /// The time counts from a failure that happened after the event was created, not from its creation,
        /// so events stored during a long time offline are not deleted by the first failure once the network is back.
        /// An event is deleted when sending it fails again after this time. When the host accepted nothing at all since the failure,
        /// so are the other events waiting for it. They stay for up to about twice this time, so that the storage does not grow forever.
        /// `nil` keeps every event until it is delivered.
        /// In `never` storage mode, and in the privacy modes `optout`, `no-consent` and `no-storage`, an event is dropped
        /// after its last attempt instead.
        public var undeliveredEventLifetime: TimeInterval? = 24 * 60 * 60

        /// Configure HTTP provider
        ///
        /// Asked for its headers and query before each request, also when the SDK sends one again. The next events wait for its answer.
        public var httpProvider: CustomHTTPProvider? = nil

        /// JSON writing options for events serialization
        public var jsonWritingOptions: JSONSerialization.WritingOptions = []

        /// Configuration file location
        internal let configFileLocation: String
        
        public init(_ configFileLocation: String) {
            self.configFileLocation = configFileLocation
        }
        
        public init() {
            self.configFileLocation = Configuration.Location
        }
    }
}
