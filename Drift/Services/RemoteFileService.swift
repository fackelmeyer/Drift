//
//  RemoteFileService.swift
//  Drift
//
//  Created by Jonas Fackelmeyer on 20.04.26.
//

import Foundation

// MARK: - Connection Type

enum ConnectionType: String, Codable, Sendable {
    case s3
    case sftp
}

// MARK: - Service Capabilities

/// Describes what features a given connection type supports.
/// UI uses this to show/hide protocol-specific features.
struct ServiceCapabilities: Sendable {
    let supportsBuckets: Bool
    let supportsPresignedURLs: Bool
    let supportsVersioning: Bool
    let supportsTagging: Bool
    let supportsStorageClasses: Bool
    let supportsPermissions: Bool
    let supportsServerSideCopy: Bool
    let supportsSync: Bool

    static let s3 = ServiceCapabilities(
        supportsBuckets: true,
        supportsPresignedURLs: true,
        supportsVersioning: true,
        supportsTagging: true,
        supportsStorageClasses: true,
        supportsPermissions: false,
        supportsServerSideCopy: true,
        supportsSync: true
    )

    static let sftp = ServiceCapabilities(
        supportsBuckets: false,
        supportsPresignedURLs: false,
        supportsVersioning: false,
        supportsTagging: false,
        supportsStorageClasses: false,
        supportsPermissions: true,
        supportsServerSideCopy: false,
        supportsSync: false
    )
}

// MARK: - Remote File Service Protocol

/// Shared protocol for S3 and SFTP file operations.
protocol RemoteFileService: Actor, Sendable {
    /// Human-readable description of the error for display.
    static func describeError(_ error: Error) -> String

    // MARK: - Listing

    /// List top-level containers (S3 buckets, SFTP root/home).
    func listContainers() async throws -> [RemoteItem]

    /// List items at a given path within a container.
    /// - Parameters:
    ///   - container: Bucket name (S3) or "/" (SFTP)
    ///   - path: Prefix (S3) or directory path (SFTP)
    func listItems(container: String, path: String?) async throws -> [RemoteItem]

    /// Recursively list every file below a folder (S3 prefix or SFTP directory).
    /// Returns files only — no folder placeholders — with their full remote path as `id`.
    func listAllFiles(container: String, path: String) async throws -> [RemoteItem]

    // MARK: - Transfer

    func upload(
        localURL: URL,
        container: String,
        remotePath: String,
        progress: (@Sendable (Double) -> Void)?
    ) async throws

    func download(
        container: String,
        remotePath: String,
        to localURL: URL,
        progress: (@Sendable (Double) -> Void)?
    ) async throws

    // MARK: - File Operations

    func deleteItem(container: String, path: String, isDirectory: Bool) async throws
    func createFolder(container: String, path: String) async throws
    func renameItem(container: String, oldPath: String, newPath: String, isDirectory: Bool) async throws
    /// Server-side copy. Source and destination may live in different containers (S3 buckets).
    func copyItem(
        sourceContainer: String,
        sourcePath: String,
        destinationContainer: String,
        destinationPath: String,
        isDirectory: Bool
    ) async throws

    // MARK: - Lifecycle

    func shutdown() async throws
}
