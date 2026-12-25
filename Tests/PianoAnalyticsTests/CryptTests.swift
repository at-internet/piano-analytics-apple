//
//  CryptTests.swift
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

import XCTest
import CryptoKit
@testable import PianoAnalytics

class CryptTests: XCTestCase {

    private let data = "{\"uri\":\"https://collect.test/event\",\"body\":\"{\\\"events\\\":[]}\"}"

    func testEncryptionModes() {
        XCTAssertEqual(Crypt.encrypt(data: data, encryptionMode: .None), data)

        if let encrypted = Crypt.encrypt(data: data, encryptionMode: .Force) {
            /// the keychain gives a stored key: data is encrypted and reads back
            XCTAssertNotEqual(encrypted, data)
            XCTAssertEqual(Crypt.decrypt(data: encrypted), .data(data))
            XCTAssertNotEqual(Crypt.encrypt(data: data, encryptionMode: .IfCompatible), data)
        } else {
            /// no stored key, e.g. an unsigned macOS process: data is not encrypted with a key that would be lost
            XCTAssertEqual(Crypt.encrypt(data: data, encryptionMode: .IfCompatible), data)
        }
    }

    func testUnencryptedDataReadsBackAsIs() {
        /// stored with encryption off, or by SDK versions that did not encrypt on macOS
        XCTAssertEqual(Crypt.decrypt(data: data), .data(data))
    }

    func testDecryptionTellsWhetherDataCanBeReadLater() throws {
        let key = SymmetricKey(size: .bits256)
        let sealed = try XCTUnwrap(Crypt.seal(data, using: key))

        let other = SymmetricKey(size: .bits256)

        XCTAssertEqual(Crypt.decrypt(data: sealed, key: { key }, allKeys: { XCTFail("all keys asked for"); return nil }), .data(data))
        /// the keychain can't give the key now: the data may be read later
        XCTAssertEqual(Crypt.decrypt(data: sealed, key: { nil }, allKeys: { nil }), .keyUnavailable)
        XCTAssertEqual(Crypt.decrypt(data: sealed, key: { other }, allKeys: { nil }), .keyUnavailable)
        /// the app joined a keychain access group that has its own key
        XCTAssertEqual(Crypt.decrypt(data: sealed, key: { other }, allKeys: { [other, key] }), .data(data))
        /// the stored keys are other ones: the key of the data no longer exists
        XCTAssertEqual(Crypt.decrypt(data: sealed, key: { other }, allKeys: { [other, SymmetricKey(size: .bits256)] }), .undecryptable)
        /// unencrypted data does not need the keychain
        XCTAssertEqual(Crypt.decrypt(data: data, key: { XCTFail("key asked for"); return nil }, allKeys: { nil }), .data(data))
    }

    func testDataEncryptedByVersion32IsReadable() {
        /// made by the encryption code of 3.2 with this key
        let key = SymmetricKey(data: Data(0..<32))
        let sealed = "SO/lwFDSfYEv9/aMaHPvhH2vB1v2/mfweWfvS58krDtu0XbNP9BrZyf2224K0O59/KQifYUYeuP1AHVZ5HZS9yzCE4K4c67Q63jGQd1v5nNBc5eISiq4bBI="
        XCTAssertEqual(Crypt.decrypt(data: sealed, key: { key }, allKeys: { [key] }), .data(data))
    }
}
