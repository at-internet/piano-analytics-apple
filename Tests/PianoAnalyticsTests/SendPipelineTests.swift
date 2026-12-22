//
//  SendPipelineTests.swift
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

import PianoConsents
import XCTest
@testable import PianoAnalytics

/// Events from the working queue to the network: each one is built, stored, read back and sent
class SendPipelineTests: XCTestCase {

    private final class Callback: PianoAnalyticsWorkProtocol {
        private let result: Bool
        private(set) var stored: [BuiltModel] = []

        init(_ result: Bool = true) {
            self.result = result
        }

        func onBeforeBuild(model: inout Model) -> Bool {
            return true
        }

        func onBeforeSend(built: BuiltModel?, stored: [String: BuiltModel]?) -> Bool {
            self.stored = stored.map { Array($0.values) } ?? []
            return result
        }
    }

    private var directory: URL!
    private let userDefaults = MemoryUserDefaults()
    /// Only one per process, as file names are unique within one
    private var storage: StorageStep!
    private var queue: WorkingQueue!
    private var sendStep: SendStep!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("SendPipelineTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        storage = StorageStep(directory: directory)
        clearPrivacyMode()
        StubURLProtocol.reset([.status(200, [:])])
    }

    override func tearDownWithError() throws {
        push(.DeleteOfflineData)
        waitUntil { sendStep.pendingCount == 0 }
        waitUntil { StubURLProtocol.isIdle }
        clearPrivacyMode()
        try? FileManager.default.removeItem(at: directory)
    }

    // MARK: Helpers

    private func clearPrivacyMode() {
        /// also removes the stored consents
        PianoConsents.initialize(configuration: .init())
        PrivacyKeys.allCases.forEach { UserDefaults.standard.removeObject(forKey: $0.rawValue) }
    }

    /// The part of the steps of PianoAnalytics that events go through
    private func start(_ mode: OfflineStorageMode, sendEventWhenOptout: Bool = true, privacyDefaultMode: String = PA.Privacy.Mode.OptIn.Name,
                       offlineSendInterval: Int = 0, minPause: TimeInterval = 5) {
        var ec = PA.ExtendedConfiguration()
        ec.configureURLSession = { $0.protocolClasses = [StubURLProtocol.self] }
        var policy = SendStep.Policy()
        policy.retryDelay = 0.01
        policy.minPause = minPause
        sendStep = SendStep(ec: ec, policy: policy, userDefaults: userDefaults, storage: storage)
        let configuration = ConfigurationStep(configFileLocation: nil)
        queue = WorkingQueue(steps: [configuration, PrivacyStep(configuration), BuildStep(), storage, OnBeforeSendCallStep(sendStep), sendStep])

        let model = Model()
        model.configuration = ConfigurationBuilder()
            .withCollectDomain("collect.test")
            .withSite(1)
            .withOfflineStorageMode(mode.rawValue)
            .withOfflineEncryptionMode(EncryptionMode.None.rawValue)
            .withOfflineSendInterval(offlineSendInterval)
            .enableSendEventWhenOptout(sendEventWhenOptout)
            .withPrivacyDefaultMode(privacyDefaultMode)
            .build()
        push(.SetConfig, model)
    }

    /// Returns once the working queue is done
    private func push(_ type: ProcessingType, _ model: Model = Model(), _ callback: Callback? = nil) {
        queue.push(type, m: model, p: callback)
        let done = expectation(description: "processed")
        queue.getModelAsync { _ in done.fulfill() }
        wait(for: [done], timeout: 5)
    }

    private func track(_ name: String, _ callback: Callback? = nil) {
        let model = Model()
        model.events = [Event(name)]
        push(.SendEvents, model, callback)
    }

    private func setPrivacyMode(_ mode: String) {
        let model = Model()
        model.privacyModel = PrivacyModel(visitorMode: mode, updateData: .VisitorMode)
        push(.UpdatePrivacyContext, model)
    }

    private func files() -> [String] {
        return (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
    }

    private func waitUntil(timeout: TimeInterval = 5, file: StaticString = #filePath, line: UInt = #line, _ condition: () -> Bool) {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() && Date() < deadline {
            Thread.sleep(forTimeInterval: 0.01)
        }
        XCTAssertTrue(condition(), "condition not met within \(timeout) s", file: file, line: line)
    }

    // MARK: Offline storage modes

    func testUndeliveredEventStaysStoredInRequiredMode() {
        StubURLProtocol.reset([.failure(.notConnectedToInternet)])
        start(.Required)
        track("event")

        waitUntil { StubURLProtocol.requests.count == 3 }
        waitUntil { files().count == 1 }
        XCTAssertEqual(sendStep.pendingCount, 1)

        /// the next event finds the network back
        StubURLProtocol.reset([.status(200, [:])])
        track("next")
        waitUntil { sendStep.pendingCount == 0 }
        XCTAssertEqual(StubURLProtocol.requests.count, 2)
        XCTAssertEqual(files(), [])
    }

    func testUndeliveredEventIsNotStoredInNeverMode() {
        StubURLProtocol.reset([.failure(.notConnectedToInternet)])
        start(.Never)
        track("event")

        waitUntil { StubURLProtocol.requests.count == 3 }
        waitUntil { sendStep.pendingCount == 0 }
        XCTAssertEqual(files(), [])

        StubURLProtocol.reset([.status(200, [:])])
        track("next")
        waitUntil { sendStep.pendingCount == 0 }
        XCTAssertEqual(StubURLProtocol.requests.count, 1)
    }

    func testEventStoredByAnotherModeStaysStoredInNeverMode() {
        start(.Always)
        track("stored")
        XCTAssertEqual(files().count, 1)

        StubURLProtocol.reset([.failure(.notConnectedToInternet)])
        start(.Never)
        track("event")
        /// the next flush ends the offline pause, and the event is tried in its turn
        waitUntil { StubURLProtocol.requests.count == 3 }
        waitUntil { files().count == 1 }
        XCTAssertEqual(sendStep.pendingCount, 2)
    }

    func testAlwaysModeSendsNothingByItself() {
        start(.Always)
        track("a")
        track("b")
        XCTAssertEqual(sendStep.pendingCount, 0)
        XCTAssertEqual(files().count, 2)

        push(.SendOfflineData)
        waitUntil { StubURLProtocol.requests.count == 2 }
        waitUntil { sendStep.pendingCount == 0 }
        XCTAssertEqual(files(), [])
    }

    // MARK: Interval

    func testOnlyEventsStoredEarlierAreSpaced() {
        start(.Always, offlineSendInterval: 400)
        ["stored1", "stored2", "stored3"].forEach { track($0) }
        start(.Required, offlineSendInterval: 400)
        ["new1", "new2", "new3"].forEach { track($0) }

        waitUntil { StubURLProtocol.requests.count == 6 }
        let dates = StubURLProtocol.requests.map(\.date)
        guard dates.count == 6 else {
            return XCTFail("\(dates.count) requests")
        }
        XCTAssertGreaterThanOrEqual(dates[1].timeIntervalSince(dates[0]), 0.39)
        XCTAssertGreaterThanOrEqual(dates[2].timeIntervalSince(dates[1]), 0.39)
        /// the new events go in their turn, without waiting for the interval
        XCTAssertLessThan(dates[5].timeIntervalSince(dates[2]), 0.4)
    }

    // MARK: Data given to the app

    func testStoredEventIsGivenToTheAppOnce() {
        StubURLProtocol.reset([.status(200, [:])], delay: 0.3)
        start(.Required)
        let callbacks = (0..<4).map { _ in Callback() }
        for (index, callback) in callbacks.enumerated() {
            track("event\(index)", callback)
        }

        XCTAssertEqual(callbacks.map(\.stored.count), [1, 1, 1, 1])
        for (index, callback) in callbacks.enumerated() {
            XCTAssertTrue(callback.stored.first?.body?.contains("event\(index)") ?? false)
        }
        /// refusing them now would not hold back the queued ones
        let refusal = Callback(false)
        push(.SendOfflineData, Model(), refusal)
        XCTAssertEqual(refusal.stored.count, 0)
        waitUntil { sendStep.pendingCount == 0 }
        XCTAssertEqual(StubURLProtocol.requests.count, 4)
    }

    func testRefusedEventIsGivenAgain() {
        start(.Required)
        track("refused", Callback(false))
        XCTAssertEqual(sendStep.pendingCount, 0)
        XCTAssertEqual(files().count, 1)

        let callback = Callback()
        track("event", callback)
        XCTAssertEqual(callback.stored.count, 2)
        waitUntil { StubURLProtocol.requests.count == 2 }
        waitUntil { sendStep.pendingCount == 0 }
    }

    // MARK: Opt-out

    func testOptoutDeletesUnsentEvents() {
        StubURLProtocol.reset([.failure(.notConnectedToInternet)])
        start(.Required, sendEventWhenOptout: false, minPause: 0.5)
        track("a", Callback())
        track("refused", Callback(false))
        waitUntil { StubURLProtocol.requests.count == 3 }
        waitUntil { files().count == 2 }

        StubURLProtocol.reset([.status(200, [:])])
        setPrivacyMode(PA.Privacy.Mode.OptOut.Name)
        waitUntil { sendStep.pendingCount == 0 }
        waitUntil { files().isEmpty }

        /// the end of the offline pause sends nothing
        track("b")
        Thread.sleep(forTimeInterval: 1)
        XCTAssertEqual(StubURLProtocol.requests.count, 0)
        XCTAssertEqual(files(), [])
    }

    func testOptoutKeepsUnsentEventsWhenEventsAreStillSent() {
        StubURLProtocol.reset([.failure(.notConnectedToInternet)])
        start(.Required)
        track("a")
        waitUntil { StubURLProtocol.requests.count == 3 }
        waitUntil { files().count == 1 }

        StubURLProtocol.reset([.status(200, [:])])
        setPrivacyMode(PA.Privacy.Mode.OptOut.Name)
        XCTAssertEqual(files().count, 1)
        track("b")
        waitUntil { StubURLProtocol.requests.count == 2 }
        waitUntil { sendStep.pendingCount == 0 }
    }

    func testOtherPrivacyModesKeepUnsentEvents() {
        start(.Always, sendEventWhenOptout: false)
        track("a")
        for mode in [PA.Privacy.Mode.OptIn.Name, PA.Privacy.Mode.Exempt.Name, PA.Privacy.Mode.NoConsent.Name] {
            setPrivacyMode(mode)
            XCTAssertEqual(files().count, 1, mode)
        }
    }

    func testOptoutThroughPianoConsentsDeletesUnsentEventsOnTheNextCall() throws {
        PianoConsents.initialize(configuration: .init(requireConsents: true))
        for call in ["event", "sendOfflineData"] {
            try PianoConsents.shared.set(purpose: .AUDIENCE_MEASUREMENT, mode: .OPT_IN, products: .PA)
            start(.Always, sendEventWhenOptout: false)
            track("a")
            /// the consents take precedence over the mode of the SDK
            setPrivacyMode(PA.Privacy.Mode.OptOut.Name)
            XCTAssertEqual(files().count, 1, call)

            try PianoConsents.shared.set(purpose: .AUDIENCE_MEASUREMENT, mode: .OPT_OUT, products: .PA)
            if call == "event" {
                track("b")
            } else {
                push(.SendOfflineData)
            }
            XCTAssertEqual(files(), [], call)
            waitUntil { sendStep.pendingCount == 0 }
            XCTAssertEqual(StubURLProtocol.requests.count, 0, call)
        }
    }

    func testOutdatedOptoutDeletesNothingBeforePianoConsentsIsInitialized() throws {
        /// the visitor opted out through the SDK, then accepted through PianoConsents
        start(.Always, sendEventWhenOptout: false)
        setPrivacyMode(PA.Privacy.Mode.OptOut.Name)
        PianoConsents.initialize(configuration: .init(requireConsents: true))
        try PianoConsents.shared.set(purpose: .AUDIENCE_MEASUREMENT, mode: .OPT_IN, products: .PA)
        let consentsKey = "io.piano.consents.consents"
        let consents = try XCTUnwrap(UserDefaults.standard.object(forKey: consentsKey))
        track("a")
        XCTAssertEqual(files().count, 1)

        /// after the next launch, the calls that come before PianoConsents is initialized see the old mode
        PianoConsents.initialize(configuration: .init())
        UserDefaults.standard.set(consents, forKey: consentsKey)
        track("b")
        push(.SendOfflineData)
        XCTAssertEqual(files().count, 1)

        /// opting out now is another matter
        setPrivacyMode(PA.Privacy.Mode.OptOut.Name)
        XCTAssertEqual(files(), [])
    }

    func testStoredEventsAreNotSentAfterAnOptoutOfAnEarlierVersion() {
        start(.Always, sendEventWhenOptout: false)
        track("a")
        /// up to 3.2, an opt-out left the stored events
        UserDefaults.standard.set(PA.Privacy.Mode.OptOut.Name, forKey: PrivacyKeys.PrivacyMode.rawValue)

        push(.SendOfflineData)
        XCTAssertEqual(files(), [])
        waitUntil { sendStep.pendingCount == 0 }
        XCTAssertEqual(StubURLProtocol.requests.count, 0)
    }

    func testStoredEventsAreSentAfterOptoutWhenEventsAreStillSent() {
        start(.Always)
        track("a")
        setPrivacyMode(PA.Privacy.Mode.OptOut.Name)

        push(.SendOfflineData)
        waitUntil { StubURLProtocol.requests.count == 1 }
        waitUntil { sendStep.pendingCount == 0 }
    }

    func testOptoutByDefaultKeepsUnsentEvents() {
        start(.Always, sendEventWhenOptout: false, privacyDefaultMode: PA.Privacy.Mode.OptOut.Name)
        setPrivacyMode(PA.Privacy.Mode.OptIn.Name)
        track("a")
        XCTAssertEqual(files().count, 1)

        /// the choice of the visitor can't be read, as before the first unlock: nothing is recorded, sent or deleted
        clearPrivacyMode()
        track("b")
        push(.SendOfflineData)
        XCTAssertEqual(files().count, 1)
        XCTAssertEqual(sendStep.pendingCount, 0)

        setPrivacyMode(PA.Privacy.Mode.OptIn.Name)
        push(.SendOfflineData)
        waitUntil { StubURLProtocol.requests.count == 1 }
        waitUntil { sendStep.pendingCount == 0 }
    }
}
