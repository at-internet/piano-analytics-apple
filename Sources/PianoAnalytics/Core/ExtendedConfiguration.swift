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
        /// Called once, before the first request. The SDK sends all requests through the returned session and never invalidates it.
        /// The session must stay valid for the lifetime of the app: creating a request on an invalidated session raises an exception.
        /// When set, `configureURLSession` is not used.
        /// The SDK can't make this session open a new connection after an idle time, so an event sent over a connection that died meanwhile is lost.
        /// Prefer `configureURLSession` when a session configuration is enough.
        public var urlSession: (() -> URLSession)? = nil

        /// Configure URL session
        ///
        /// Called once, before the first request, with a configuration that has a 30 s request timeout and a 120 s resource timeout.
        public var configureURLSession: ((URLSessionConfiguration) -> Void)? = nil
        
        /// How long the SDK keeps events it fails to deliver while the device is online, counted from the creation of each event, in seconds
        ///
        /// Such events stay stored and are sent again later, e.g. when the server is down or a DNS filter blocks the collection domain.
        /// Each time sending to a host fails, the stored events for that host older than this are deleted,
        /// so that the storage does not grow forever. Events waiting for the network to come back are kept until sent.
        /// `nil` keeps every event until it is delivered.
        public var undeliveredEventLifetime: TimeInterval? = 24 * 60 * 60

        /// Configure HTTP provider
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
