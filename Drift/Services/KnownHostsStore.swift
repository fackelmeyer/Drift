//
//  KnownHostsStore.swift
//  Drift
//
//  Created by Jonas Fackelmeyer on 19.12.26.
//

import CryptoKit
import Foundation
import NIOCore
import NIOSSH
import os
import Synchronization

// MARK: - Known Hosts Store

/// Persists trusted SSH host keys per `host:port`, like OpenSSH's `known_hosts`.
///
/// Policy is OpenSSH's `StrictHostKeyChecking=accept-new`: an unknown host is trusted on first
/// use and remembered; a known host presenting a different key is rejected, because that is
/// exactly what a man-in-the-middle looks like.
///
/// Thread-safe: host key validation runs on a SwiftNIO event loop, not the main actor.
nonisolated final class KnownHostsStore: Sendable {
    static let shared = KnownHostsStore(fileURL: AppPaths.supportFile("known_hosts.json"))

    private let fileURL: URL?
    private let entries: Mutex<[String: String]>
    private static let logger = os.Logger(subsystem: AppPaths.logSubsystem, category: "KnownHosts")

    /// - Parameter fileURL: Where to persist entries; `nil` keeps them in memory (tests).
    init(fileURL: URL?) {
        self.fileURL = fileURL
        var loaded: [String: String] = [:]
        if let fileURL, let data = try? Data(contentsOf: fileURL) {
            do {
                loaded = try JSONDecoder().decode([String: String].self, from: data)
            } catch {
                Self.logger.error("Could not read known hosts: \(error.localizedDescription, privacy: .public)")
            }
        }
        self.entries = Mutex(loaded)
    }

    static func hostID(host: String, port: Int) -> String {
        "\(host.lowercased()):\(port)"
    }

    /// The trusted key for a host in OpenSSH public key format, if any.
    func trustedKey(host: String, port: Int) -> String? {
        entries.withLock { $0[Self.hostID(host: host, port: port)] }
    }

    func trust(_ openSSHKey: String, host: String, port: Int) {
        let snapshot = entries.withLock { entries in
            entries[Self.hostID(host: host, port: port)] = openSSHKey
            return entries
        }
        persist(snapshot)
    }

    /// Forgets the key so the next connection trusts whatever the server presents.
    func forget(host: String, port: Int) {
        let snapshot = entries.withLock { entries in
            entries.removeValue(forKey: Self.hostID(host: host, port: port))
            return entries
        }
        persist(snapshot)
    }

    private func persist(_ snapshot: [String: String]) {
        guard let fileURL else { return }
        do {
            let data = try JSONEncoder().encode(snapshot)
            try data.write(to: fileURL, options: [.atomic])
        } catch {
            Self.logger.error("Could not save known hosts: \(error.localizedDescription, privacy: .public)")
        }
    }

    // MARK: - Fingerprints

    /// OpenSSH-style fingerprint (`SHA256:…`) of a key in OpenSSH public key format.
    static func fingerprint(ofOpenSSHKey key: String) -> String {
        let parts = key.split(separator: " ")
        guard parts.count >= 2, let blob = Data(base64Encoded: String(parts[1])) else { return key }
        let digest = Data(SHA256.hash(data: blob)).base64EncodedString()
        return "SHA256:" + digest.replacingOccurrences(of: "=", with: "")
    }
}

// MARK: - Host Key Validator

/// Validates a server's host key against `KnownHostsStore` (trust on first use) and records
/// the outcome so the caller can turn a rejection into a precise error message.
nonisolated final class TrustOnFirstUseValidator: NIOSSHClientServerAuthenticationDelegate, Sendable {
    enum Outcome: Equatable, Sendable {
        case matched
        case trustedNewHost(fingerprint: String)
        case mismatch(expected: String, presented: String)
    }

    struct HostKeyMismatch: Error {}

    private let host: String
    private let port: Int
    private let store: KnownHostsStore
    private let recordedOutcome = Mutex<Outcome?>(nil)

    init(host: String, port: Int, store: KnownHostsStore = .shared) {
        self.host = host
        self.port = port
        self.store = store
    }

    var outcome: Outcome? { recordedOutcome.withLock { $0 } }

    func validateHostKey(hostKey: NIOSSHPublicKey, validationCompletePromise: EventLoopPromise<Void>) {
        let presented = String(openSSHPublicKey: hostKey)
        let result = evaluate(presentedKey: presented)
        recordedOutcome.withLock { $0 = result }
        switch result {
        case .matched, .trustedNewHost:
            validationCompletePromise.succeed(())
        case .mismatch:
            validationCompletePromise.fail(HostKeyMismatch())
        }
    }

    /// Decision logic, separated from NIO types so it can be unit-tested.
    func evaluate(presentedKey: String) -> Outcome {
        guard let known = store.trustedKey(host: host, port: port) else {
            store.trust(presentedKey, host: host, port: port)
            return .trustedNewHost(fingerprint: KnownHostsStore.fingerprint(ofOpenSSHKey: presentedKey))
        }
        if known == presentedKey {
            return .matched
        }
        return .mismatch(
            expected: KnownHostsStore.fingerprint(ofOpenSSHKey: known),
            presented: KnownHostsStore.fingerprint(ofOpenSSHKey: presentedKey)
        )
    }
}
