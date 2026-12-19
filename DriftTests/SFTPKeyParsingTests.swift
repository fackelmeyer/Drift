//
//  SFTPKeyParsingTests.swift
//  DriftTests
//
//  Created by Jonas Fackelmeyer on 19.12.26.
//

import CryptoKit
import Foundation
import Testing
@testable import Drift

/// Keys are generated per test run instead of being checked in, so the repository never
/// contains private key material (not even throwaway fixtures).
struct SFTPKeyParsingTests {

    // MARK: - Fixtures

    /// Serialises an unencrypted key in the `openssh-key-v1` format written by `ssh-keygen`.
    private static func openSSHKey(type: String, publicBlob: [UInt8], privateFields: [[UInt8]]) -> String {
        let string: ([UInt8]) -> [UInt8] = lengthPrefixed
        let text: (String) -> [UInt8] = lengthPrefixed

        var privateSection: [UInt8] = [0x01, 0x02, 0x03, 0x04, 0x01, 0x02, 0x03, 0x04] // check ints
        privateSection += text(type)
        for field in privateFields { privateSection += string(field) }
        privateSection += text("") // comment
        var pad: UInt8 = 1
        while privateSection.count % 8 != 0 { privateSection.append(pad); pad += 1 }

        var body = Array("openssh-key-v1\0".utf8)
        body += text("none") + text("none") + text("")
        body += [0, 0, 0, 1]
        body += string(publicBlob)
        body += string(privateSection)

        let base64 = Data(body).base64EncodedString()
        let lines = stride(from: 0, to: base64.count, by: 70).map { offset -> String in
            let start = base64.index(base64.startIndex, offsetBy: offset)
            let end = base64.index(start, offsetBy: min(70, base64.count - offset))
            return String(base64[start..<end])
        }
        return (["-----BEGIN OPENSSH PRIVATE KEY-----"] + lines + ["-----END OPENSSH PRIVATE KEY-----", ""])
            .joined(separator: "\n")
    }

    /// SSH wire `string`: 32-bit big-endian length followed by the bytes.
    private static func lengthPrefixed(_ text: String) -> [UInt8] {
        lengthPrefixed(Array(text.utf8))
    }

    private static func lengthPrefixed(_ bytes: [UInt8]) -> [UInt8] {
        let n = UInt32(bytes.count)
        return [UInt8(n >> 24), UInt8(n >> 16 & 0xff), UInt8(n >> 8 & 0xff), UInt8(n & 0xff)] + bytes
    }

    private static func ed25519Key() -> String {
        let key = Curve25519.Signing.PrivateKey()
        let pub = Array(key.publicKey.rawRepresentation)
        return openSSHKey(
            type: "ssh-ed25519",
            publicBlob: lengthPrefixed("ssh-ed25519") + lengthPrefixed(pub),
            privateFields: [pub, Array(key.rawRepresentation) + pub]
        )
    }

    // MARK: - Tests

    @Test func `unencrypted OpenSSH ed25519 keys are accepted`() throws {
        let data = Data(Self.ed25519Key().utf8)
        _ = try SFTPService.authenticationMethod(for: .privateKey(data, passphrase: nil), username: "u")
    }

    @Test func `PEM EC keys are accepted`() throws {
        let pem = P256.Signing.PrivateKey().pemRepresentation
        _ = try SFTPService.authenticationMethod(for: .privateKey(Data(pem.utf8), passphrase: nil), username: "u")
    }

    @Test func `OpenSSH ECDSA keys explain how to convert them`() {
        let point = [UInt8](repeating: 4, count: 65)
        let key = Self.openSSHKey(
            type: "ecdsa-sha2-nistp256",
            publicBlob: Self.lengthPrefixed("ecdsa-sha2-nistp256") + Self.lengthPrefixed("nistp256") + Self.lengthPrefixed(point),
            privateFields: [Array("nistp256".utf8), point, [UInt8](repeating: 1, count: 32)]
        )
        #expect {
            _ = try SFTPService.authenticationMethod(for: .privateKey(Data(key.utf8), passphrase: nil), username: "u")
        } throws: { error in
            guard case let .invalidKey(message) = error as? SFTPServiceError else { return false }
            return message.contains("ssh-keygen -p -m PEM")
        }
    }

    @Test func `garbage is rejected with a clear error`() {
        #expect(throws: SFTPServiceError.self) {
            _ = try SFTPService.authenticationMethod(for: .privateKey(Data("not a key".utf8), passphrase: nil), username: "u")
        }
    }

    @Test func `host key mismatch error tells the user what to do`() {
        let message = SFTPServiceError.hostKeyMismatch(host: "srv", expected: "SHA256:a", presented: "SHA256:b")
            .localizedDescription
        #expect(message.contains("SHA256:a") && message.contains("SHA256:b") && message.contains("Reset Host Key"))
    }
}
