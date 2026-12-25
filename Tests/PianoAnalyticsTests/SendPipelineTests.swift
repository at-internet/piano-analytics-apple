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

/// Not the one PianoConsents uses by default, which keeps the consents in the standard user defaults
private final class MemoryConsentsStorage: PianoConsentsStorage {
    var consents: [PianoConsentPurpose: PianoConsentMode]?
    var purposes: [PianoConsentProduct: PianoConsentPurpose]?

    func removeConsents() {
        consents = nil
    }

    func removePurposes() {
        purposes = nil
    }
}

/// Events from the working queue to the network: each one is built, stored, read back and sent
class SendPipelineTests: XCTestCase {

    private final class Callback: PianoAnalyticsWorkProtocol {
        private let result: Bool
        private let deletesFiles: Bool
        private(set) var stored: [BuiltModel] = []

        /// - Parameter deletesFiles: as an app that sends the events by itself
        init(_ result: Bool = true, deletesFiles: Bool = false) {
            self.result = result
            self.deletesFiles = deletesFiles
        }

        func onBeforeBuild(model: inout Model) -> Bool {
            return true
        }

        func onBeforeSend(built: BuiltModel?, stored: [String: BuiltModel]?) -> Bool {
            self.stored = stored.map { Array($0.values) } ?? []
            if deletesFiles {
                stored?.keys.compactMap { URL(string: $0) }.forEach { try? FileManager.default.removeItem(at: $0) }
            }
            return result
        }
    }

    private var directory: URL!
    private let userDefaults = MemoryUserDefaults()
    /// Only one per process, as file names are unique within one
    private var storage: StorageStep!
    private var queue: WorkingQueue!
    private var sendStep: SendStep!
    /// Not the one of the machine
    private var connectionType = ConnectionType.Wifi

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("SendPipelineTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        storage = StorageStep(directory: directory)
        clearPrivacyMode()
        connectionType = .Wifi
        StubURLProtocol.reset([.status(200, [:])])
    }

    override func tearDownWithError() throws {
        push(.DeleteOfflineData)
        waitUntil { sendStep.pendingCount == 0 }
        waitUntil { StubURLProtocol.isIdle }
        PianoConsents.initialize(configuration: .init(), storage: MemoryConsentsStorage())
        try? FileManager.default.removeItem(at: directory)
    }

    // MARK: Helpers

    private func clearPrivacyMode() {
        PianoConsents.initialize(configuration: .init(), storage: MemoryConsentsStorage())
        PrivacyKeys.allCases.forEach { userDefaults.removeObject(forKey: $0.rawValue) }
    }

    /// The part of the steps of PianoAnalytics that events go through
    /// - Parameter configurationFile: the configuration comes from the file of the app, which makes no call to set it
    private func start(_ mode: OfflineStorageMode, sendEventWhenOptout: Bool = true, privacyDefaultMode: String = PA.Privacy.Mode.OptIn.Name,
                       offlineSendInterval: Int = 0, retryDelay: TimeInterval = 0.01, minPause: TimeInterval = 5,
                       httpProvider: CustomHTTPProvider? = nil, configurationFile: Bool = false) {
        var ec = PA.ExtendedConfiguration()
        ec.httpProvider = httpProvider
        ec.configureURLSession = { $0.protocolClasses = [StubURLProtocol.self] }
        var policy = SendStep.Policy()
        policy.retryDelay = retryDelay
        policy.minPause = minPause
        sendStep = SendStep(ec: ec, policy: policy, userDefaults: userDefaults, storage: storage, networkCheck: { false })
        let configuration = ConfigurationStep(configFileLocation: nil)
        queue = WorkingQueue(steps: [
            configuration, PrivacyStep(configuration, userDefaults: userDefaults), BuildStep(connectionType: { self.connectionType }),
            storage, OnBeforeSendCallStep(sendStep), sendStep
        ])

        var model = Model()
        model.configuration = ConfigurationBuilder()
            .withCollectDomain("collect.test")
            .withSite(1)
            .withOfflineStorageMode(mode.rawValue)
            .withOfflineEncryptionMode(EncryptionMode.None.rawValue)
            .withOfflineSendInterval(offlineSendInterval)
            .enableSendEventWhenOptout(sendEventWhenOptout)
            .withPrivacyDefaultMode(privacyDefaultMode)
            .build()
        if configurationFile {
            configuration.processSetConfig(m: &model)
        } else {
            push(.SetConfig, model)
        }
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

    private func turnSendEventWhenOptout(_ on: Bool) {
        let model = Model()
        model.configuration = ConfigurationBuilder().enableSendEventWhenOptout(on).build()
        push(.SetConfig, model)
    }

    private func files() -> [String] {
        return (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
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

    func testEventsDoNotPileUpWithoutNetworkInNeverMode() {
        StubURLProtocol.reset([.failure(.notConnectedToInternet)])
        start(.Never)
        for i in 0..<10 {
            track("event\(i)")
        }

        /// the first one uses up its attempts, the others get one each
        waitUntil(timeout: 2) { sendStep.pendingCount == 0 }
        XCTAssertEqual(StubURLProtocol.requests.count, 12)
        XCTAssertEqual(files(), [])
    }

    func testEventStoredByAnotherModeStaysStoredInNeverMode() {
        start(.Always)
        track("stored")
        XCTAssertEqual(files().count, 1)

        StubURLProtocol.reset([.failure(.notConnectedToInternet)])
        start(.Never)
        track("event")
        /// "event" goes first and is dropped after its last attempt, then the offline pause begins
        waitUntil { StubURLProtocol.requests.count == 3 }
        waitUntil { sendStep.pendingCount == 1 }
        XCTAssertTrue(StubURLProtocol.requests.allSatisfy { $0.body.contains("\"event\"") })
        XCTAssertEqual(files().count, 1)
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

    func testNewEventsGoFirstAndOnlyEventsStoredEarlierAreSpaced() {
        start(.Always, offlineSendInterval: 400)
        ["stored1", "stored2", "stored3"].forEach { track($0) }
        start(.Required, offlineSendInterval: 400)
        ["new1", "new2", "new3"].forEach { track($0) }

        waitUntil { StubURLProtocol.requests.count == 6 }
        let requests = StubURLProtocol.requests
        guard requests.count == 6 else {
            return XCTFail("\(requests.count) requests")
        }
        func index(_ name: String) -> Int {
            return requests.firstIndex { $0.body.contains("\"\(name)\"") } ?? -1
        }
        XCTAssertEqual(index("new1"), 0)
        XCTAssertLessThan(requests[index("new3")].date.timeIntervalSince(requests[0].date), 0.3)
        XCTAssertEqual(["stored1", "stored2", "stored3"].map(index), ["stored1", "stored2", "stored3"].map(index).sorted())
        let stored = ["stored1", "stored2", "stored3"].map { requests[index($0)].date }
        XCTAssertGreaterThanOrEqual(stored[1].timeIntervalSince(stored[0]), 0.39)
        XCTAssertGreaterThanOrEqual(stored[2].timeIntervalSince(stored[1]), 0.39)
    }

    func testEveryEventOfALongCallIsSent() {
        start(.Required)
        let model = Model()
        model.events = (0..<120).map { Event("event\($0).") }
        push(.SendEvents, model)

        waitUntil { StubURLProtocol.requests.count == 3 }
        waitUntil { sendStep.pendingCount == 0 }
        XCTAssertEqual(StubURLProtocol.requests.map(\.method), ["POST", "POST", "POST"])
        let bodies = StubURLProtocol.requests.map(\.body).joined()
        XCTAssertEqual((0..<120).filter { !bodies.contains("\"event\($0).\"") }, [])
    }

    func testRequiredModeOnlyStoresEventsWithoutAConnection() {
        start(.Required)
        connectionType = .Offline
        track("a")
        XCTAssertEqual(sendStep.pendingCount, 0)
        XCTAssertEqual(files().count, 1)

        connectionType = .Wifi
        track("b")
        waitUntil { StubURLProtocol.requests.count == 2 }
        waitUntil { sendStep.pendingCount == 0 }
        XCTAssertEqual(files(), [])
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

    func testEventWhoseFileTheAppDeletedIsNotSent() {
        for mode: OfflineStorageMode in [.Required, .Never] {
            StubURLProtocol.reset([.status(200, [:])])
            start(mode)
            let callback = Callback(deletesFiles: true)
            track("event", callback)
            XCTAssertEqual(callback.stored.count, 1, "\(mode)")
            waitUntil { sendStep.pendingCount == 0 }
            /// sent after it, on the same queue
            track("next")
            waitUntil { sendStep.pendingCount == 0 }
            XCTAssertEqual(StubURLProtocol.requests.count, 1, "\(mode)")
            XCTAssertEqual(StubURLProtocol.requests.first?.body.contains("\"next\""), true, "\(mode)")
        }
    }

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

    func testOptoutDropsEventsKeptInMemoryOnly() {
        StubURLProtocol.reset([.failure(.notConnectedToInternet)], delay: 0.5)
        start(.Never, sendEventWhenOptout: false)
        /// one call, two requests: the first one is being sent, the other one waits for it
        let model = Model()
        model.events = (0..<60).map { Event("event\($0)") }
        push(.SendEvents, model)
        waitUntil { StubURLProtocol.requests.count == 1 }
        XCTAssertEqual(sendStep.pendingCount, 2)
        XCTAssertEqual(files(), [])

        setPrivacyMode(PA.Privacy.Mode.OptOut.Name)
        waitUntil { sendStep.pendingCount == 0 }
        Thread.sleep(forTimeInterval: 0.7)
        XCTAssertEqual(StubURLProtocol.requests.count, 1)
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
        PianoConsents.initialize(configuration: .init(requireConsents: true), storage: MemoryConsentsStorage())
        /// where PianoConsents stores the consents when the app gives it no storage: once it is initialized, they are up to date
        userDefaults.set(Data(), forKey: "io.piano.consents.consents")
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

    /// PianoConsents does not tell the SDK, and the app may make no further call
    func testEventsThatWaitAreNotSentAfterAnOptoutThroughPianoConsents() throws {
        PianoConsents.initialize(configuration: .init(requireConsents: true), storage: MemoryConsentsStorage())
        for (mode, option, lastCall, sent) in [
            (PianoConsentMode.OPT_OUT, false, ProcessingType.SendEvents, 0), (.OPT_OUT, false, .SendOfflineData, 0),
            (.OPT_OUT, true, .SendEvents, 2), (.ESSENTIAL, false, .SendEvents, 2)
        ] {
            let message = "\(mode) \(option) \(lastCall)"
            try PianoConsents.shared.set(purpose: .AUDIENCE_MEASUREMENT, mode: .OPT_IN, products: .PA)
            StubURLProtocol.reset([.status(503, [:]), .status(503, [:]), .status(503, [:]), .status(200, [:])])
            start(.Required, sendEventWhenOptout: option, minPause: 0.5, configurationFile: true)
            track("a")
            track("b")
            waitUntil { StubURLProtocol.requests.count == 3 }
            waitUntil { files().count == 2 }
            if lastCall == .SendOfflineData {
                push(.SendOfflineData)
            }

            try PianoConsents.shared.set(purpose: .AUDIENCE_MEASUREMENT, mode: mode, products: .PA)
            waitUntil { sendStep.pendingCount == 0 }
            XCTAssertEqual(StubURLProtocol.requests.count, 3 + sent, message)
            XCTAssertEqual(files(), [], message)
        }
    }

    /// The events that wait follow the last configuration and privacy mode, not those of the call that queued them
    func testChangesAfterTheLastEventApplyToTheEventsThatWait() throws {
        let (optIn, noStorage) = (PA.Privacy.Mode.OptIn.Name, PA.Privacy.Mode.NoStorage.Name)
        let cases: [(name: String, option: Bool, mode: String, change: () -> Void, sent: Int)] = [
            ("option turned off", true, optIn, { self.turnSendEventWhenOptout(false) }, 0),
            ("option turned on", false, optIn, { self.turnSendEventWhenOptout(true) }, 2),
            ("no-storage mode left", false, optIn, {
                /// the last event is one of the no-storage mode, which does not wait
                self.setPrivacyMode(noStorage)
                self.track("c")
                self.waitUntil { self.sendStep.pendingCount == 2 && StubURLProtocol.requests.count == 4 }
                self.setPrivacyMode(optIn)
            }, 1),
            ("no-storage mode chosen", false, optIn, { self.setPrivacyMode(noStorage) }, 2),
            ("custom mode created", false, optIn, {
                let model = Model()
                model.privacyModel = PrivacyModel(visitorMode: "custom", updateData: .CreateVisitorMode)
                self.push(.UpdatePrivacyContext, model)
            }, 0)
        ]
        PianoConsents.initialize(configuration: .init(requireConsents: true), storage: MemoryConsentsStorage())
        for test in cases {
            try PianoConsents.shared.set(purpose: .AUDIENCE_MEASUREMENT, mode: .OPT_IN, products: .PA)
            StubURLProtocol.reset([.status(503, [:]), .status(503, [:]), .status(503, [:]), .status(200, [:])])
            start(.Required, sendEventWhenOptout: test.option, minPause: 0.5)
            setPrivacyMode(test.mode)
            track("a")
            track("b")
            waitUntil { StubURLProtocol.requests.count == 3 }
            waitUntil { files().count == 2 }

            test.change()
            try PianoConsents.shared.set(purpose: .AUDIENCE_MEASUREMENT, mode: .OPT_OUT, products: .PA)
            waitUntil { sendStep.pendingCount == 0 }
            XCTAssertEqual(StubURLProtocol.requests.count, 3 + test.sent, test.name)
            XCTAssertEqual(files(), [], test.name)
        }
    }

    func testOptionTurnedOffAfterAnOptoutThroughTheSDK() {
        for step in ["pause", "backlog"] {
            let failure = StubURLProtocol.Reply.status(503, [:])
            StubURLProtocol.reset(step == "pause" ? [failure, failure, failure, .status(200, [:])] : [.status(200, [:])])
            start(step == "pause" ? .Required : .Always, offlineSendInterval: step == "pause" ? 0 : 300, minPause: 0.5)
            ["a", "b", "c"].forEach { track($0) }
            if step == "backlog" {
                push(.SendOfflineData)
                waitUntil { sendStep.pendingCount == 2 }
            } else {
                waitUntil { StubURLProtocol.requests.count == 3 }
                waitUntil { files().count == 3 }
            }
            setPrivacyMode(PA.Privacy.Mode.OptOut.Name)

            let sent = StubURLProtocol.requests.count
            turnSendEventWhenOptout(false)
            /// at once, not when their turn comes
            waitUntil(timeout: 0.2) { sendStep.pendingCount == 0 }
            XCTAssertEqual(StubURLProtocol.requests.count, sent, step)
            XCTAssertEqual(files(), [], step)
        }
    }

    /// The usual order at launch. The visitor opted out through the SDK long ago, then accepted through PianoConsents
    func testConfigurationSetBeforePianoConsentsDeletesNothing() throws {
        start(.Always)
        track("a")
        setPrivacyMode(PA.Privacy.Mode.OptOut.Name)
        start(.Required, sendEventWhenOptout: false)
        XCTAssertEqual(files().count, 1)

        PianoConsents.initialize(configuration: .init(requireConsents: true), storage: MemoryConsentsStorage())
        try PianoConsents.shared.set(purpose: .AUDIENCE_MEASUREMENT, mode: .OPT_IN, products: .PA)
        push(.SendOfflineData)
        waitUntil { sendStep.pendingCount == 0 }
        XCTAssertEqual(StubURLProtocol.requests.count, 1)
    }

    func testOptoutThroughPianoConsentsBetweenTwoAttempts() throws {
        PianoConsents.initialize(configuration: .init(requireConsents: true), storage: MemoryConsentsStorage())
        try PianoConsents.shared.set(purpose: .AUDIENCE_MEASUREMENT, mode: .OPT_IN, products: .PA)
        StubURLProtocol.reset([.status(503, [:]), .status(200, [:])])
        start(.Required, sendEventWhenOptout: false, retryDelay: 0.3)
        track("a")
        waitUntil { StubURLProtocol.requests.count == 1 }
        waitUntil { files().count == 1 }

        try PianoConsents.shared.set(purpose: .AUDIENCE_MEASUREMENT, mode: .OPT_OUT, products: .PA)
        waitUntil { sendStep.pendingCount == 0 }
        XCTAssertEqual(StubURLProtocol.requests.count, 1)
        XCTAssertEqual(files(), [])
    }

    func testOptoutThroughPianoConsentsWhileTheHTTPProviderAnswers() throws {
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
        PianoConsents.initialize(configuration: .init(requireConsents: true), storage: MemoryConsentsStorage())
        try PianoConsents.shared.set(purpose: .AUDIENCE_MEASUREMENT, mode: .OPT_IN, products: .PA)
        let provider = Provider()
        start(.Required, sendEventWhenOptout: false, httpProvider: provider)
        track("a")
        XCTAssertEqual(provider.asked.wait(timeout: .now() + 5), .success)

        try PianoConsents.shared.set(purpose: .AUDIENCE_MEASUREMENT, mode: .OPT_OUT, products: .PA)
        provider.answer.signal()
        waitUntil { sendStep.pendingCount == 0 }
        XCTAssertEqual(StubURLProtocol.requests.count, 0)
        XCTAssertEqual(files(), [])
    }

    // MARK: Privacy modes that allow to store no visitor data

    private let modesWithoutStorage = [PA.Privacy.Mode.OptOut.Name, PA.Privacy.Mode.NoConsent.Name, PA.Privacy.Mode.NoStorage.Name]

    /// As in 3.2
    func testFailedEventsOfModesWithoutStorageLeaveNothingOnTheDevice() {
        let failures: [StubURLProtocol.Reply] = [.status(503, [:]), .failure(.cannotConnectToHost), .failure(.notConnectedToInternet)]
        for mode in modesWithoutStorage + [PA.Privacy.Mode.OptIn.Name, PA.Privacy.Mode.Exempt.Name] {
            let isKept = !modesWithoutStorage.contains(mode)
            for failure in failures {
                let message = "\(mode) \(failure)"
                StubURLProtocol.reset([failure])
                start(.Required)
                setPrivacyMode(mode)
                /// one the exempt mode allows
                track("page.display")
                track("page.display")
                if isKept {
                    waitUntil { StubURLProtocol.requests.count == 3 && files().count == 2 }
                } else {
                    /// three attempts, then one while the host fails
                    waitUntil { sendStep.pendingCount == 0 }
                    XCTAssertEqual(StubURLProtocol.requests.count, 4, message)
                    XCTAssertEqual(files(), [], message)
                    SendKeys.allCases.forEach { XCTAssertNil(userDefaults.object(forKey: $0.rawValue), "\(message) \($0)") }
                }
                push(.DeleteOfflineData)
                waitUntil { sendStep.pendingCount == 0 }
            }
        }
    }

    /// They wait in memory, and the app forgets the date when it is closed
    func testRetryAfterOfModesWithoutStorageLeavesNothingOnTheDevice() {
        for mode in modesWithoutStorage + [PA.Privacy.Mode.OptIn.Name] {
            let isKept = !modesWithoutStorage.contains(mode)
            StubURLProtocol.reset([.status(503, ["Retry-After": "60"])])
            start(.Required)
            setPrivacyMode(mode)
            track("a")
            track("b")
            waitUntil { StubURLProtocol.requests.count == 1 && StubURLProtocol.isIdle }
            Thread.sleep(forTimeInterval: 0.2)
            XCTAssertEqual(StubURLProtocol.requests.count, 1, mode)
            XCTAssertEqual(sendStep.pendingCount, 2, mode)
            XCTAssertEqual(files().count, isKept ? 2 : 0, mode)
            XCTAssertEqual(userDefaults.object(forKey: SendKeys.FailureDates.rawValue) != nil, isKept, mode)
            XCTAssertEqual(userDefaults.object(forKey: SendKeys.RetryDates.rawValue) != nil, isKept, mode)
            push(.DeleteOfflineData)
            waitUntil { sendStep.pendingCount == 0 }
        }
        userDefaults.removeObject(forKey: SendKeys.RetryDates.rawValue)
    }

    /// Their mode counts, not the one of the visitor when they are sent, and it is still known after a launch
    func testStoredEventsOfModesWithoutStorageAreDeletedOnceTheSDKSendsThem() {
        for mode in modesWithoutStorage {
            for storageMode in [OfflineStorageMode.Required, .Always] {
                for status in [503, 200] {
                    let message = "\(mode) \(storageMode) \(status)"
                    StubURLProtocol.reset([.status(status, [:])])
                    connectionType = .Offline
                    start(storageMode)
                    setPrivacyMode(mode)
                    track("a")
                    track("b")
                    XCTAssertEqual(files().count, 2, message)
                    connectionType = .Wifi

                    storage = StorageStep(directory: directory)
                    start(storageMode)
                    setPrivacyMode(PA.Privacy.Mode.OptIn.Name)
                    push(.SendOfflineData)
                    /// "a" gets three attempts, "b" one
                    waitUntil { StubURLProtocol.requests.count == (status == 503 ? 4 : 2) }
                    waitUntil { sendStep.pendingCount == 0 }
                    XCTAssertEqual(files(), [], message)
                    let first = StubURLProtocol.requests.first?.body ?? ""
                    XCTAssertTrue(first.contains("\"\(mode)\""), message)
                }
            }
        }
    }

    /// The mode without storage comes before PianoConsents, for the events that wait too
    func testOptoutThroughPianoConsentsDoesNotStopTheNoStorageMode() throws {
        PianoConsents.initialize(configuration: .init(requireConsents: true), storage: MemoryConsentsStorage())
        try PianoConsents.shared.set(purpose: .AUDIENCE_MEASUREMENT, mode: .OPT_OUT, products: .PA)
        for mode in [PA.Privacy.Mode.NoStorage.Name, PA.Privacy.Mode.NoConsent.Name] {
            StubURLProtocol.reset([.status(200, [:])])
            start(.Required, sendEventWhenOptout: false)
            setPrivacyMode(mode)
            track("a")
            waitUntil { sendStep.pendingCount == 0 }
            XCTAssertEqual(StubURLProtocol.requests.count, 1, mode)
        }
    }

    func testOutdatedOptoutDeletesNothingBeforePianoConsentsIsInitialized() throws {
        /// the visitor opted out through the SDK, then accepted through PianoConsents, with its own storage
        start(.Always, sendEventWhenOptout: false)
        setPrivacyMode(PA.Privacy.Mode.OptOut.Name)
        PianoConsents.initialize(configuration: .init(requireConsents: true))
        try PianoConsents.shared.set(purpose: .AUDIENCE_MEASUREMENT, mode: .OPT_IN, products: .PA)
        let consentsKey = "io.piano.consents.consents"
        userDefaults.set(try XCTUnwrap(UserDefaults.standard.object(forKey: consentsKey)), forKey: consentsKey)
        track("a")
        XCTAssertEqual(files().count, 1)
        /// removes what the test stored
        PianoConsents.initialize(configuration: .init())
        XCTAssertNil(UserDefaults.standard.object(forKey: consentsKey))

        /// after the next launch, the calls that come before PianoConsents is initialized see the old mode
        track("b")
        push(.SendOfflineData)
        XCTAssertEqual(files().count, 1)

        /// opting out now is another matter
        setPrivacyMode(PA.Privacy.Mode.OptOut.Name)
        XCTAssertEqual(files(), [])
    }

    func testPianoConsentsInitializedDuringACallDeletesNothing() throws {
        /// the visitor accepted through PianoConsents, but an earlier opt-out made through the SDK is still stored
        let consents = MemoryConsentsStorage()
        PianoConsents.initialize(configuration: .init(requireConsents: true), storage: consents)
        try PianoConsents.shared.set(purpose: .AUDIENCE_MEASUREMENT, mode: .OPT_IN, products: .PA)
        start(.Always, sendEventWhenOptout: false)
        track("a")
        let stored = files()
        XCTAssertEqual(stored.count, 1)
        userDefaults.set(PA.Privacy.Mode.OptOut.Name, forKey: PrivacyKeys.PrivacyMode.rawValue)
        userDefaults.set(Data(), forKey: "io.piano.consents.consents")

        /// the app initializes PianoConsents right after the call read the stored mode for the nth time
        for call in ["event", "sendOfflineData"] {
            var reads = 0
            for n in 1...5 {
                PianoConsents.initialize(configuration: .init(), storage: MemoryConsentsStorage())
                reads = 0
                userDefaults.observeReads { key in
                    guard key == PrivacyKeys.PrivacyMode.rawValue else {
                        return
                    }
                    reads += 1
                    if reads == n {
                        PianoConsents.initialize(configuration: .init(requireConsents: true), storage: consents)
                    }
                }
                if call == "event" {
                    track("b")
                } else {
                    push(.SendOfflineData)
                }
                userDefaults.observeReads(nil)
                XCTAssertGreaterThan(reads, 0, call)
                XCTAssertEqual(files(), stored, "\(call), initialized after read \(n)")
            }
        }
        XCTAssertEqual(sendStep.pendingCount, 0)
    }

    func testStoredEventsAreNotSentAfterAnOptoutOfAnEarlierVersion() {
        start(.Always, sendEventWhenOptout: false)
        track("a")
        /// up to 3.2, an opt-out left the stored events
        userDefaults.set(PA.Privacy.Mode.OptOut.Name, forKey: PrivacyKeys.PrivacyMode.rawValue)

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

    func testDefaultModeDoesNotApplyWhenPianoConsentsRequiresConsents() throws {
        PianoConsents.initialize(configuration: .init(requireConsents: true), storage: MemoryConsentsStorage())
        start(.Required, sendEventWhenOptout: false, privacyDefaultMode: PA.Privacy.Mode.OptOut.Name)
        track("sent")
        waitUntil { StubURLProtocol.requests.count == 1 }
        XCTAssertEqual(StubURLProtocol.requests.first?.body.contains("\"no-consent\""), true)

        /// what the documentation tells to do instead, as privacyExcludeEvents does it
        let model = Model()
        model.privacyModel = PrivacyModel(visitorMode: "no-consent", forbiddenEventNames: ["*"], updateData: .EventNames)
        push(.UpdatePrivacyContext, model)
        track("dropped")
        XCTAssertEqual(files(), [])
        try PianoConsents.shared.set(purpose: .AUDIENCE_MEASUREMENT, mode: .OPT_IN, products: .PA)
        track("accepted")
        waitUntil { StubURLProtocol.requests.count == 2 }
        waitUntil { sendStep.pendingCount == 0 }
        XCTAssertEqual(StubURLProtocol.requests.last?.body.contains("\"accepted\""), true)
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

class WorkingQueueTests: XCTestCase {

    /// SendPipelineTests builds its own list of steps
    func testStepsOfTheSDK() {
        let steps = WorkingQueue(PA.ExtendedConfiguration()).steps.map { String(describing: type(of: $0)) }
        XCTAssertEqual(steps, [
            "ConfigurationStep", "VisitorIDStep", "CrashHandlingStep", "CustomerContextPropertiesStep", "LifecycleStep", "InternalContextPropertiesStep",
            "UsersStep", "OnBeforeBuildCallStep", "PrivacyStep", "BuildStep", "StorageStep", "OnBeforeSendCallStep", "SendStep"
        ])
    }

    func testStepsOfTheSDKShareOneSendQueue() throws {
        let extendedConfiguration = PA.ExtendedConfiguration()
        let sendStep = SendStep.shared(extendedConfiguration)
        /// each instance of the SDK has its own working queue
        for _ in 0..<2 {
            let steps = WorkingQueue(extendedConfiguration).steps
            XCTAssertTrue(steps.last as? SendStep === sendStep)
            /// with another one, the app would get events that are already queued
            XCTAssertTrue(try XCTUnwrap(steps.compactMap { $0 as? OnBeforeSendCallStep }.first).sendStep === sendStep)
            XCTAssertTrue(steps.compactMap { $0 as? StorageStep }.first === StorageStep.shared)
        }
    }
}
