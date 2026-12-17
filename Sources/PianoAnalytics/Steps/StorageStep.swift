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

    /// Date in offline file names, in UTC: "2026-12-17-09:41:00.123Z"
    private final let fileDateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd-HH:mm:ss.SSS'Z'"
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        return formatter
    }()

    /// Date in offline file names written by SDK versions up to 3.2, in local time
    private final let legacyFileDateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd-HH:mm:ss.SSS"
        formatter.locale = Locale(identifier: "en_US_POSIX")
        return formatter
    }()

    /// Distinguishes files created within the same millisecond
    private final let fileCounterLock = NSLock()
    private final var fileCounter = 0

    /// Stored requests decoded by the last read, by file. A file does not change once written,
    /// so pending files, read again on every flush, are decrypted only once
    private final let storedCacheLock = NSLock()
    private final var storedCache: [String: BuiltModel] = [:]
    /// Leftover temporary files are handled once, before the first read, when no write is in progress
    private final var temporaryFilesRecovered = false

    init() {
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
        return String(format: "%@%@%@%06d", StorageStep.OfflineDataFilenamePrefix, fileDateFormatter.string(from: date), String(StorageStep.FileCounterSeparator), fileCounter)
    }

    /// Creation date of a stored file, for both "<prefix><UTC date>Z_<counter>" names and legacy "<prefix><local date>" names
    final func fileDate(_ key: String) -> Date? {
        guard let endIndex = key.endIndex(of: StorageStep.OfflineDataFilenamePrefix) else {
            return nil
        }
        let date = String(key[endIndex...].prefix { $0 != StorageStep.FileCounterSeparator })
        return date.hasSuffix("Z") ? fileDateFormatter.date(from: date) : legacyFileDateFormatter.date(from: date)
    }

    /// Stored file keys from the oldest file to the newest, legacy and current names mixed
    final func chronologicalOrder(_ keys: [String]) -> [String] {
        return keys
            .map { (key: $0, date: fileDate($0) ?? Date.distantPast) }
            .sorted { $0.date != $1.date ? $0.date < $1.date : $0.key < $1.key }
            .map { $0.key }
    }

    /// Files created before this date are deleted by deleteOfflineData
    final func expiryDate(remainingDays: Int?) -> Date {
        guard let remainingDays = remainingDays else {
            return Date()
        }
        var dc = DateComponents()
        dc.day = -remainingDays
        return Calendar.current.date(byAdding: dc, to: Date()) ?? Date()
    }

    /// Whether deleteOfflineData removes a stored file; a file whose date can't be read is removed too
    final func isExpired(_ key: String, limit: Date) -> Bool {
        guard key.endIndex(of: StorageStep.OfflineDataFilenamePrefix) != nil else {
            return false
        }
        guard let date = fileDate(key) else {
            return true
        }
        return date < limit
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

    /// Writes aside under a hidden name readData ignores, then renames: SendStep writes files back while flushes read them,
    /// and the temporary file of an atomic write starts with the final name
    private final func writeData(_ builtDataJSONStr: String, to url: URL, encryptionMode: EncryptionMode) -> Bool {
        guard let encryptedData = Crypt.encrypt(data: builtDataJSONStr, encryptionMode: encryptionMode) else {
            return false
        }

        let temporaryURL = url.deletingLastPathComponent().appendingPathComponent("." + url.lastPathComponent)
        do {
            try Data(encryptedData.utf8).write(to: temporaryURL)
            guard rename(temporaryURL.path, url.path) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            return true
        } catch {
            try? FileManager.default.removeItem(at: temporaryURL)
            print("PianoAnalytics: error on StorageStep.writeData: \(error)")
            return false
        }
    }

    private final func readData() -> [String: BuiltModel] {
        guard let documentsDirectory = getDocumentsDirectory() else {
            return [:]
        }
        return readData(in: documentsDirectory)
    }

    final func readData(in directory: URL) -> [String: BuiltModel] {
        storedCacheLock.lock()
        defer { storedCacheLock.unlock() }
        var storedData = [String: BuiltModel]()

        do {
            if !temporaryFilesRecovered {
                temporaryFilesRecovered = true
                recoverTemporaryFiles(in: directory)
            }
            let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
                .filter {
                    $0.lastPathComponent.starts(with: StorageStep.OfflineDataFilenamePrefix)
                }
            for f in files {
                let key = f.absoluteString
                if let model = storedCache[key] {
                    storedData[key] = model
                    continue
                }
                /// the send queue may delete a file meanwhile
                if let model = decode(f) {
                    storedData[key] = model
                }
            }
        } catch {
            print("PianoAnalytics: error on StorageStep.readData: \(error)")
        }

        /// files deleted since the last read leave the cache
        storedCache = storedData
        return storedData
    }

    private final func decode(_ file: URL) -> BuiltModel? {
        guard let content = try? String(contentsOf: file, encoding: .utf8),
              let data = Crypt.decrypt(data: content),
              let map = PianoAnalyticsUtils.fromJSONData(Data(data.utf8)) else {
            return nil
        }
        return BuiltModel(
            uri: map[StorageStep.UriField],
            body: map[StorageStep.BodyField],
            chunks: nil,
            mustBeSaved: false
        )
    }

    /// An app kill between writing a temporary file and renaming it leaves the temporary file:
    /// a complete one is put back under its final name, an incomplete one is deleted
    private final func recoverTemporaryFiles(in directory: URL) {
        let temporaryPrefix = "." + StorageStep.OfflineDataFilenamePrefix
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        for file in files where file.lastPathComponent.hasPrefix(temporaryPrefix) {
            let finalURL = directory.appendingPathComponent(String(file.lastPathComponent.dropFirst()))
            if decode(file) != nil && !FileManager.default.fileExists(atPath: finalURL.path) && rename(file.path, finalURL.path) == 0 {
                continue
            }
            try? FileManager.default.removeItem(at: file)
        }
    }

    // MARK: Step Implementation

    func processDeleteOfflineData(m: inout Model) {
        let limit = expiryDate(remainingDays: m.storageDaysRemaining)
        for key in readData().keys where isExpired(key, limit: limit) {
            do {
                if let url = URL(string: key) {
                    try FileManager.default.removeItem(at: url)
                }
            } catch {
                print("PianoAnalytics: error on StorageStep.processDeleteOfflineData: \(error)")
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
