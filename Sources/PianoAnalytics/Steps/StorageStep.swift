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
    private final let legacyFileDateFormatter: DateFormatter

    /// Distinguishes files created within the same millisecond
    private final let fileCounterLock = NSLock()
    private final var fileCounter = 0

    /// SendStep holds the pending requests: once they are sent or deleted, their events do not stay in memory
    private struct CachedModel {
        weak var model: BuiltModel?
    }

    /// Requests decoded by the last read or written back since, by file. The events of a file never change,
    /// so pending files, read again on every flush, are decrypted only once
    private final let storedCacheLock = NSLock()
    private final var storedCache: [String: CachedModel] = [:]
    /// Leftover temporary files not recovered yet, listed by the first read, when no write is in progress
    private final var leftoverTemporaryFiles: Set<String>?

    private final let directory: URL?
    private final let encrypt: (String, EncryptionMode) -> String?
    private final let decrypt: (String) -> Crypt.Decrypted

    /// - Parameter directory: where files are stored, by default in the documents of the app, or in its caches on tvOS
    /// - Parameter legacyTimeZone: time zone of the dates in legacy file names
    init(directory: URL? = nil,
         encrypt: @escaping (String, EncryptionMode) -> String? = { Crypt.encrypt(data: $0, encryptionMode: $1) },
         decrypt: @escaping (String) -> Crypt.Decrypted = { Crypt.decrypt(data: $0) },
         legacyTimeZone: TimeZone = .autoupdatingCurrent) {
        self.directory = directory
        self.encrypt = encrypt
        self.decrypt = decrypt
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd-HH:mm:ss.SSS"
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = legacyTimeZone
        legacyFileDateFormatter = formatter
    }

    /// A stored file, as read now
    private enum StoredFile {
        case model(BuiltModel)
        /// Can't be read now, e.g. before the first unlock, or deleted meanwhile: may be read later
        case unreadable
        /// Encrypted with a key that no longer exists, or damaged: its events can never be sent
        case damaged
    }

    // MARK: Constants

    private static let OfflineDataFilenamePrefix = "PianoAnalytics-Offline-File_"
    /// A file is written under its final name with this prefix, then renamed
    private static let TemporaryFilenamePrefix = "."
    private static let FileCounterSeparator: Character = "_"
    private static let UriField = "uri"
    private static let BodyField = "body"
    /// Only in files written back by SendStep, as a UTC date like those of file names
    private static let FailureDateField = "failed"
    /// Only for the events of ModesWithoutStorage: they are sent long after the call that stored them, maybe in another mode
    private static let PrivacyModeField = "privacy_mode"
    /// These modes allow to store nothing, or only the choice of the visitor. As in 3.2, their events are stored
    /// while the device is offline or in `always` storage mode, but no longer than until the SDK sends them, even without success
    private static let ModesWithoutStorage: Set<String> = [
        PA.Privacy.Mode.OptOut.Name, PA.Privacy.Mode.NoConsent.Name, PA.Privacy.Mode.NoStorage.Name
    ]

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

    /// Stored file keys with their dates, from the oldest file to the newest, legacy and current names mixed
    final func chronologicalOrder(_ keys: [String]) -> [(key: String, date: Date?)] {
        return keys
            .map { (key: $0, date: fileDate($0)) }
            .sorted {
                let (first, second) = ($0.date ?? .distantPast, $1.date ?? .distantPast)
                return first != second ? first < second : $0.key < $1.key
            }
    }

    /// Files created before this date are deleted by deleteOfflineData. With no remaining days every file is,
    /// even one whose date is ahead, e.g. a legacy local time name read after a time zone change
    final func expiryDate(remainingDays: Int?) -> Date {
        guard let remainingDays = remainingDays else {
            return Date.distantFuture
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

    /// Writes a request back to its file, when SendStep could not deliver it.
    /// Events stored encrypted stay so, whatever the mode of the call that sent them
    final func restoreData(_ builtModel: BuiltModel, key: String, encryptionMode: EncryptionMode, failureDate: Date? = nil) -> Bool {
        guard let url = URL(string: key),
              let uri = builtModel.uri,
              let body = builtModel.body else {
            return false
        }
        var fields = [StorageStep.UriField: uri, StorageStep.BodyField: body]
        fields[StorageStep.FailureDateField] = failureDate.map { fileDateFormatter.string(from: $0) }
        guard let jsonData = PianoAnalyticsUtils.toJSONData(fields) else {
            return false
        }
        guard writeData(String(decoding: jsonData, as: UTF8.self), to: url, encryptionMode: builtModel.encrypted ? .Force : encryptionMode) else {
            return false
        }
        /// a read while the request was being sent found no file and removed it from the cache
        storedCacheLock.lock()
        storedCache[key] = CachedModel(model: builtModel)
        storedCacheLock.unlock()
        return true
    }

    // MARK: Private methods

    /// Must not change: events stored by earlier versions would never be sent
    final func getDocumentsDirectory() -> URL? {
        if let directory = directory {
            return directory
        }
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

    /// - Returns: name of the file
    private final func storeData(_ builtDataJSONStr: String, encryptionMode: EncryptionMode) -> String? {
        guard let documentsDirectory = self.getDocumentsDirectory() else {
            return nil
        }
        let name = makeFileName()
        return writeData(builtDataJSONStr, to: documentsDirectory.appendingPathComponent(name), encryptionMode: encryptionMode) ? name : nil
    }

    /// Writes aside under a hidden name readData ignores, then renames: SendStep writes files back while flushes read them,
    /// and the temporary file of an atomic write starts with the final name
    private final func writeData(_ builtDataJSONStr: String, to url: URL, encryptionMode: EncryptionMode) -> Bool {
        guard let encryptedData = encrypt(builtDataJSONStr, encryptionMode) else {
            return false
        }

        var temporaryURL = url.deletingLastPathComponent().appendingPathComponent(StorageStep.TemporaryFilenamePrefix + url.lastPathComponent)
        /// restoring a backup would send again the events delivered since
        var resourceValues = URLResourceValues()
        resourceValues.isExcludedFromBackup = true
        do {
            try Data(encryptedData.utf8).write(to: temporaryURL)
            try? temporaryURL.setResourceValues(resourceValues)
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
            recoverTemporaryFiles(in: directory)
            let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
                .filter {
                    $0.lastPathComponent.starts(with: StorageStep.OfflineDataFilenamePrefix)
                }
            for f in files {
                let key = f.absoluteString
                if let model = storedCache[key]?.model {
                    storedData[key] = model
                    continue
                }
                switch decode(f) {
                case .model(let model):
                    storedData[key] = model
                case .unreadable:
                    continue
                case .damaged:
                    try? FileManager.default.removeItem(at: f)
                }
            }
        } catch {
            print("PianoAnalytics: error on StorageStep.readData: \(error)")
        }

        /// files deleted since the last read leave the cache
        storedCache = storedData.mapValues { CachedModel(model: $0) }
        return storedData
    }

    private final func decode(_ file: URL) -> StoredFile {
        guard let content = try? Data(contentsOf: file) else {
            return .unreadable
        }
        guard let string = String(data: content, encoding: .utf8) else {
            return .damaged
        }
        switch decrypt(string) {
        case .keyUnavailable:
            return .unreadable
        case .undecryptable:
            return .damaged
        case .data(let data):
            guard let map = PianoAnalyticsUtils.fromJSONData(Data(data.utf8)) else {
                return .damaged
            }
            return .model(BuiltModel(
                uri: map[StorageStep.UriField],
                body: map[StorageStep.BodyField],
                chunks: nil,
                mustBeSaved: false,
                encrypted: data != string,
                failureDate: map[StorageStep.FailureDateField].flatMap { fileDateFormatter.date(from: $0) },
                leavesNoTrace: map[StorageStep.PrivacyModeField].map { StorageStep.ModesWithoutStorage.contains($0) } ?? false
            ))
        }
    }

    /// An app kill between writing a temporary file and renaming it leaves the temporary file:
    /// a complete one is put back under its final name and a damaged one is deleted,
    /// while one that can't be read now, e.g. before the first unlock, is tried again on the next read
    private final func recoverTemporaryFiles(in directory: URL) {
        if leftoverTemporaryFiles == nil {
            let temporaryPrefix = StorageStep.TemporaryFilenamePrefix + StorageStep.OfflineDataFilenamePrefix
            let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
            leftoverTemporaryFiles = Set(names.filter { $0.hasPrefix(temporaryPrefix) })
        }
        for name in leftoverTemporaryFiles ?? [] {
            let file = directory.appendingPathComponent(name)
            let finalURL = directory.appendingPathComponent(String(name.dropFirst(StorageStep.TemporaryFilenamePrefix.count)))
            switch decode(file) {
            case .unreadable where FileManager.default.fileExists(atPath: file.path):
                continue
            case .model where !FileManager.default.fileExists(atPath: finalURL.path):
                guard rename(file.path, finalURL.path) == 0 else {
                    continue
                }
            default:
                try? FileManager.default.removeItem(at: file)
            }
            leftoverTemporaryFiles?.remove(name)
        }
    }

    /// By file name, so that files that can't be read now are deleted too, and so are leftover temporary files,
    /// which the next read would otherwise put back
    final func deleteFiles(in directory: URL, expiredBefore limit: Date) {
        let prefixes = [StorageStep.OfflineDataFilenamePrefix, StorageStep.TemporaryFilenamePrefix + StorageStep.OfflineDataFilenamePrefix]
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        for f in files where prefixes.contains(where: { f.lastPathComponent.hasPrefix($0) }) && isExpired(f.absoluteString, limit: limit) {
            do {
                try FileManager.default.removeItem(at: f)
            } catch {
                print("PianoAnalytics: error on StorageStep.processDeleteOfflineData: \(error)")
            }
        }
    }

    // MARK: Step Implementation

    func processDeleteOfflineData(m: inout Model) {
        guard let documentsDirectory = getDocumentsDirectory() else {
            return
        }
        deleteFiles(in: documentsDirectory, expiredBefore: expiryDate(remainingDays: m.storageDaysRemaining))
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
        let storageMode = OfflineStorageMode.init(rawValue: conf.get(ConfigurationKey.OfflineStorageMode)) ?? OfflineStorageMode.Never
        let privacyMode = m.contextProperties[PA.PropertyName.Visitor.PrivacyMode]?.value as? String
        var names: [String] = []

        if let builtModel = m.builtModel {
            if let chunks = builtModel.chunks {
                names = chunks.compactMap { chunk in
                    var fields = [StorageStep.UriField: builtModel.uri, StorageStep.BodyField: chunk]
                    if let privacyMode = privacyMode, StorageStep.ModesWithoutStorage.contains(privacyMode) {
                        fields[StorageStep.PrivacyModeField] = privacyMode
                    }
                    guard let jsonData = PianoAnalyticsUtils.toJSONData(fields) else {
                        return nil
                    }
                    return self.storeData(String(decoding: jsonData, as: UTF8.self), encryptionMode: encryptionMode)
                }
            }
            
            if builtModel.mustBeSaved {
                return false
            }
        }

        /// Retrieve stored data
        m.storage = self.readData()
        m.newStorageKeys = Set(m.storage.keys.filter { key in names.contains { key.hasSuffix($0) } })
        if storageMode == OfflineStorageMode.Never {
            /// the files other calls stored stay stored until they are delivered
            m.newStorageKeys.forEach { m.storage[$0]?.memoryOnly = true }
        }
        return true
    }
}
