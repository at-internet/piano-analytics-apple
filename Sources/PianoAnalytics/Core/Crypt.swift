//
//  Crypt.swift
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
#if canImport(CryptoKit)
import CryptoKit
#endif

final class Crypt {

    // MARK: Constructors

    private init() {

    }

    // MARK: Constants

    private static let ACCOUNT = "pa.encryption.key"

    // MARK: Keychain state

    private static let keychainLock = NSLock()
    /// The process can't store a key, as a macOS app without the keychain entitlement: no need to ask again.
    /// Never set on other platforms, where apps have the entitlement: if the error came up there, it could be a passing one
    private static var keychainUnusable = false

    /// Stored data, as read now
    enum Decrypted: Equatable {
        case data(String)
        /// Encrypted, and the keychain can't give the key now, e.g. before the first unlock: may be read later
        case keyUnavailable
        /// Encrypted with a key that no longer exists, or damaged: can never be read
        case undecryptable
    }

    // MARK: Package methods

    /// Without a usable key, e.g. while the keychain is locked or when a macOS app lacks the keychain entitlement,
    /// `ifCompatible` keeps the data as is and `force` gives nothing to store
    static func encrypt(data: String, encryptionMode: EncryptionMode) -> String? {
        if encryptionMode == EncryptionMode.None {
            return data
        }

        #if canImport(CryptoKit)
        if let key = getKey(), let sealed = seal(data, using: key) {
            return sealed
        }
        #endif

        /// if force, we don't use original data
        return encryptionMode == EncryptionMode.IfCompatible ? data : nil
    }

    /// Data stored unencrypted comes back as is
    static func decrypt(data: String) -> Decrypted {
        #if canImport(CryptoKit)
        return decrypt(data: data, key: getKey, allKeys: getAllKeys)
        #else
        return .data(data)
        #endif
    }

    #if canImport(CryptoKit)
    static func seal(_ data: String, using key: SymmetricKey) -> String? {
        return (try? AES.GCM.seal(Data(data.utf8), using: key).combined)?.base64EncodedString()
    }

    /// The keys are asked for only when the data is encrypted
    /// - Parameter key: the key new data is encrypted with
    /// - Parameter allKeys: every stored key. An app that joins a keychain access group may find a second one there
    static func decrypt(data: String, key: () -> SymmetricKey?, allKeys: () -> [SymmetricKey]?) -> Decrypted {
        guard let decoded = Data(base64Encoded: data),
              let sealedBox = try? AES.GCM.SealedBox(combined: decoded) else {
            return .data(data)
        }
        guard let key = key() else {
            return .keyUnavailable
        }
        if let string = open(sealedBox, using: key) {
            return .data(string)
        }
        guard let keys = allKeys() else {
            return .keyUnavailable
        }
        /// when no stored key opens it, it can never be read
        return keys.lazy.compactMap { open(sealedBox, using: $0) }.first.map { .data($0) } ?? .undecryptable
    }

    private static func open(_ sealedBox: AES.GCM.SealedBox, using key: SymmetricKey) -> String? {
        return (try? AES.GCM.open(sealedBox, using: key)).flatMap { String(data: $0, encoding: .utf8) }
    }
    #endif

    // MARK: Private methods

    #if canImport(CryptoKit)
    private static var keyQuery: [CFString: Any] {
        return [kSecClass: kSecClassGenericPassword,
                kSecAttrAccount: Crypt.ACCOUNT,
                kSecUseDataProtectionKeychain: true,
                kSecReturnData: true]
    }

    /// The entitlement can't appear while the process runs
    private static func keychainLacksEntitlement() {
        #if os(macOS)
        keychainUnusable = true
        #endif
    }

    /// nil when the keychain can't give them
    private static func getAllKeys() -> [SymmetricKey]? {
        var items: CFTypeRef?
        let query = keyQuery.merging([kSecMatchLimit: kSecMatchLimitAll]) { _, new in new }
        guard SecItemCopyMatching(query as CFDictionary, &items) == errSecSuccess else {
            return nil
        }
        return (items as? [Data])?.map { SymmetricKey(data: $0) }
    }

    /// nil when the keychain can't give a stored key: data encrypted with a key that is not stored can't be read later.
    /// The key is read each time, so that a key deleted from the keychain by the app is not used any more
    private static func getKey() -> SymmetricKey? {
        keychainLock.lock()
        defer { keychainLock.unlock() }
        if keychainUnusable {
            return nil
        }

        var item: CFTypeRef?
        let status = SecItemCopyMatching(keyQuery as CFDictionary, &item)
        if status == errSecSuccess {
            return (item as? Data).map { SymmetricKey(data: $0) }
        }
        guard status == errSecItemNotFound else {
            if status == errSecMissingEntitlement {
                keychainLacksEntitlement()
            }
            return nil
        }

        let key = SymmetricKey(size: .bits256)
        let attributes = [kSecClass: kSecClassGenericPassword,
                          kSecAttrAccount: Crypt.ACCOUNT,
                          kSecAttrAccessible: kSecAttrAccessibleAfterFirstUnlock,
                          kSecUseDataProtectionKeychain: true,
                          kSecValueData: key.rawRepresentation] as [String: Any]

        switch SecItemAdd(attributes as CFDictionary, nil) {
        case errSecSuccess:
            return key
        case errSecDuplicateItem:
            /// stored meanwhile by another process sharing the keychain
            var stored: CFTypeRef?
            guard SecItemCopyMatching(keyQuery as CFDictionary, &stored) == errSecSuccess else {
                return nil
            }
            return (stored as? Data).map { SymmetricKey(data: $0) }
        case errSecMissingEntitlement:
            keychainLacksEntitlement()
            return nil
        default:
            return nil
        }
    }
    #endif
}

#if canImport(CryptoKit)
@available(iOS 13.0, *)
@available(tvOS 13.0, *)
@available(watchOS 6, *)
@available(macOS 10.15, *)
extension SymmetricKey {

    public var description: String {
        return self.rawRepresentation.withUnsafeBytes { bytes in
            return "Key representation contains \(bytes.count) bytes."
        }
    }

    var rawRepresentation: Data {
        return self.withUnsafeBytes { Data($0) }
    }
}
#endif
