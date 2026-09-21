import Foundation
import NIOCore
import SotoCore
import SotoS3
import SotoS3FileTransfer

// MARK: - Unified Service Registry

/// Shared registry mapping connection IDs to service instances (S3 or SFTP).
@MainActor
final class ServiceRegistry {
    static let shared = ServiceRegistry()
    private var services: [UUID: any RemoteFileService] = [:]
    private var capabilitiesMap: [UUID: ServiceCapabilities] = [:]
    private var connectionTypes: [UUID: ConnectionType] = [:]

    func register(_ service: any RemoteFileService, for connectionID: UUID, type: ConnectionType, capabilities: ServiceCapabilities) {
        services[connectionID] = service
        capabilitiesMap[connectionID] = capabilities
        connectionTypes[connectionID] = type
    }

    func unregister(connectionID: UUID) {
        services.removeValue(forKey: connectionID)
        capabilitiesMap.removeValue(forKey: connectionID)
        connectionTypes.removeValue(forKey: connectionID)
    }

    func service(for connectionID: UUID) -> (any RemoteFileService)? {
        services[connectionID]
    }

    func capabilities(for connectionID: UUID) -> ServiceCapabilities? {
        capabilitiesMap[connectionID]
    }

    func connectionType(for connectionID: UUID) -> ConnectionType? {
        connectionTypes[connectionID]
    }

    /// Typed accessor for S3-specific operations
    func s3Service(for connectionID: UUID) -> S3Service? {
        services[connectionID] as? S3Service
    }

    /// Typed accessor for SFTP-specific operations
    func sftpService(for connectionID: UUID) -> SFTPService? {
        services[connectionID] as? SFTPService
    }
}

/// Backward-compatible alias during transition
typealias S3ServiceRegistry = ServiceRegistry

// MARK: - S3 Error Helpers

enum S3ServiceError: Error, LocalizedError {
    case detailedError(code: String, message: String, statusCode: UInt?)
    case invalidS3URL(bucket: String, key: String)

    var errorDescription: String? {
        switch self {
        case .detailedError(let code, let message, let statusCode):
            if let statusCode {
                return "\(code) (HTTP \(statusCode)): \(message)"
            }
            return "\(code): \(message)"
        case .invalidS3URL(let bucket, let key):
            return "Invalid S3 URL for bucket '\(bucket)', key '\(key)'"
        }
    }

    /// Extract a human-readable description from any Soto error
    static func describe(_ error: Error) -> String {
        if let awsError = error as? AWSErrorType {
            let code = awsError.errorCode
            let message = awsError.context?.message ?? awsError.localizedDescription
            if let statusCode = awsError.context?.responseCode.code {
                return "\(code) (HTTP \(statusCode)): \(message)"
            }
            return "\(code): \(message)"
        }
        if let clientError = error as? AWSClientError {
            return "Client error: \(clientError.errorCode)"
        }
        if let serverError = error as? AWSServerError {
            return "Server error: \(serverError.errorCode)"
        }
        return error.localizedDescription
    }
}

#if DEBUG
/// Logging middleware that prints the actual request URL for debugging
struct S3RequestLogger: AWSMiddlewareProtocol {
    func handle(
        _ request: AWSHTTPRequest,
        context: AWSMiddlewareContext,
        next: AWSMiddlewareNextHandler
    ) async throws -> AWSHTTPResponse {
        print("[S3] \(request.method) \(request.url)")
        return try await next(request, context)
    }
}
#endif

actor S3Service {
    private let awsClient: AWSClient
    private let s3: S3
    private let transferManager: S3FileTransferManager
    let connection: S3Connection

    init(connection: S3Connection, secretAccessKey: String) {
        self.connection = connection

        #if DEBUG
        self.awsClient = AWSClient(
            credentialProvider: .static(
                accessKeyId: connection.accessKeyID,
                secretAccessKey: secretAccessKey
            ),
            middleware: S3RequestLogger()
        )
        #else
        self.awsClient = AWSClient(
            credentialProvider: .static(
                accessKeyId: connection.accessKeyID,
                secretAccessKey: secretAccessKey
            )
        )
        #endif

        var endpoint: String? = nil
        if !connection.endpoint.isEmpty {
            endpoint = connection.endpoint
        }

        let region = Region(rawValue: connection.region)

        // Note: Soto automatically uses path-style addressing for non-Amazon endpoints.
        // The forcePathStyle flag on S3Connection is informational for the UI.
        self.s3 = S3(
            client: awsClient,
            region: region,
            endpoint: endpoint
        )

        self.transferManager = S3FileTransferManager(
            s3: s3,
            configuration: .init(
                multipartThreshold: 8 * 1024 * 1024,
                multipartPartSize: 8 * 1024 * 1024,
                maxConcurrentTasks: 4
            )
        )
    }

    // MARK: - Buckets

    func listBuckets() async throws -> [RemoteItem] {
        let response = try await s3.listBuckets(.init())
        return (response.buckets ?? []).map { bucket in
            RemoteItem(
                id: bucket.name ?? "unknown",
                name: bucket.name ?? "unknown",
                kind: .bucket,
                size: nil,
                lastModified: bucket.creationDate,
                storageClass: nil,
                contentType: nil
            )
        }
    }

    // MARK: - List Objects (with pagination)

    func listObjects(bucket: String, prefix: String? = nil) async throws -> [RemoteItem] {
        var items: [RemoteItem] = []
        var continuationToken: String? = nil

        repeat {
            let request = S3.ListObjectsV2Request(
                bucket: bucket,
                continuationToken: continuationToken,
                delimiter: "/",
                prefix: prefix
            )

            let response = try await s3.listObjectsV2(request)

            // Folders (common prefixes)
            if let prefixes = response.commonPrefixes {
                for p in prefixes {
                    guard let fullPrefix = p.prefix else { continue }
                    let name = String(fullPrefix.dropLast().split(separator: "/").last ?? Substring(fullPrefix))
                    items.append(RemoteItem(
                        id: fullPrefix,
                        name: name,
                        kind: .folder,
                        size: nil,
                        lastModified: nil,
                        storageClass: nil,
                        contentType: nil
                    ))
                }
            }

            // Files
            if let contents = response.contents {
                for object in contents {
                    guard let key = object.key else { continue }
                    if key == prefix { continue }
                    let name = String(key.split(separator: "/").last ?? Substring(key))
                    items.append(RemoteItem(
                        id: key,
                        name: name,
                        kind: .file,
                        size: object.size,
                        lastModified: object.lastModified,
                        storageClass: object.storageClass?.rawValue,
                        contentType: nil
                    ))
                }
            }

            continuationToken = response.isTruncated == true ? response.nextContinuationToken : nil
        } while continuationToken != nil

        return items
    }

    /// Recursively list every object under a prefix (no delimiter). Used for folder downloads.
    func listAllObjects(bucket: String, prefix: String) async throws -> [RemoteItem] {
        let folderPrefix = prefix.hasSuffix("/") ? prefix : prefix + "/"
        var items: [RemoteItem] = []
        var continuationToken: String? = nil

        repeat {
            let request = S3.ListObjectsV2Request(
                bucket: bucket,
                continuationToken: continuationToken,
                prefix: folderPrefix
            )
            let response = try await s3.listObjectsV2(request)
            for object in response.contents ?? [] {
                // Skip folder placeholder objects ("photos/2024/")
                guard let key = object.key, !key.hasSuffix("/") else { continue }
                let name = String(key.split(separator: "/").last ?? Substring(key))
                items.append(RemoteItem(
                    id: key,
                    name: name,
                    kind: .file,
                    size: object.size,
                    lastModified: object.lastModified,
                    storageClass: object.storageClass?.rawValue,
                    contentType: nil
                ))
            }
            continuationToken = response.isTruncated == true ? response.nextContinuationToken : nil
        } while continuationToken != nil

        return items
    }

    // MARK: - Upload

    func upload(
        localURL: URL,
        bucket: String,
        key: String,
        progress: (@Sendable (Double) -> Void)? = nil
    ) async throws {
        guard let s3File = S3File(url: "s3://\(bucket)/\(key)") else {
            throw S3ServiceError.invalidS3URL(bucket: bucket, key: key)
        }
        // Pre-calculate file size to avoid repeated filesystem lookups in progress callback
        let fileSize = (try? FileManager.default.attributesOfItem(atPath: localURL.path)[.size] as? Int64) ?? 1
        try await transferManager.copy(
            from: localURL.path,
            to: s3File,
            progress: { transferred in
                progress?(Double(transferred) / Double(fileSize))
            }
        )
    }

    // MARK: - Download

    func download(
        bucket: String,
        key: String,
        to localURL: URL,
        progress: (@Sendable (Double) -> Void)? = nil
    ) async throws {
        guard let s3File = S3File(url: "s3://\(bucket)/\(key)") else {
            throw S3ServiceError.invalidS3URL(bucket: bucket, key: key)
        }
        let headRequest = S3.HeadObjectRequest(bucket: bucket, key: key)
        let headResponse = try await s3.headObject(headRequest)
        let totalSize = headResponse.contentLength ?? 1

        try await transferManager.copy(
            from: s3File,
            to: localURL.path,
            progress: { transferred in
                progress?(Double(transferred) / Double(totalSize))
            }
        )
    }

    // MARK: - Delete

    func deleteObject(bucket: String, key: String) async throws {
        let request = S3.DeleteObjectRequest(bucket: bucket, key: key)
        _ = try await s3.deleteObject(request)
    }

    /// Batch-delete up to 1000 objects at once
    func deleteObjects(bucket: String, keys: [String]) async throws {
        guard !keys.isEmpty else { return }
        // S3 deleteObjects supports max 1000 keys per request
        for batch in stride(from: 0, to: keys.count, by: 1000).map({ Array(keys[$0..<min($0 + 1000, keys.count)]) }) {
            let objects = batch.map { S3.ObjectIdentifier(key: $0) }
            let request = S3.DeleteObjectsRequest(
                bucket: bucket,
                delete: S3.Delete(objects: objects, quiet: true)
            )
            _ = try await s3.deleteObjects(request)
        }
    }

    /// Recursively delete all objects under a prefix (folder)
    func deleteFolder(bucket: String, prefix: String) async throws {
        let folderPrefix = prefix.hasSuffix("/") ? prefix : prefix + "/"
        var continuationToken: String? = nil
        repeat {
            let request = S3.ListObjectsV2Request(
                bucket: bucket,
                continuationToken: continuationToken,
                prefix: folderPrefix
            )
            let response = try await s3.listObjectsV2(request)
            let keys = (response.contents ?? []).compactMap(\.key)
            if !keys.isEmpty {
                try await deleteObjects(bucket: bucket, keys: keys)
            }
            continuationToken = response.isTruncated == true ? response.nextContinuationToken : nil
        } while continuationToken != nil
    }

    // MARK: - Copy

    func copyObject(bucket: String, sourceKey: String, destinationKey: String) async throws {
        let request = S3.CopyObjectRequest(
            bucket: bucket,
            copySource: "\(bucket)/\(sourceKey)",
            key: destinationKey
        )
        _ = try await s3.copyObject(request)
    }

    /// Rename an object (copy to new key, then delete old key)
    func renameObject(bucket: String, oldKey: String, newKey: String) async throws {
        try await copyObject(bucket: bucket, sourceKey: oldKey, destinationKey: newKey)
        try await deleteObject(bucket: bucket, key: oldKey)
    }

    /// Copy an entire folder prefix to a new prefix
    func copyFolder(bucket: String, sourcePrefix: String, destPrefix: String) async throws {
        let source = sourcePrefix.hasSuffix("/") ? sourcePrefix : sourcePrefix + "/"
        let dest = destPrefix.hasSuffix("/") ? destPrefix : destPrefix + "/"
        var continuationToken: String? = nil
        repeat {
            let request = S3.ListObjectsV2Request(
                bucket: bucket,
                continuationToken: continuationToken,
                prefix: source
            )
            let response = try await s3.listObjectsV2(request)
            for object in response.contents ?? [] {
                guard let key = object.key else { continue }
                let relativePath = String(key.dropFirst(source.count))
                let destKey = dest + relativePath
                try await copyObject(bucket: bucket, sourceKey: key, destinationKey: destKey)
            }
            continuationToken = response.isTruncated == true ? response.nextContinuationToken : nil
        } while continuationToken != nil
    }

    // MARK: - Presigned URL

    func generatePresignedURL(bucket: String, key: String, expiresIn: TimeAmount) async throws -> URL {
        // Build the object URL based on endpoint configuration
        let objectURL: URL
        if !connection.endpoint.isEmpty, let base = URL(string: connection.endpoint) {
            // Custom endpoint (R2, MinIO, etc.) — use path-style: endpoint/bucket/key
            objectURL = base.appendingPathComponent(bucket).appendingPathComponent(key)
        } else {
            // Standard AWS — use virtual-hosted style: bucket.s3.region.amazonaws.com/key
            let host = "\(bucket).s3.\(connection.region).amazonaws.com"
            guard let url = URL(string: "https://\(host)/\(key)") else {
                throw S3ServiceError.invalidS3URL(bucket: bucket, key: key)
            }
            objectURL = url
        }
        return try await s3.signURL(url: objectURL, httpMethod: .GET, expires: expiresIn)
    }

    // MARK: - Create Folder

    func createFolder(bucket: String, prefix: String) async throws {
        let folderKey = prefix.hasSuffix("/") ? prefix : prefix + "/"
        let request = S3.PutObjectRequest(
            body: .init(),
            bucket: bucket,
            key: folderKey
        )
        _ = try await s3.putObject(request)
    }

    // MARK: - Object Versioning

    struct ObjectVersion: Identifiable, Sendable {
        let id: String // versionId
        let key: String
        let size: Int64?
        let lastModified: Date?
        let isLatest: Bool
        let isDeleteMarker: Bool
    }

    func listObjectVersions(bucket: String, key: String) async throws -> [ObjectVersion] {
        var versions: [ObjectVersion] = []
        var keyMarker: String? = nil
        var versionIdMarker: String? = nil

        repeat {
            let request = S3.ListObjectVersionsRequest(
                bucket: bucket,
                keyMarker: keyMarker,
                prefix: key,
                versionIdMarker: versionIdMarker
            )
            let response = try await s3.listObjectVersions(request)

            for v in response.versions ?? [] {
                guard v.key == key else { continue }
                versions.append(ObjectVersion(
                    id: v.versionId ?? "null",
                    key: v.key ?? key,
                    size: v.size,
                    lastModified: v.lastModified,
                    isLatest: v.isLatest ?? false,
                    isDeleteMarker: false
                ))
            }

            for dm in response.deleteMarkers ?? [] {
                guard dm.key == key else { continue }
                versions.append(ObjectVersion(
                    id: dm.versionId ?? "null",
                    key: dm.key ?? key,
                    size: nil,
                    lastModified: dm.lastModified,
                    isLatest: dm.isLatest ?? false,
                    isDeleteMarker: true
                ))
            }

            if response.isTruncated == true {
                keyMarker = response.nextKeyMarker
                versionIdMarker = response.nextVersionIdMarker
            } else {
                keyMarker = nil
            }
        } while keyMarker != nil

        return versions.sorted { ($0.lastModified ?? .distantPast) > ($1.lastModified ?? .distantPast) }
    }

    func deleteObjectVersion(bucket: String, key: String, versionId: String) async throws {
        let request = S3.DeleteObjectRequest(bucket: bucket, key: key, versionId: versionId)
        _ = try await s3.deleteObject(request)
    }

    func restoreObjectVersion(bucket: String, key: String, versionId: String) async throws {
        // Copy the version to the same key (makes it the latest version)
        let request = S3.CopyObjectRequest(
            bucket: bucket,
            copySource: "\(bucket)/\(key)?versionId=\(versionId)",
            key: key
        )
        _ = try await s3.copyObject(request)
    }

    // MARK: - Object Tagging

    struct S3Tag: Sendable {
        var key: String
        var value: String
    }

    func getObjectTags(bucket: String, key: String) async throws -> [S3Tag] {
        let request = S3.GetObjectTaggingRequest(bucket: bucket, key: key)
        let response = try await s3.getObjectTagging(request)
        return response.tagSet.map { S3Tag(key: $0.key, value: $0.value) }
    }

    func putObjectTags(bucket: String, key: String, tags: [S3Tag]) async throws {
        let tagSet = tags.map { S3.Tag(key: $0.key, value: $0.value) }
        let request = S3.PutObjectTaggingRequest(
            bucket: bucket,
            key: key,
            tagging: S3.Tagging(tagSet: tagSet)
        )
        _ = try await s3.putObjectTagging(request)
    }

    // MARK: - Sync

    func syncLocalToS3(
        localPath: URL,
        bucket: String,
        prefix: String,
        delete: Bool,
        progress: (@Sendable (Double) -> Void)? = nil
    ) async throws {
        guard let s3Folder = S3Folder(url: "s3://\(bucket)/\(prefix)") else {
            throw S3ServiceError.invalidS3URL(bucket: bucket, key: prefix)
        }
        try await transferManager.sync(
            from: localPath.path,
            to: s3Folder,
            delete: delete,
            progress: { transferred in
                progress?(Double(transferred))
            }
        )
    }

    func syncS3ToLocal(
        bucket: String,
        prefix: String,
        localPath: URL,
        delete: Bool,
        progress: (@Sendable (Double) -> Void)? = nil
    ) async throws {
        guard let s3Folder = S3Folder(url: "s3://\(bucket)/\(prefix)") else {
            throw S3ServiceError.invalidS3URL(bucket: bucket, key: prefix)
        }
        try await transferManager.sync(
            from: s3Folder,
            to: localPath.path,
            delete: delete,
            progress: { transferred in
                progress?(Double(transferred))
            }
        )
    }

    // MARK: - Shutdown

    func shutdown() async throws {
        try await awsClient.shutdown()
    }
}

// MARK: - RemoteFileService Conformance

extension S3Service: RemoteFileService {
    static func describeError(_ error: Error) -> String {
        S3ServiceError.describe(error)
    }

    func listContainers() async throws -> [RemoteItem] {
        try await listBuckets()
    }

    func listItems(container: String, path: String?) async throws -> [RemoteItem] {
        try await listObjects(bucket: container, prefix: path)
    }

    func listAllFiles(container: String, path: String) async throws -> [RemoteItem] {
        try await listAllObjects(bucket: container, prefix: path)
    }

    func upload(
        localURL: URL,
        container: String,
        remotePath: String,
        progress: (@Sendable (Double) -> Void)?
    ) async throws {
        try await upload(localURL: localURL, bucket: container, key: remotePath, progress: progress)
    }

    func download(
        container: String,
        remotePath: String,
        to localURL: URL,
        progress: (@Sendable (Double) -> Void)?
    ) async throws {
        try await download(bucket: container, key: remotePath, to: localURL, progress: progress)
    }

    func deleteItem(container: String, path: String, isDirectory: Bool) async throws {
        if isDirectory {
            try await deleteFolder(bucket: container, prefix: path)
        } else {
            try await deleteObject(bucket: container, key: path)
        }
    }

    func createFolder(container: String, path: String) async throws {
        try await createFolder(bucket: container, prefix: path)
    }

    func renameItem(container: String, oldPath: String, newPath: String, isDirectory: Bool) async throws {
        if isDirectory {
            try await copyFolder(bucket: container, sourcePrefix: oldPath, destPrefix: newPath)
            try await deleteFolder(bucket: container, prefix: oldPath)
        } else {
            try await renameObject(bucket: container, oldKey: oldPath, newKey: newPath)
        }
    }

    func copyItem(container: String, sourcePath: String, destinationPath: String, isDirectory: Bool) async throws {
        if isDirectory {
            try await copyFolder(bucket: container, sourcePrefix: sourcePath, destPrefix: destinationPath)
        } else {
            try await copyObject(bucket: container, sourceKey: sourcePath, destinationKey: destinationPath)
        }
    }
}
