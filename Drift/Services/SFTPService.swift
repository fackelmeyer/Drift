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

    var errorDescription: String? {
        switch self {
        case .notConnected: return "Not connected to SFTP server"
        case .operationNotSupported(let op): return op
        case .authenticationFailed(let msg): return "Authentication failed: \(msg)"
        case .invalidKey(let msg): return "Invalid private key: \(msg)"
        }
    }
}

// MARK: - SFTP Service

actor SFTPService: RemoteFileService {
    private var client: SSHClient?
    private var sftpClient: SFTPClient?
    let connection: SFTPConnection

    init(connection: SFTPConnection) {
        self.connection = connection
    }

    // MARK: - Connect

    func connect(password: String) async throws {
        self.client = try await SSHClient.connect(
            host: connection.host,
            port: connection.port,
            authenticationMethod: .passwordBased(
                username: connection.username,
                password: password
            ),
            hostKeyValidator: .acceptAnything(),
            reconnect: .always
        )
        self.sftpClient = try await client!.openSFTP()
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
            hostKeyValidator: .acceptAnything(),
            reconnect: .always
        )
        self.sftpClient = try await client!.openSFTP()
    }

    // MARK: - RemoteFileService Conformance

    static func describeError(_ error: Error) -> String {
        if let sftpError = error as? SFTPServiceError {
            return sftpError.localizedDescription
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

        // NIO SSH errors
        if desc.contains("tcpShutdown") {
            return "SSH connection lost — server closed the connection"
        }
        if desc.contains("AuthenticationFailed") || desc.contains("authentication") {
            return "Authentication failed — check username and credentials"
        }

        return error.localizedDescription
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
        guard let sftp = sftpClient else { throw SFTPServiceError.notConnected }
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

    func listAllFiles(container: String, path: String) async throws -> [RemoteItem] {
        guard let sftp = sftpClient else { throw SFTPServiceError.notConnected }
        return try await collectFiles(sftp: sftp, path: path)
    }

    func upload(
        localURL: URL,
        container: String,
        remotePath: String,
        progress: (@Sendable (Double) -> Void)?
    ) async throws {
        guard let sftp = sftpClient else { throw SFTPServiceError.notConnected }

        let data = try Data(contentsOf: localURL)
        let totalSize = data.count
        let chunkSize = 32 * 1024
        var buffer = ByteBuffer(data: data)

        let fileHandle = try await sftp.openFile(
            filePath: remotePath,
            flags: [.create, .write, .truncate]
        )

        var offset: UInt64 = 0
        while buffer.readableBytes > 0 {
            let length = min(chunkSize, buffer.readableBytes)
            let chunk = buffer.readSlice(length: length)!
            try await fileHandle.write(chunk, at: offset)
            offset += UInt64(length)
            progress?(Double(offset) / Double(totalSize))
        }

        try await fileHandle.close()
    }

    func download(
        container: String,
        remotePath: String,
        to localURL: URL,
        progress: (@Sendable (Double) -> Void)?
    ) async throws {
        guard let sftp = sftpClient else { throw SFTPServiceError.notConnected }

        let attrs = try await sftp.getAttributes(at: remotePath)
        let totalSize = attrs.size ?? 0

        let fileHandle = try await sftp.openFile(filePath: remotePath, flags: .read)

        var allData = ByteBuffer()
        let chunkSize: UInt32 = 32 * 1024
        var offset: UInt64 = 0

        while true {
            let chunk = try await fileHandle.read(from: offset, length: chunkSize)
            guard chunk.readableBytes > 0 else { break }
            var mutableChunk = chunk
            allData.writeBuffer(&mutableChunk)
            offset += UInt64(chunk.readableBytes)
            if totalSize > 0 {
                progress?(Double(offset) / Double(totalSize))
            }
        }

        try await fileHandle.close()

        let fileData = Data(buffer: allData)
        try fileData.write(to: localURL)
    }

    func deleteItem(container: String, path: String, isDirectory: Bool) async throws {
        guard let sftp = sftpClient else { throw SFTPServiceError.notConnected }
        if isDirectory {
            try await recursiveDelete(sftp: sftp, path: path)
        } else {
            try await sftp.remove(at: path)
        }
    }

    func createFolder(container: String, path: String) async throws {
        guard let sftp = sftpClient else { throw SFTPServiceError.notConnected }
        let cleanPath = path.hasSuffix("/") ? String(path.dropLast()) : path
        try await sftp.createDirectory(atPath: cleanPath)
    }

    func renameItem(container: String, oldPath: String, newPath: String, isDirectory: Bool) async throws {
        guard let sftp = sftpClient else { throw SFTPServiceError.notConnected }
        let cleanOld = oldPath.hasSuffix("/") ? String(oldPath.dropLast()) : oldPath
        let cleanNew = newPath.hasSuffix("/") ? String(newPath.dropLast()) : newPath
        try await sftp.rename(at: cleanOld, to: cleanNew)
    }

    func copyItem(container: String, sourcePath: String, destinationPath: String, isDirectory: Bool) async throws {
        throw SFTPServiceError.operationNotSupported("Server-side copy is not supported over SFTP")
    }

    func shutdown() async throws {
        sftpClient = nil
        try await client?.close()
        client = nil
    }

    // MARK: - SFTP-Specific Operations

    func getFileAttributes(path: String) async throws -> SFTPFileAttributes {
        guard let sftp = sftpClient else { throw SFTPServiceError.notConnected }
        return try await sftp.getAttributes(at: path)
    }

    // MARK: - Private Helpers

    private func collectFiles(sftp: SFTPClient, path: String) async throws -> [RemoteItem] {
        let cleanPath = path.hasSuffix("/") ? String(path.dropLast()) : path
        let entries = try await sftp.listDirectory(atPath: cleanPath)
        var result: [RemoteItem] = []

        for name in entries {
            for component in name.components {
                guard component.filename != "." && component.filename != ".." else { continue }
                let childPath = cleanPath + "/" + component.filename
                let isDir = component.attributes.permissions
                    .map { ($0 & 0o170000) == 0o040000 } ?? false
                if isDir {
                    result.append(contentsOf: try await collectFiles(sftp: sftp, path: childPath))
                } else {
                    result.append(RemoteItem(
                        id: childPath,
                        name: component.filename,
                        kind: .file,
                        size: component.attributes.size.map { Int64($0) },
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
