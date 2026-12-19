//
//  SFTPService.swift
//  Drift
//
//  Created by Jonas Fackelmeyer on 20.04.26.
//

import Foundation
@preconcurrency import Citadel
import Crypto
import NIOCore
import NIOFoundationCompat
import NIOSSH

// MARK: - SFTP Errors

enum SFTPServiceError: Error, LocalizedError, Equatable {
    case notConnected
    case operationNotSupported(String)
    case invalidKey(String)
    case hostKeyMismatch(host: String, expected: String, presented: String)
    /// Citadel signs RSA logins with SHA-1 (`ssh-rsa`), which OpenSSH 8.8+ rejects by default.
    case rsaKeyRejected

    var errorDescription: String? {
        switch self {
        case .notConnected:
            return "Not connected to SFTP server"
        case .operationNotSupported(let operation):
            return operation
        case .invalidKey(let message):
            return "Invalid private key: \(message)"
        case let .hostKeyMismatch(host, expected, presented):
            return """
            The host key of \(host) has changed. This can mean someone is intercepting the connection. \
            Expected \(expected), got \(presented). If the server was reinstalled, use "Reset Host Key" in the sidebar.
            """
        case .rsaKeyRejected:
            return """
            The server rejected the RSA key. Drift can only sign RSA logins with SHA-1 (ssh-rsa), which \
            OpenSSH 8.8 and later refuse. Use an Ed25519 key instead: ssh-keygen -t ed25519
            """
        }
    }
}

// MARK: - Authentication

enum SFTPAuthentication: Sendable {
    case password(String)
    case privateKey(Data, passphrase: String?)
}

// MARK: - SFTP Service

/// `SFTPFile` is not `Sendable`, but `read` and `write` only touch immutable state plus the
/// client's lock-protected request IDs and event-loop-confined response table, so concurrent
/// requests on one handle are safe. The handle is closed only after every request finished
/// (`withFile` closes it after its body, which awaits the whole task group).
private nonisolated struct ConcurrentFileHandle: @unchecked Sendable {
    let file: SFTPFile
}

actor SFTPService: RemoteFileService {
    private var client: SSHClient?
    private var sftpClient: SFTPClient?
    let connection: SFTPConnection
    private let knownHosts: KnownHostsStore

    /// Outcome of the host key check of the most recent `connect`, for display in the UI.
    private(set) var hostKeyOutcome: TrustOnFirstUseValidator.Outcome?

    /// 32 KiB is the read size every SFTP server must accept (draft-ietf-secsh-filexfer §3).
    private static let readChunkSize = 32 * 1024
    /// Citadel splits writes above 32 000 bytes into sequential requests (swift-nio-ssh #99);
    /// staying below keeps one request per write so they can be pipelined.
    private static let writeChunkSize = 32_000
    /// Outstanding requests per file. Throughput ≈ depth × chunk / RTT, so 64 × 32 KiB at 50 ms
    /// allows ~40 MB/s instead of ~0.6 MB/s with one request at a time. Same default as OpenSSH.
    private static let pipelineDepth = 64

    init(connection: SFTPConnection, knownHosts: KnownHostsStore = .shared) {
        self.connection = connection
        self.knownHosts = knownHosts
    }

    // MARK: - Connect

    func connect(_ authentication: SFTPAuthentication) async throws {
        let method = try Self.authenticationMethod(for: authentication, username: connection.username)
        let validator = TrustOnFirstUseValidator(host: connection.host, port: connection.port, store: knownHosts)

        let sshClient: SSHClient
        do {
            sshClient = try await SSHClient.connect(
                host: connection.host,
                port: connection.port,
                authenticationMethod: method,
                hostKeyValidator: .custom(validator),
                // `.always` retries in an unbounded loop without backoff when the host is
                // unreachable; one attempt per drop plus `activeSFTP()` covers idle disconnects.
                reconnect: .once
            )
        } catch {
            hostKeyOutcome = validator.outcome
            if case let .mismatch(expected, presented) = validator.outcome {
                throw SFTPServiceError.hostKeyMismatch(host: connection.host, expected: expected, presented: presented)
            }
            if Self.isRSAKey(authentication), let clientError = error as? SSHClientError,
               case .allAuthenticationOptionsFailed = clientError {
                throw SFTPServiceError.rsaKeyRejected
            }
            throw error
        }
        hostKeyOutcome = validator.outcome

        do {
            let sftp = try await sshClient.openSFTP()
            client = sshClient
            sftpClient = sftp
        } catch {
            try? await sshClient.close()
            throw error
        }
    }

    /// Returns a live SFTP channel, reopening it on the existing SSH session if the server
    /// closed only the channel (common after long idle periods).
    private func activeSFTP() async throws -> SFTPClient {
        if let sftpClient, sftpClient.isActive {
            return sftpClient
        }
        guard let client, client.isConnected else {
            throw SFTPServiceError.notConnected
        }
        let reopened = try await client.openSFTP()
        sftpClient = reopened
        return reopened
    }

    // MARK: - Key Parsing

    static func authenticationMethod(for authentication: SFTPAuthentication, username: String) throws -> SSHAuthenticationMethod {
        switch authentication {
        case .password(let password):
            return .passwordBased(username: username, password: password)
        case let .privateKey(data, passphrase):
            guard let keyString = String(data: data, encoding: .utf8) else {
                throw SFTPServiceError.invalidKey("The file is not a text-based private key")
            }
            return try privateKeyMethod(keyString: keyString, passphrase: passphrase, username: username)
        }
    }

    static func isRSAKey(_ authentication: SFTPAuthentication) -> Bool {
        guard case let .privateKey(data, _) = authentication,
              let keyString = String(data: data, encoding: .utf8) else { return false }
        if keyString.contains("BEGIN RSA PRIVATE KEY") { return true }
        guard keyString.contains("BEGIN OPENSSH PRIVATE KEY") else { return false }
        return (try? SSHKeyDetection.detectPrivateKeyType(from: keyString))?.rawValue == "ssh-rsa"
    }

    private static func privateKeyMethod(keyString: String, passphrase: String?, username: String) throws -> SSHAuthenticationMethod {
        let decryptionKey = passphrase.flatMap { $0.isEmpty ? nil : Data($0.utf8) }

        if keyString.contains("BEGIN OPENSSH PRIVATE KEY") {
            let keyType: SSHKeyType
            do {
                keyType = try SSHKeyDetection.detectPrivateKeyType(from: keyString)
            } catch {
                throw SFTPServiceError.invalidKey("Unrecognised OpenSSH key")
            }
            do {
                switch keyType.rawValue {
                case "ssh-ed25519":
                    let key = try Curve25519.Signing.PrivateKey(sshEd25519: keyString, decryptionKey: decryptionKey)
                    return .ed25519(username: username, privateKey: key)
                case "ssh-rsa":
                    let key = try Insecure.RSA.PrivateKey(sshRsa: keyString, decryptionKey: decryptionKey)
                    return .rsa(username: username, privateKey: key)
                default:
                    throw SFTPServiceError.invalidKey(
                        "\(keyType) keys in OpenSSH format are not supported. Convert with: ssh-keygen -p -m PEM -f <keyfile>"
                    )
                }
            } catch let error as SFTPServiceError {
                throw error
            } catch {
                let description = String(describing: error)
                if description.contains("missingDecryptionKey") {
                    throw SFTPServiceError.invalidKey("The key is passphrase-protected. Enter its passphrase.")
                }
                throw SFTPServiceError.invalidKey("Could not decrypt the key. Check the passphrase.")
            }
        }

        if keyString.contains("BEGIN EC PRIVATE KEY") || keyString.contains("BEGIN PRIVATE KEY") {
            if let key = try? P256.Signing.PrivateKey(pemRepresentation: keyString) {
                return .p256(username: username, privateKey: key)
            }
            if let key = try? P384.Signing.PrivateKey(pemRepresentation: keyString) {
                return .p384(username: username, privateKey: key)
            }
            if let key = try? P521.Signing.PrivateKey(pemRepresentation: keyString) {
                return .p521(username: username, privateKey: key)
            }
            throw SFTPServiceError.invalidKey("Unsupported or encrypted PEM key. Supported: unencrypted EC (P-256/P-384/P-521)")
        }

        throw SFTPServiceError.invalidKey(
            "Unsupported key format. Supported: OpenSSH Ed25519/RSA (optionally with passphrase) and PEM EC keys"
        )
    }

    // MARK: - Error Descriptions

    static func describeError(_ error: Error) -> String {
        if let sftpError = error as? SFTPServiceError {
            return sftpError.localizedDescription
        }
        if let clientError = error as? SSHClientError {
            switch clientError {
            case .allAuthenticationOptionsFailed,
                 .unsupportedPasswordAuthentication,
                 .unsupportedPrivateKeyAuthentication,
                 .unsupportedHostBasedAuthentication:
                return "Authentication failed — check username and credentials"
            case .channelCreationFailed:
                return "The server refused to open an SFTP channel — it may limit concurrent sessions"
            }
        }
        if let sftpStatus = error as? SFTPMessage.Status {
            return "Server error: \(sftpStatus.message)"
        }
        if let channelError = error as? ChannelError, channelError == .ioOnClosedChannel || channelError == .alreadyClosed {
            return "SSH connection lost — reconnect and try again"
        }

        let description = String(describing: error)
        if description.contains("NIOConnectionError") || description.contains("connectTimeout") {
            if description.contains("refused") || description.contains("ECONNREFUSED") {
                return "Connection refused — check host and port"
            }
            if description.contains("timeout") || description.contains("ETIMEDOUT") {
                return "Connection timed out — host may be unreachable"
            }
            return "Could not connect to server — verify host, port, and network access"
        }
        if description.contains("tcpShutdown") {
            return "SSH connection lost — server closed the connection"
        }
        return error.localizedDescription
    }

    // MARK: - Listing

    func listContainers() async throws -> [RemoteItem] {
        let homePath = connection.initialDirectory ?? "/"
        return [RemoteItem(
            id: homePath,
            name: homePath == "/" ? "Root" : RemotePath.lastSegment(of: homePath),
            kind: .bucket,
            size: nil,
            lastModified: nil,
            storageClass: nil,
            contentType: nil
        )]
    }

    func listItems(container: String, path: String?) async throws -> [RemoteItem] {
        let sftp = try await activeSFTP()
        let directory = path ?? container
        let entries = try await sftp.listDirectory(atPath: directory)

        return entries.flatMap { name in
            name.components.compactMap { component in
                let filename = component.filename
                guard filename != "." && filename != ".." else { return nil }
                let fullPath = RemotePath.joinSFTP(directory, filename)
                let isDirectory = Self.isDirectory(component.attributes)
                return RemoteItem(
                    id: isDirectory ? fullPath + "/" : fullPath,
                    name: filename,
                    kind: isDirectory ? .folder : .file,
                    size: component.attributes.size.map { Int64(clamping: $0) },
                    lastModified: component.attributes.accessModificationTime?.modificationTime,
                    storageClass: nil,
                    contentType: nil,
                    permissions: component.attributes.permissions
                )
            }
        }
    }

    func listAllFiles(container: String, path: String) async throws -> [RemoteItem] {
        let sftp = try await activeSFTP()
        return try await collectFiles(sftp: sftp, path: path)
    }

    // MARK: - Transfer

    /// Streams in fixed-size chunks, so memory stays bounded (depth × chunk) for any file size.
    /// Pipelined upload: up to `pipelineDepth` write requests are in flight at once, like
    /// OpenSSH's `sftp -R 64`. Missing parent directories are created first.
    nonisolated func upload(
        localURL: URL,
        container: String,
        remotePath: String,
        progress: (@Sendable (Double) -> Void)?
    ) async throws {
        let sftp = try await activeSFTP()
        try await Self.createParentDirectories(of: remotePath, using: sftp)

        let reader = try FileHandle(forReadingFrom: localURL)
        defer { try? reader.close() }
        let totalSize = (try? reader.seekToEnd()) ?? 0
        try reader.seek(toOffset: 0)

        try await sftp.withFile(filePath: remotePath, flags: [.create, .write, .truncate]) { file in
            let handle = ConcurrentFileHandle(file: file)
            try await withThrowingTaskGroup(of: Int.self) { group in
                var nextOffset: UInt64 = 0
                var sent: UInt64 = 0
                var inFlight = 0
                var reachedEnd = false

                while true {
                    while !reachedEnd && inFlight < Self.pipelineDepth {
                        try Task.checkCancellation()
                        guard let data = try reader.read(upToCount: Self.writeChunkSize), !data.isEmpty else {
                            reachedEnd = true
                            break
                        }
                        let offset = nextOffset
                        nextOffset += UInt64(data.count)
                        group.addTask {
                            try await handle.file.write(ByteBuffer(data: data), at: offset)
                            return data.count
                        }
                        inFlight += 1
                    }
                    guard let written = try await group.next() else { break }
                    inFlight -= 1
                    sent += UInt64(written)
                    if totalSize > 0 {
                        progress?(min(1, Double(sent) / Double(totalSize)))
                    }
                }
            }
        }
        progress?(1)
    }

    /// Pipelined download: the expected size is split into chunks that are requested
    /// concurrently and written at their offsets. Short reads are completed and a file that grew
    /// since `stat` is read to its end. A failed or cancelled download removes the partial file.
    nonisolated func download(
        container: String,
        remotePath: String,
        to localURL: URL,
        progress: (@Sendable (Double) -> Void)?
    ) async throws {
        let sftp = try await activeSFTP()
        let expectedSize = try await sftp.getAttributes(at: remotePath).size ?? 0

        guard FileManager.default.createFile(atPath: localURL.path, contents: nil) else {
            throw CocoaError(.fileWriteNoPermission, userInfo: [NSFilePathErrorKey: localURL.path])
        }
        let writer: FileHandle
        do {
            writer = try FileHandle(forWritingTo: localURL)
        } catch {
            try? FileManager.default.removeItem(at: localURL)
            throw error
        }

        do {
            try await sftp.withFile(filePath: remotePath, flags: .read) { file in
                let handle = ConcurrentFileHandle(file: file)
                let chunk = UInt64(Self.readChunkSize)
                var received: UInt64 = 0

                func store(_ buffer: ByteBuffer, at offset: UInt64) throws {
                    try writer.seek(toOffset: offset)
                    try writer.write(contentsOf: buffer.readableBytesView)
                    received += UInt64(buffer.readableBytes)
                    if expectedSize > 0 {
                        progress?(min(1, Double(received) / Double(expectedSize)))
                    }
                }

                var nextOffset: UInt64 = 0
                try await withThrowingTaskGroup(of: (UInt64, ByteBuffer).self) { group in
                    var inFlight = 0
                    while true {
                        while inFlight < Self.pipelineDepth && nextOffset < expectedSize {
                            let offset = nextOffset
                            let length = UInt32(min(chunk, expectedSize - offset))
                            nextOffset += UInt64(length)
                            group.addTask {
                                (offset, try await Self.readFully(handle, from: offset, length: length))
                            }
                            inFlight += 1
                        }
                        guard let (offset, buffer) = try await group.next() else { break }
                        inFlight -= 1
                        try Task.checkCancellation()
                        try store(buffer, at: offset)
                    }
                }

                // The file may have grown since `stat`; read whatever follows sequentially.
                var tailOffset = nextOffset
                while true {
                    try Task.checkCancellation()
                    let buffer = try await handle.file.read(from: tailOffset, length: UInt32(chunk))
                    guard buffer.readableBytes > 0 else { break }
                    try store(buffer, at: tailOffset)
                    tailOffset += UInt64(buffer.readableBytes)
                }
            }
            try writer.close()
        } catch {
            try? writer.close()
            try? FileManager.default.removeItem(at: localURL)
            throw error
        }
        progress?(1)
    }

    /// SFTP servers may return fewer bytes than requested before EOF; keep reading the rest.
    private static func readFully(_ handle: ConcurrentFileHandle, from offset: UInt64, length: UInt32) async throws -> ByteBuffer {
        var result = try await handle.file.read(from: offset, length: length)
        while result.readableBytes < Int(length) {
            try Task.checkCancellation()
            var rest = try await handle.file.read(
                from: offset + UInt64(result.readableBytes),
                length: length - UInt32(result.readableBytes)
            )
            guard rest.readableBytes > 0 else { break }   // EOF: the file shrank
            result.writeBuffer(&rest)
        }
        return result
    }

    /// `mkdir -p` for the parent of `remotePath`. Concurrent uploads may race to create the same
    /// folder, so a failed `mkdir` only counts if the folder still does not exist afterwards.
    private static func createParentDirectories(of remotePath: String, using sftp: SFTPClient) async throws {
        let components = remotePath.split(separator: "/", omittingEmptySubsequences: true).dropLast()
        guard !components.isEmpty else { return }

        var missing: [String] = []
        var path = remotePath.hasPrefix("/") ? "" : "."
        var paths: [String] = []
        for component in components {
            path += "/" + component
            paths.append(path)
        }
        // Walk up until an existing folder is found; usually the immediate parent exists.
        for candidate in paths.reversed() {
            if (try? await sftp.getAttributes(at: candidate)) != nil { break }
            missing.insert(candidate, at: 0)
        }
        for directory in missing {
            do {
                try await sftp.createDirectory(atPath: directory)
            } catch {
                guard (try? await sftp.getAttributes(at: directory)) != nil else { throw error }
            }
        }
    }

    // MARK: - File Operations

    func deleteItem(container: String, path: String, isDirectory: Bool) async throws {
        let sftp = try await activeSFTP()
        if isDirectory {
            try await recursiveDelete(sftp: sftp, path: path)
        } else {
            try await sftp.remove(at: path)
        }
    }

    func createFolder(container: String, path: String) async throws {
        let sftp = try await activeSFTP()
        try await sftp.createDirectory(atPath: Self.trimmingTrailingSlash(path))
    }

    func renameItem(container: String, oldPath: String, newPath: String, isDirectory: Bool) async throws {
        let sftp = try await activeSFTP()
        try await sftp.rename(at: Self.trimmingTrailingSlash(oldPath), to: Self.trimmingTrailingSlash(newPath))
    }

    func copyItem(
        sourceContainer: String,
        sourcePath: String,
        destinationContainer: String,
        destinationPath: String,
        isDirectory: Bool
    ) async throws {
        throw SFTPServiceError.operationNotSupported("Server-side copy is not supported over SFTP")
    }

    func shutdown() async throws {
        let sshClient = client
        sftpClient = nil
        client = nil
        try await sshClient?.close()
    }

    // MARK: - Private Helpers

    private static func isDirectory(_ attributes: SFTPFileAttributes) -> Bool {
        attributes.permissions.map { ($0 & 0o170000) == 0o040000 } ?? false
    }

    private static func trimmingTrailingSlash(_ path: String) -> String {
        path.count > 1 && path.hasSuffix("/") ? String(path.dropLast()) : path
    }

    /// Symlinks are reported as files (their mode is `S_IFLNK`), so link cycles cannot recurse forever.
    private func collectFiles(sftp: SFTPClient, path: String) async throws -> [RemoteItem] {
        let directory = Self.trimmingTrailingSlash(path)
        var result: [RemoteItem] = []

        for name in try await sftp.listDirectory(atPath: directory) {
            for component in name.components where component.filename != "." && component.filename != ".." {
                try Task.checkCancellation()
                let childPath = RemotePath.joinSFTP(directory, component.filename)
                if Self.isDirectory(component.attributes) {
                    result.append(contentsOf: try await collectFiles(sftp: sftp, path: childPath))
                } else {
                    result.append(RemoteItem(
                        id: childPath,
                        name: component.filename,
                        kind: .file,
                        size: component.attributes.size.map { Int64(clamping: $0) },
                        lastModified: component.attributes.accessModificationTime?.modificationTime,
                        storageClass: nil,
                        contentType: nil,
                        permissions: component.attributes.permissions
                    ))
                }
            }
        }
        return result
    }

    private func recursiveDelete(sftp: SFTPClient, path: String) async throws {
        let directory = Self.trimmingTrailingSlash(path)
        for name in try await sftp.listDirectory(atPath: directory) {
            for component in name.components where component.filename != "." && component.filename != ".." {
                let childPath = RemotePath.joinSFTP(directory, component.filename)
                if Self.isDirectory(component.attributes) {
                    try await recursiveDelete(sftp: sftp, path: childPath)
                } else {
                    try await sftp.remove(at: childPath)
                }
            }
        }
        try await sftp.rmdir(at: directory)
    }
}
