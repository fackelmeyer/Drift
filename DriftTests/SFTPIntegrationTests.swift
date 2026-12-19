//
//  SFTPIntegrationTests.swift
//  DriftTests
//
//  Created by Jonas Fackelmeyer on 19.12.26.
//

import CryptoKit
import Foundation
import Security
import Testing
@testable import Drift

/// Round trips against a real SSH server. Skipped unless the runner provides one:
///
///     TEST_RUNNER_DRIFT_SFTP_PORT=2222 \
///     TEST_RUNNER_DRIFT_SFTP_USER=$USER \
///     TEST_RUNNER_DRIFT_SFTP_KEY="$(base64 < throwaway_ed25519)" \
///     TEST_RUNNER_DRIFT_SFTP_DIR=/tmp/drift-sftp-it \
///     xcodebuild … test -only-testing:DriftTests/SFTPIntegrationTests
///
/// The server is expected on 127.0.0.1 and must accept the (throwaway, unencrypted) ed25519 key.
nonisolated enum SFTPTestServer {
    struct Configuration: Sendable {
        let port: Int
        let user: String
        let key: Data
        let remoteDirectory: String
        let rsaKey: Data?
    }

    static let configuration: Configuration? = {
        let env = ProcessInfo.processInfo.environment
        guard let port = env["DRIFT_SFTP_PORT"].flatMap(Int.init),
              let user = env["DRIFT_SFTP_USER"],
              let key = env["DRIFT_SFTP_KEY"].flatMap({ Data(base64Encoded: $0, options: .ignoreUnknownCharacters) }),
              let directory = env["DRIFT_SFTP_DIR"] else { return nil }
        let rsaKey = env["DRIFT_SFTP_RSA_KEY"].flatMap { Data(base64Encoded: $0, options: .ignoreUnknownCharacters) }
        return Configuration(port: port, user: user, key: key, remoteDirectory: directory, rsaKey: rsaKey)
    }()
}

@MainActor
@Suite(.enabled(if: SFTPTestServer.configuration != nil, "No SFTP test server configured"))
struct SFTPIntegrationTests {
    private func connectedService() async throws -> SFTPService {
        let config = try #require(SFTPTestServer.configuration)
        let connection = SFTPConnection(host: "127.0.0.1", port: config.port, username: config.user, authMethod: .privateKey)
        let service = SFTPService(connection: connection, knownHosts: KnownHostsStore(fileURL: nil))
        try await service.connect(.privateKey(config.key, passphrase: nil))
        return service
    }

    private func randomFile(bytes: Int) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("drift-it-\(UUID().uuidString)")
        var data = Data(count: bytes)
        if bytes > 0 {
            let status = data.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, bytes, $0.baseAddress!) }
            try #require(status == errSecSuccess)
        }
        try data.write(to: url)
        return url
    }

    private func digest(_ url: URL) throws -> SHA256.Digest {
        SHA256.hash(data: try Data(contentsOf: url))
    }

    @Test(arguments: [0, 1, 32 * 1024, 3 * 1024 * 1024 + 12_345])
    func `pipelined upload and download round trip byte for byte`(size: Int) async throws {
        let config = try #require(SFTPTestServer.configuration)
        let service = try await connectedService()
        let source = try randomFile(bytes: size)
        let target = FileManager.default.temporaryDirectory.appendingPathComponent("drift-it-\(UUID().uuidString)")
        defer {
            try? FileManager.default.removeItem(at: source)
            try? FileManager.default.removeItem(at: target)
        }
        // Nested folders that do not exist yet: the upload must create them.
        let remoteRoot = "\(config.remoteDirectory)/\(UUID().uuidString)"
        let remotePath = "\(remoteRoot)/nested/deep/file.bin"

        let uploadProgress = Locked<[Double]>([])
        try await service.upload(localURL: source, container: "", remotePath: remotePath) { value in
            uploadProgress.mutate { $0.append(value) }
        }
        let downloadProgress = Locked<[Double]>([])
        try await service.download(container: "", remotePath: remotePath, to: target) { value in
            downloadProgress.mutate { $0.append(value) }
        }

        #expect(try digest(target) == digest(source))
        #expect(uploadProgress.value.last == 1)
        #expect(downloadProgress.value.last == 1)
        #expect(uploadProgress.value == uploadProgress.value.sorted())

        try await service.deleteItem(container: "", path: remoteRoot, isDirectory: true)
        try await service.shutdown()
    }

    @Test func `report throughput for a 64 MiB file`() async throws {
        let config = try #require(SFTPTestServer.configuration)
        let service = try await connectedService()
        let source = try randomFile(bytes: 64 * 1024 * 1024)
        let target = FileManager.default.temporaryDirectory.appendingPathComponent("drift-it-\(UUID().uuidString)")
        defer {
            try? FileManager.default.removeItem(at: source)
            try? FileManager.default.removeItem(at: target)
        }
        let remoteRoot = "\(config.remoteDirectory)/\(UUID().uuidString)"
        let clock = ContinuousClock()
        let up = try await clock.measure {
            try await service.upload(localURL: source, container: "", remotePath: "\(remoteRoot)/big.bin", progress: nil)
        }
        let down = try await clock.measure {
            try await service.download(container: "", remotePath: "\(remoteRoot)/big.bin", to: target, progress: nil)
        }
        func rate(_ d: Duration) -> String {
            String(format: "%.1f MB/s", 64.0 * 1.048576 / (Double(d.components.seconds) + Double(d.components.attoseconds) / 1e18))
        }
        let report = "SFTP throughput: upload \(rate(up)), download \(rate(down))"
        print(report)
        try? report.write(to: FileManager.default.temporaryDirectory.appendingPathComponent("drift-sftp-throughput.txt"), atomically: true, encoding: .utf8)
        #expect(try digest(target) == digest(source))
        try await service.deleteItem(container: "", path: remoteRoot, isDirectory: true)
        try await service.shutdown()
    }

    /// OpenSSH 8.8+ refuses `ssh-rsa` (SHA-1) signatures, the only RSA scheme Citadel implements.
    @Test func `a rejected RSA key gets an actionable error`() async throws {
        let config = try #require(SFTPTestServer.configuration)
        let rsaKey = try #require(config.rsaKey, "Set TEST_RUNNER_DRIFT_SFTP_RSA_KEY to run this test")
        let connection = SFTPConnection(host: "127.0.0.1", port: config.port, username: config.user, authMethod: .privateKey)
        let service = SFTPService(connection: connection, knownHosts: KnownHostsStore(fileURL: nil))
        await #expect(throws: SFTPServiceError.rsaKeyRejected) {
            try await service.connect(.privateKey(rsaKey, passphrase: nil))
        }
    }

    @Test func `cancelling a download removes the partial file`() async throws {
        let config = try #require(SFTPTestServer.configuration)
        let service = try await connectedService()
        let source = try randomFile(bytes: 64 * 1024 * 1024)
        let target = FileManager.default.temporaryDirectory.appendingPathComponent("drift-it-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: source) }
        let remoteRoot = "\(config.remoteDirectory)/\(UUID().uuidString)"
        let remotePath = "\(remoteRoot)/big.bin"
        try await service.upload(localURL: source, container: "", remotePath: remotePath, progress: nil)

        let started = Gate()
        let task = Task {
            try await service.download(container: "", remotePath: remotePath, to: target) { _ in
                Task { await started.open() }
            }
        }
        await started.wait()
        task.cancel()
        // NIO may surface the cancellation as its own error type; any error is fine here.
        await #expect(throws: (any Error).self) { try await task.value }
        #expect(!FileManager.default.fileExists(atPath: target.path))

        try await service.deleteItem(container: "", path: remoteRoot, isDirectory: true)
        try await service.shutdown()
    }
}
