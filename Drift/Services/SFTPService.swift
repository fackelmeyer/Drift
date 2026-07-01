//
//  SFTPService.swift
//  Drift
//
//  Created by Jonas Fackelmeyer on 20.04.26.
//

import Foundation
import Citadel
import Crypto
import NIO
import NIOFoundationCompat
import NIOSSH

// MARK: - SFTP Errors

enum SFTPServiceError: Error, LocalizedError {
    case notConnected
    case operationNotSupported(String)
    case authenticationFailed(String)
    case invalidKey(String)
    case hostKeyMismatch(String)

    var errorDescription: String? {
        switch self {
        case .notConnected: return "Not connected to SFTP server"
        case .operationNotSupported(let op): return op
        case .authenticationFailed(let msg): return "Authentication failed: \(msg)"
        case .invalidKey(let msg): return "Invalid private key: \(msg)"
        case .hostKeyMismatch(let msg): return msg
        }
    }
}

// MARK: - Concurrency Helper

/// Wraps a Citadel `SFTPFile` so a single open handle can be shared across concurrent
/// child tasks during a pipelined transfer. This is safe: `SFTPFile` only reads immutable
/// state (`handle`/`path`) and forwards to the `Sendable` `SFTPClient`, which allocates
/// request IDs atomically and matches responses by ID (no per-file lock). We never call
/// `close()` while requests are in flight, so the mutable `isActive` flag stays stable.
private struct SendableFile: @unchecked Sendable {
    let value: SFTPFile
    init(_ value: SFTPFile) { self.value = value }
}

// MARK: - SFTP Service

actor SFTPService: RemoteFileService {
    private var client: SSHClient?
    private var sftpClient: SFTPClient?
    private var keepaliveTask: Task<Void, Never>?
    let connection: SFTPConnection

    init(connection: SFTPConnection) {
        self.connection = connection
    }

    // MARK: - Connect

    private static let connectTimeout: TimeAmount = .seconds(15)

    // MARK: - Transfer tuning

    /// SFTP data-packet payload size. Citadel slices writes at 32_000 bytes
    /// (swift-nio-ssh #99), so a 32_000-byte chunk maps to exactly one round-trip.
    private static let sftpChunkSize = 32_000
    /// Number of READ/WRITE requests kept in flight per transfer (sliding window).
    /// Mirrors OpenSSH sftp (DEFAULT_NUM_REQUESTS); caps peak in-flight memory near ~1 MiB/transfer.
    private static let pipelineWindow = 32

    private var hostKeyValidator: SSHHostKeyValidator {
        .custom(TOFUHostKeyValidator(host: connection.host, port: connection.port))
    }

    func connect(password: String) async throws {
        self.client = try await SSHClient.connect(
            host: connection.host,
            port: connection.port,
            authenticationMethod: .passwordBased(
                username: connection.username,
                password: password
            ),
            hostKeyValidator: hostKeyValidator,
            reconnect: .always,
            connectTimeout: Self.connectTimeout
        )
        self.sftpClient = try await client!.openSFTP()
        afterConnect()
    }

    func connect(privateKeyData: Data, passphrase: String?) async throws {
        guard let keyString = String(data: privateKeyData, encoding: .utf8) else {
            throw SFTPServiceError.invalidKey("Could not read private key data")
        }

        let authMethod: SSHAuthenticationMethod

        if keyString.contains("OPENSSH PRIVATE KEY") {
            authMethod = try parseOpenSSHKey(keyString, username: connection.username)
        } else if keyString.contains("EC PRIVATE KEY") || keyString.contains("BEGIN PRIVATE KEY") {
            if let key = try? P256.Signing.PrivateKey(pemRepresentation: keyString) {
                authMethod = .p256(username: connection.username, privateKey: key)
            } else if let key = try? P384.Signing.PrivateKey(pemRepresentation: keyString) {
                authMethod = .p384(username: connection.username, privateKey: key)
            } else if let key = try? P521.Signing.PrivateKey(pemRepresentation: keyString) {
                authMethod = .p521(username: connection.username, privateKey: key)
            } else {
                throw SFTPServiceError.invalidKey("Unsupported EC key type")
            }
        } else {
            throw SFTPServiceError.invalidKey(
                "Unsupported private key format. Supported: OpenSSH (Ed25519), EC PEM (P-256/P-384/P-521)"
            )
        }

        self.client = try await SSHClient.connect(
            host: connection.host,
            port: connection.port,
            authenticationMethod: authMethod,
            hostKeyValidator: hostKeyValidator,
            reconnect: .always,
            connectTimeout: Self.connectTimeout
        )
        self.sftpClient = try await client!.openSFTP()
        afterConnect()
    }

    /// Removes the stored host key for a connection, allowing fresh TOFU on next connect.
    static func clearKnownHostKey(host: String, port: Int) {
        KnownHostsStore.shared.remove(hostID: "\(host):\(port)")
    }

    // MARK: - RemoteFileService Conformance

    static func describeError(_ error: Error) -> String {
        if let sftpError = error as? SFTPServiceError {
            return sftpError.localizedDescription
        }

        // Typed Citadel SFTP operation errors (thrown by read/write/list/stat/rename/…).
        // Handled before string-matching so we report the real cause instead of a catch-all.
        if let sftpError = error as? SFTPError {
            switch sftpError {
            case .errorStatus(let status):
                switch status.errorCode {
                case .permissionDenied:
                    return "Permission denied — you don't have access to this file or folder."
                case .noSuchFile:
                    return "File or folder not found on the server."
                case .unsupportedOperation:
                    return "The server does not support this operation."
                case .noConnection, .connectionLost:
                    return "The connection to the server was lost — please try again."
                case .failure:
                    let detail = status.message.trimmingCharacters(in: .whitespacesAndNewlines)
                    return detail.isEmpty ? "The server rejected the operation." : "The server rejected the operation: \(detail)"
                default:
                    let detail = status.message.trimmingCharacters(in: .whitespacesAndNewlines)
                    return detail.isEmpty ? "SFTP error (\(status.errorCode))." : detail
                }
            case .connectionClosed, .fileHandleInvalid, .missingResponse:
                return "The connection to the server was lost — please try again."
            default:
                break
            }
        }

        let desc = String(describing: error)

        // Citadel SSHClientError patterns
        if desc.contains("SSHClientError") {
            if desc.contains("authenticationFailed") || desc.contains("error 3") {
                return "Authentication failed — check username and password"
            }
            if desc.contains("connectionClosed") || desc.contains("error 4") {
                return "Connection closed by server — the server may limit concurrent sessions or the path may not exist"
            }
        }

        // NIO connection errors
        if desc.contains("NIO-ConnectionError") || desc.contains("NIOConnectionError") {
            let nsError = error as NSError
            if let underlying = nsError.userInfo[NSUnderlyingErrorKey] as? Error {
                return "Connection failed: \(underlying.localizedDescription)"
            }
            if desc.contains("refused") || desc.contains("ECONNREFUSED") {
                return "Connection refused — check host and port"
            }
            if desc.contains("timed out") || desc.contains("ETIMEDOUT") {
                return "Connection timed out — host may be unreachable"
            }
            return "Could not connect to server — verify host, port, and network access"
        }

        // Host key mismatch (InvalidHostKey from NIOSSH)
        if desc.contains("InvalidHostKey") {
            return "Host key verification failed — the server's key has changed since your last connection. This may indicate a security issue."
        }

        // NIO timeout
        if desc.contains("connectTimeout") || desc.contains("ConnectTimeout") {
            return "Connection timed out — server may be unreachable"
        }

        // NIO SSH errors
        if desc.contains("tcpShutdown") {
            return "SSH connection lost — server closed the connection"
        }
        if desc.contains("AuthenticationFailed") || desc.contains("authentication") {
            return "Authentication failed — check username and credentials"
        }

        return error.localizedDescription
    }

    /// Whether a failed operation is worth auto-retrying (transient/connection error) versus a
    /// permanent failure (permission, missing file, unsupported, bad credentials) that will only
    /// fail again. Prevents burning ~14s of backoff on errors that can never succeed.
    static func isTransient(_ error: Error) -> Bool {
        if error is CancellationError { return false }
        if let e = error as? SFTPServiceError {
            switch e {
            case .notConnected: return true
            case .operationNotSupported, .authenticationFailed, .invalidKey, .hostKeyMismatch:
                return false
            }
        }
        if let e = error as? SFTPError {
            switch e {
            case .errorStatus(let status):
                switch status.errorCode {
                case .permissionDenied, .noSuchFile, .unsupportedOperation, .failure, .badMessage:
                    return false
                default:
                    return true
                }
            default:
                return true // connectionClosed / fileHandleInvalid / transport — re-open & retry
            }
        }
        return true // NIO/transport-level errors (reset, timeout, EOF) — transient
    }

    func listContainers() async throws -> [RemoteItem] {
        let homePath = connection.initialDirectory ?? "/"
        return [RemoteItem(
            id: homePath,
            name: homePath == "/" ? "Root" : String(homePath.split(separator: "/").last ?? "Home"),
            kind: .bucket,
            size: nil,
            lastModified: nil,
            storageClass: nil,
            contentType: nil
        )]
    }

    func listItems(container: String, path: String?) async throws -> [RemoteItem] {
        let sftp = try await liveSFTP()
        let dirPath = path ?? container

        let entries = try await sftp.listDirectory(atPath: dirPath)

        return entries.flatMap { name in
            name.components.compactMap { component in
                let filename = component.filename
                guard filename != "." && filename != ".." else { return nil }

                let isDir = component.attributes.permissions
                    .map { ($0 & 0o170000) == 0o040000 } ?? false
                let fullPath: String
                if dirPath.hasSuffix("/") {
                    fullPath = dirPath + filename
                } else {
                    fullPath = dirPath + "/" + filename
                }

                return RemoteItem(
                    id: isDir ? fullPath + "/" : fullPath,
                    name: filename,
                    kind: isDir ? .folder : .file,
                    size: component.attributes.size.map { Int64($0) },
                    lastModified: component.attributes.accessModificationTime?.modificationTime,
                    storageClass: nil,
                    contentType: nil,
                    permissions: component.attributes.permissions
                )
            }
        }
    }

    func upload(
        localURL: URL,
        container: String,
        remotePath: String,
        progress: (@Sendable (Double) -> Void)?
    ) async throws {
        let sftp = try await liveSFTP()

        let attrs = try FileManager.default.attributesOfItem(atPath: localURL.path)
        let totalSize = (attrs[.size] as? Int64) ?? 0

        let file = SendableFile(try await sftp.openFile(
            filePath: remotePath,
            flags: [.create, .write, .truncate]
        ))

        let inputHandle = try FileHandle(forReadingFrom: localURL)
        defer { try? inputHandle.close() }

        // Pipeline the writes: keep `pipelineWindow` positional WRITE requests in flight so
        // throughput is bandwidth-bound, not RTT-bound. Local reads stay sequential (fast);
        // each write carries its own absolute offset, so out-of-order completion is safe.
        // `read(upToCount:)` throws Swift errors instead of the raising ObjC NSException that
        // the old `readData(ofLength:)` did on disk faults.
        do {
            try await withThrowingTaskGroup(of: Int.self) { group in
                var offset: UInt64 = 0
                var confirmed: Int64 = 0
                var pending = 0

                func drainOne() async throws {
                    if let written = try await group.next() {
                        pending -= 1
                        confirmed += Int64(written)
                        if totalSize > 0 { progress?(Double(confirmed) / Double(totalSize)) }
                    }
                }

                while true {
                    let chunk = try inputHandle.read(upToCount: Self.sftpChunkSize) ?? Data()
                    if chunk.isEmpty { break }
                    if pending >= Self.pipelineWindow { try await drainOne() }
                    let at = offset
                    let count = chunk.count
                    let buffer = ByteBuffer(data: chunk)
                    group.addTask { try await file.value.write(buffer, at: at); return count }
                    pending += 1
                    offset += UInt64(count)
                }
                while pending > 0 { try await drainOne() }
            }
        } catch {
            try? await file.value.close()
            throw error
        }

        try await file.value.close()
    }

    func download(
        container: String,
        remotePath: String,
        to localURL: URL,
        progress: (@Sendable (Double) -> Void)?
    ) async throws {
        let sftp = try await liveSFTP()

        let attrs = try await sftp.getAttributes(at: remotePath)
        let totalSize = Int64(attrs.size ?? 0)

        let remoteFile = SendableFile(try await sftp.openFile(filePath: remotePath, flags: .read))

        // Download to a temp sibling and move into place atomically only on success, so a
        // mid-transfer drop never leaves a partial file at the real destination.
        let tempURL = localURL.appendingPathExtension("driftpart")
        FileManager.default.createFile(atPath: tempURL.path, contents: nil)
        let outputHandle = try FileHandle(forWritingTo: tempURL)

        func cleanupFailure() async {
            try? outputHandle.close()
            try? FileManager.default.removeItem(at: tempURL)
            try? await remoteFile.value.close()
        }

        do {
            if totalSize > 0 {
                // Pipeline positional READs: keep `pipelineWindow` requests in flight. Reads may
                // complete out of order; the single-threaded consumer seeks to each offset and writes.
                // Each task fully fills its own segment because Citadel's read() can return short.
                try await withThrowingTaskGroup(of: (UInt64, ByteBuffer).self) { group in
                    var scheduled: Int64 = 0
                    var confirmed: Int64 = 0
                    var pending = 0

                    func fill() {
                        while scheduled < totalSize && pending < Self.pipelineWindow {
                            let at = UInt64(scheduled)
                            let len = UInt32(min(Int64(Self.sftpChunkSize), totalSize - scheduled))
                            group.addTask {
                                var acc = ByteBuffer()
                                var pos = at
                                let end = at + UInt64(len)
                                while pos < end {
                                    var b = try await remoteFile.value.read(from: pos, length: UInt32(end - pos))
                                    if b.readableBytes == 0 { break } // real EOF (remote shrank)
                                    pos += UInt64(b.readableBytes)
                                    acc.writeBuffer(&b)
                                }
                                return (at, acc)
                            }
                            scheduled += Int64(len)
                            pending += 1
                        }
                    }

                    fill()
                    while let (off, buffer) = try await group.next() {
                        pending -= 1
                        let data = Data(buffer: buffer)
                        try outputHandle.seek(toOffset: off)
                        try outputHandle.write(contentsOf: data)
                        confirmed += Int64(data.count)
                        progress?(Double(confirmed) / Double(totalSize))
                        fill()
                    }
                }
            } else {
                // Unknown/zero reported size: sequential read-until-EOF (also the empty-file path).
                var offset: UInt64 = 0
                while true {
                    let buffer = try await remoteFile.value.read(from: offset, length: UInt32(Self.sftpChunkSize))
                    if buffer.readableBytes == 0 { break }
                    let data = Data(buffer: buffer)
                    try outputHandle.write(contentsOf: data)
                    offset += UInt64(data.count)
                }
            }
        } catch {
            await cleanupFailure()
            throw error
        }

        try outputHandle.close()
        try await remoteFile.value.close()

        // Atomically place the completed file at the destination.
        if FileManager.default.fileExists(atPath: localURL.path) {
            _ = try FileManager.default.replaceItemAt(localURL, withItemAt: tempURL)
        } else {
            try FileManager.default.moveItem(at: tempURL, to: localURL)
        }
    }

    func deleteItem(container: String, path: String, isDirectory: Bool) async throws {
        let sftp = try await liveSFTP()
        if isDirectory {
            try await recursiveDelete(sftp: sftp, path: path)
        } else {
            try await sftp.remove(at: path)
        }
    }

    func createFolder(container: String, path: String) async throws {
        let sftp = try await liveSFTP()
        let cleanPath = path.hasSuffix("/") ? String(path.dropLast()) : path
        try await sftp.createDirectory(atPath: cleanPath)
    }

    func renameItem(container: String, oldPath: String, newPath: String, isDirectory: Bool) async throws {
        let sftp = try await liveSFTP()
        let cleanOld = oldPath.hasSuffix("/") ? String(oldPath.dropLast()) : oldPath
        let cleanNew = newPath.hasSuffix("/") ? String(newPath.dropLast()) : newPath
        try await sftp.rename(at: cleanOld, to: cleanNew)
    }

    func copyItem(container: String, sourcePath: String, destinationPath: String, isDirectory: Bool) async throws {
        throw SFTPServiceError.operationNotSupported("Server-side copy is not supported over SFTP")
    }

    func shutdown() async throws {
        keepaliveTask?.cancel()
        keepaliveTask = nil
        let sftp = sftpClient
        sftpClient = nil
        try? await sftp?.close()
        try await client?.close()
        client = nil
    }

    // MARK: - SFTP-Specific Operations

    func getFileAttributes(path: String) async throws -> SFTPFileAttributes {
        let sftp = try await liveSFTP()
        return try await sftp.getAttributes(at: path)
    }

    // MARK: - Connection Resilience

    /// Returns a live SFTP client, transparently re-opening the SFTP subsystem if the stored
    /// handle is missing or dead. `reconnect: .always` rebuilds the SSH *session* on a drop but
    /// NOT the SFTP child channel, so without this a single idle/NAT drop makes every later op
    /// fail forever against a stale handle.
    private func liveSFTP() async throws -> SFTPClient {
        if let sftp = sftpClient, sftp.isActive { return sftp }
        guard let client else { throw SFTPServiceError.notConnected }
        let fresh = try await client.openSFTP()
        sftpClient = fresh
        return fresh
    }

    /// Wire up drop detection and start the keepalive. Called at the end of connect().
    private func afterConnect() {
        client?.onDisconnect { [weak self] in
            Task { await self?.markDisconnected() }
        }
        startKeepalive()
    }

    private func markDisconnected() {
        sftpClient = nil
    }

    /// Heartbeat: NAT/firewalls and servers reap idle SSH sessions (see OpenSSH ServerAliveInterval).
    /// A cheap STAT every ~20s keeps the session warm and detects death early, dropping the stale
    /// handle so the next operation re-opens it instead of failing.
    private func startKeepalive() {
        keepaliveTask?.cancel()
        let path = connection.initialDirectory ?? "."
        keepaliveTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(20))
                guard let self else { return }
                await self.keepaliveTick(path: path)
            }
        }
    }

    private func keepaliveTick(path: String) async {
        guard let sftp = sftpClient, sftp.isActive else { return }
        do {
            _ = try await sftp.getAttributes(at: path)
        } catch {
            sftpClient = nil  // dead — next op re-opens via liveSFTP()
        }
    }

    // MARK: - Private Helpers

    private func recursiveDelete(sftp: SFTPClient, path: String) async throws {
        let cleanPath = path.hasSuffix("/") ? String(path.dropLast()) : path
        let entries = try await sftp.listDirectory(atPath: cleanPath)

        for name in entries {
            for component in name.components {
                guard component.filename != "." && component.filename != ".." else { continue }
                let childPath = cleanPath + "/" + component.filename
                let isDir = component.attributes.permissions
                    .map { ($0 & 0o170000) == 0o040000 } ?? false
                if isDir {
                    try await recursiveDelete(sftp: sftp, path: childPath)
                } else {
                    try await sftp.remove(at: childPath)
                }
            }
        }
        try await sftp.rmdir(at: cleanPath)
    }

    // MARK: - OpenSSH Key Parser

    private func parseOpenSSHKey(_ pemString: String, username: String) throws -> SSHAuthenticationMethod {
        let lines = pemString.split(separator: "\n").filter { !$0.hasPrefix("-----") }
        let base64String = lines.joined()
        guard let data = Data(base64Encoded: base64String) else {
            throw SFTPServiceError.invalidKey("Could not decode key data")
        }

        let bytes = [UInt8](data)
        let magic = Array("openssh-key-v1\0".utf8)
        guard bytes.count > magic.count,
              Array(bytes.prefix(magic.count)) == magic else {
            throw SFTPServiceError.invalidKey("Invalid OpenSSH key format")
        }

        var offset = magic.count

        func readUInt32() throws -> UInt32 {
            guard offset + 4 <= bytes.count else {
                throw SFTPServiceError.invalidKey("Truncated key data")
            }
            let value = UInt32(bytes[offset]) << 24
                | UInt32(bytes[offset + 1]) << 16
                | UInt32(bytes[offset + 2]) << 8
                | UInt32(bytes[offset + 3])
            offset += 4
            return value
        }

        func readBytes() throws -> [UInt8] {
            let length = Int(try readUInt32())
            guard offset + length <= bytes.count else {
                throw SFTPServiceError.invalidKey("Truncated key data")
            }
            let value = Array(bytes[offset..<offset + length])
            offset += length
            return value
        }

        let cipherName = String(bytes: try readBytes(), encoding: .utf8) ?? ""
        let kdfName = String(bytes: try readBytes(), encoding: .utf8) ?? ""
        let _ = try readBytes() // kdf options
        let numKeys = try readUInt32()

        guard numKeys == 1 else {
            throw SFTPServiceError.invalidKey("Multiple keys in one file are not supported")
        }
        guard cipherName == "none" && kdfName == "none" else {
            throw SFTPServiceError.invalidKey(
                "Passphrase-protected keys are not yet supported. Remove the passphrase with: ssh-keygen -p -f <keyfile>"
            )
        }

        let _ = try readBytes() // public key blob
        let privateSection = try readBytes()

        // Parse private section
        var privOffset = 0

        func privReadUInt32() throws -> UInt32 {
            guard privOffset + 4 <= privateSection.count else {
                throw SFTPServiceError.invalidKey("Truncated private key section")
            }
            let value = UInt32(privateSection[privOffset]) << 24
                | UInt32(privateSection[privOffset + 1]) << 16
                | UInt32(privateSection[privOffset + 2]) << 8
                | UInt32(privateSection[privOffset + 3])
            privOffset += 4
            return value
        }

        func privReadBytes() throws -> [UInt8] {
            let length = Int(try privReadUInt32())
            guard privOffset + length <= privateSection.count else {
                throw SFTPServiceError.invalidKey("Truncated private key section")
            }
            let value = Array(privateSection[privOffset..<privOffset + length])
            privOffset += length
            return value
        }

        let check1 = try privReadUInt32()
        let check2 = try privReadUInt32()
        guard check1 == check2 else {
            throw SFTPServiceError.invalidKey("Key integrity check failed")
        }

        let keyType = String(bytes: try privReadBytes(), encoding: .utf8) ?? ""

        switch keyType {
        case "ssh-ed25519":
            let _ = try privReadBytes() // public key (32 bytes)
            let privKeyData = try privReadBytes() // 64 bytes: 32 private + 32 public
            let rawKey = Data(privKeyData.prefix(32))
            let privateKey = try Curve25519.Signing.PrivateKey(rawRepresentation: rawKey)
            return .ed25519(username: username, privateKey: privateKey)
        case "ssh-rsa":
            throw SFTPServiceError.invalidKey(
                "RSA keys in OpenSSH format require conversion. Use: ssh-keygen -p -m PEM -f <keyfile>"
            )
        case "ecdsa-sha2-nistp256", "ecdsa-sha2-nistp384", "ecdsa-sha2-nistp521":
            throw SFTPServiceError.invalidKey(
                "ECDSA keys in OpenSSH format require conversion to PEM. Use: ssh-keygen -p -m PEM -f <keyfile>"
            )
        default:
            throw SFTPServiceError.invalidKey("Unsupported key type: \(keyType)")
        }
    }
}

// MARK: - TOFU Host Key Validator

/// Trust-On-First-Use host key validation.
/// Accepts and stores the key on first connection. Rejects if the key changes on subsequent connections.
private final class TOFUHostKeyValidator: NIOSSHClientServerAuthenticationDelegate, Sendable {
    let host: String
    let port: Int

    init(host: String, port: Int) {
        self.host = host
        self.port = port
    }

    func validateHostKey(hostKey: NIOSSHPublicKey, validationCompletePromise: EventLoopPromise<Void>) {
        var buffer = ByteBufferAllocator().buffer(capacity: 256)
        hostKey.write(to: &buffer)
        let incomingKey = Data(buffer: buffer).base64EncodedString()

        let store = KnownHostsStore.shared
        let hostID = "\(host):\(port)"

        if let storedKey = store.lookup(hostID: hostID) {
            if storedKey == incomingKey {
                validationCompletePromise.succeed(())
            } else {
                validationCompletePromise.fail(
                    SFTPServiceError.hostKeyMismatch(
                        "Host key has changed for \(host):\(port). " +
                        "This could indicate a man-in-the-middle attack. " +
                        "If you trust this server, delete the connection and re-add it."
                    )
                )
            }
        } else {
            // First connection — accept and store (TOFU)
            store.store(hostID: hostID, keyData: incomingKey)
            validationCompletePromise.succeed(())
        }
    }
}

// MARK: - Known Hosts Persistence

/// Thread-safe persistent store for SSH host keys.
private final class KnownHostsStore: @unchecked Sendable {
    static let shared = KnownHostsStore()

    private let queue = DispatchQueue(label: "com.drift.knownhosts")
    private var entries: [String: String] = [:]
    private let fileURL: URL

    private init() {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        let driftDir = appSupport.appendingPathComponent("Drift", isDirectory: true)
        try? FileManager.default.createDirectory(at: driftDir, withIntermediateDirectories: true)
        self.fileURL = driftDir.appendingPathComponent("known_hosts.json")
        loadFromDisk()
    }

    func lookup(hostID: String) -> String? {
        queue.sync { entries[hostID] }
    }

    func store(hostID: String, keyData: String) {
        queue.sync {
            entries[hostID] = keyData
            saveToDisk()
        }
    }

    func remove(hostID: String) {
        queue.sync {
            entries.removeValue(forKey: hostID)
            saveToDisk()
        }
    }

    private func loadFromDisk() {
        guard let data = try? Data(contentsOf: fileURL),
              let decoded = try? JSONDecoder().decode([String: String].self, from: data) else { return }
        entries = decoded
    }

    private func saveToDisk() {
        guard let data = try? JSONEncoder().encode(entries) else { return }
        try? data.write(to: fileURL, options: .atomic)
    }
}
