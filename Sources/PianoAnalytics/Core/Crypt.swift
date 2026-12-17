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

    // MARK: Package methods

    /// Without a usable key, e.g. while the keychain is locked or when a macOS app lacks the keychain entitlement,
    /// `ifCompatible` keeps the data as is and `force` gives nothing to store
    static func encrypt(data: String, encryptionMode: EncryptionMode) -> String? {
        if encryptionMode == EncryptionMode.None {
            return data
        }

        #if canImport(CryptoKit)
        if let key = getKey(), let sealedData = try? AES.GCM.seal(Data(data.utf8), using: key).combined {
            return sealedData.base64EncodedString()
        }
        #endif

        /// if force, we don't use original data
        return encryptionMode == EncryptionMode.IfCompatible ? data : nil
    }

    /// Data stored unencrypted comes back as is; nil when encrypted data can't be decrypted now
    static func decrypt(data: String) -> String? {
        #if canImport(CryptoKit)
        guard let decoded = Data(base64Encoded: data),
              let sealedBox = try? AES.GCM.SealedBox(combined: decoded) else {
            return data
        }
        guard let key = getKey(), let decrypted = try? AES.GCM.open(sealedBox, using: key) else {
            return nil
        }
        return String(data: decrypted, encoding: .utf8)
        #else
        return data
        #endif
    }

    // MARK: Private methods

    #if canImport(CryptoKit)
    /// nil when the keychain can't give a stored key: data encrypted with a key that is not stored can't be read later
    private static func getKey() -> SymmetricKey? {
        let query = [kSecClass: kSecClassGenericPassword,
                     kSecAttrAccount: Crypt.ACCOUNT,
                     kSecUseDataProtectionKeychain: true,
                     kSecReturnData: true] as [String: Any]

        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecSuccess {
            return (item as? Data).map { SymmetricKey(data: $0) }
        }
        guard status == errSecItemNotFound else {
            return nil
        }

        let key = SymmetricKey(size: .bits256)
        let attributes = [kSecClass: kSecClassGenericPassword,
                          kSecAttrAccount: Crypt.ACCOUNT,
                          kSecAttrAccessible: kSecAttrAccessibleAfterFirstUnlock,
                          kSecUseDataProtectionKeychain: true,
                          kSecValueData: key.withUnsafeBytes { Data($0) }] as [String: Any]

        switch SecItemAdd(attributes as CFDictionary, nil) {
        case errSecSuccess:
            return key
        case errSecDuplicateItem:
            /// stored meanwhile from another thread
            var stored: CFTypeRef?
            guard SecItemCopyMatching(query as CFDictionary, &stored) == errSecSuccess else {
                return nil
            }
            return (stored as? Data).map { SymmetricKey(data: $0) }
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
        return self.withUnsafeBytes { bytes in
            let cfdata = CFDataCreateWithBytesNoCopy(nil, bytes.baseAddress?.assumingMemoryBound(to: UInt8.self), bytes.count, kCFAllocatorNull)
            return ((cfdata as NSData?) as Data?) ?? Data()
        }
    }
}
#endif

#if canImport(CryptoKit)
@available(iOS 13.0, *)
@available(tvOS 13.0, *)
@available(watchOS 6, *)
@available(macOS 10.15, *)
private struct SymmetricKeyStore {

    /// Stores a CryptoKit key in the keychain as a generic password.
    func storeKey(_ key: SymmetricKey, account: String) -> SymmetricKey? {

        // Treat the key data as a generic password.
        let query = [kSecClass: kSecClassGenericPassword,
                     kSecAttrAccount: account,
                     kSecAttrAccessible: kSecAttrAccessibleAfterFirstUnlock,
                     kSecUseDataProtectionKeychain: true,
                     kSecValueData: key.rawRepresentation] as [String: Any]

        // Add the key data.
        _ = SecItemAdd(query as CFDictionary, nil)
        return readKey(account: account)
    }

    /// Reads a CryptoKit key from the keychain as a generic password.
    func readKey(account: String) -> SymmetricKey? {

        // Seek a generic password with the given account.
        let query = [kSecClass: kSecClassGenericPassword,
                     kSecAttrAccount: account,
                     kSecUseDataProtectionKeychain: true,
                     kSecReturnData: true] as [String: Any]

        // Find and cast the result as data.
        var item: CFTypeRef?
        if SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess {
            if let optData = item as? Data {
                return SymmetricKey(data: optData)
            }
        }

        return nil
    }
}
#endif
