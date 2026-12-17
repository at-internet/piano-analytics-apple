//
//  StorageStep.swift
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

final class StorageStep: Step {

    // MARK: Constructors

    static let shared: StorageStep = StorageStep()

    private final let storageDateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd-HH:mm:ss.SSS"
        formatter.locale = Locale(identifier: "en_US_POSIX")
        return formatter
    }()

    /// Distinguishes files created within the same millisecond
    private final let fileCounterLock = NSLock()
    private final var fileCounter = 0

    private init() {
    }

    // MARK: Constants

    private static let OfflineDataFilenamePrefix = "PianoAnalytics-Offline-File_"
    private static let FileCounterSeparator: Character = "_"
    private static let UriField = "uri"
    private static let BodyField = "body"

    // MARK: Package methods

    /// Offline file name: creation date first, so that names sort chronologically, then a counter, so that names are unique
    final func makeFileName(date: Date = Date()) -> String {
        fileCounterLock.lock()
        defer { fileCounterLock.unlock() }
        fileCounter = (fileCounter + 1) % 1_000_000
        return String(format: "%@%@%@%06d", StorageStep.OfflineDataFilenamePrefix, storageDateFormatter.string(from: date), String(StorageStep.FileCounterSeparator), fileCounter)
    }

    /// Creation date of a stored file, for both "<prefix><date>" and "<prefix><date>_<counter>" names
    final func fileDate(_ key: String) -> Date? {
        guard let endIndex = key.endIndex(of: StorageStep.OfflineDataFilenamePrefix) else {
            return nil
        }
        return storageDateFormatter.date(from: String(key[endIndex...].prefix { $0 != StorageStep.FileCounterSeparator }))
    }

    /// Writes a request back to its file, when SendStep could not deliver it
    final func restoreData(_ builtModel: BuiltModel, key: String, encryptionMode: EncryptionMode) -> Bool {
        guard let url = URL(string: key),
              let uri = builtModel.uri,
              let body = builtModel.body,
              let jsonData = PianoAnalyticsUtils.toJSONData([StorageStep.UriField: uri, StorageStep.BodyField: body]) else {
            return false
        }
        return writeData(String(decoding: jsonData, as: UTF8.self), to: url, encryptionMode: encryptionMode)
    }

    // MARK: Private methods

    private final func getDocumentsDirectory() -> URL? {
        #if os(tvOS)
        guard let url = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).last else {
            return nil
        }
        #else
        guard let url = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).last else {
            return nil
        }
        #endif
        return url
    }

    private final func storeData(_ builtDataJSONStr: String, encryptionMode: EncryptionMode) {
        guard let documentsDirectory = self.getDocumentsDirectory() else {
            return
        }
        _ = writeData(builtDataJSONStr, to: documentsDirectory.appendingPathComponent(makeFileName()), encryptionMode: encryptionMode)
    }

    private final func writeData(_ builtDataJSONStr: String, to url: URL, encryptionMode: EncryptionMode) -> Bool {
        guard let encryptedData = Crypt.encrypt(data: builtDataJSONStr, encryptionMode: encryptionMode) else {
            return false
        }

        do {
            try encryptedData.write(to: url, atomically: true, encoding: .utf8)
            return true
        } catch {
            print("PianoAnalytics: error on StorageStep.writeData: \(error)")
            return false
        }
    }

    private final func readData() -> [String: BuiltModel] {
        let fileManager = FileManager.default
        #if os(tvOS)
        let url = fileManager.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        #else
        let url = fileManager.urls(for: .documentDirectory, in: .userDomainMask)[0]
        #endif
        var storedData = [String: BuiltModel]()

        do {
            let files = try fileManager.contentsOfDirectory(at: url, includingPropertiesForKeys: nil)
                .filter {
                    $0.lastPathComponent.starts(with: StorageStep.OfflineDataFilenamePrefix)
                }
                .sorted(by: {
                    $0.lastPathComponent < $1.lastPathComponent
                }
            )
            for f in files {
                /// the send queue may delete a file meanwhile
                guard let content = try? String(contentsOf: f, encoding: .utf8) else {
                    continue
                }
                if let data = Crypt.decrypt(data: content) {
                    if let map = PianoAnalyticsUtils.fromJSONData(Data(data.utf8)) {
                        storedData[f.absoluteString] = BuiltModel(
                            uri: map[StorageStep.UriField],
                            body: map[StorageStep.BodyField],
                            chunks: nil,
                            mustBeSaved: false
                        )
                    }
                }
            }
        } catch {
            print("PianoAnalytics: error on StorageStep.readData: \(error)")
        }

        return storedData
    }

    // MARK: Step Implementation

    func processDeleteOfflineData(m: inout Model) {
        var storageRemainingDate: Date
        if let storageDaysRemaining = m.storageDaysRemaining {
            var dc = DateComponents()
            dc.day = -storageDaysRemaining
            storageRemainingDate = Calendar.current.date(byAdding: dc, to: Date()) ?? Date()
        } else {
            storageRemainingDate = Date()
        }

        let stored = readData()
        for key in stored.keys {
            do {
                if let url = URL(string: key) {
                    if url.absoluteString.endIndex(of: StorageStep.OfflineDataFilenamePrefix) != nil {
                        if let fileDate = fileDate(url.absoluteString) {
                            if fileDate < storageRemainingDate {
                                try FileManager.default.removeItem(at: url)
                            }
                        } else {
                            try FileManager.default.removeItem(at: url)
                        }
                    }
                }
            } catch {
                print("PianoAnalytics: error on SendStep.processDeleteOfflineData: \(error)")
            }
        }
    }

    func processSendOfflineData(m: inout Model, p: PianoAnalyticsWorkProtocol?) -> Bool {
        /// Retrieve stored data
        m.storage = self.readData()
        return true
    }

    func processSendEvents(m: inout Model, p: PianoAnalyticsWorkProtocol?) -> Bool {
        /// REQUIREMENTS
        let conf = m.configuration
        let encryptionMode = EncryptionMode.init(rawValue: conf.get(ConfigurationKey.OfflineEncryptionMode)) ?? EncryptionMode.IfCompatible

        if let builtModel = m.builtModel {
            if let chunks = builtModel.chunks {
                chunks.forEach { chunk in
                    guard let jsonData = PianoAnalyticsUtils.toJSONData([
                        StorageStep.UriField: builtModel.uri,
                        StorageStep.BodyField: chunk
                    ]) else {
                        return
                    }
                    self.storeData(String(decoding: jsonData, as: UTF8.self), encryptionMode: encryptionMode)
                }
            }
            
            if builtModel.mustBeSaved {
                return false
            }
        }

        /// Retrieve stored data
        m.storage = self.readData()
        return true
    }
}
