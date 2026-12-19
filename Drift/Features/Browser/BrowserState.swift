//
//  BrowserState.swift
//  Drift
//
//  Created by Jonas Fackelmeyer on 20.04.26.
//

import CryptoKit
import Foundation
import NIOCore
import SwiftUI

@Observable
@MainActor
final class BrowserState {
    var items: [RemoteItem] = []
    var selectedItem: RemoteItem?
    var selectedItemIDs: Set<String> = []
    var currentBucket: String?
    var currentPrefix: String?
    var pathComponents: [String] = []
    var isLoading: Bool = false
    var isConnecting: Bool = false
    var error: String?
    var showUploadPicker: Bool = false
    var showNewFolderAlert: Bool = false
    var newFolderName: String = ""
    var sortOrder: SortOrder = .name
    var sortAscending: Bool = true
    var searchText: String = ""

    // Delete confirmation
    var showDeleteConfirmation: Bool = false
    var itemsToDelete: [RemoteItem] = []

    // Presigned URL
    var presignedURL: String?
    var presignedURLItem: RemoteItem?
    var showPresignedURLSheet: Bool = false
    var presignedURLExpiration: Int = 3600 // seconds

    // File preview
    var previewURL: URL?
    var previewImageData: Data?

    // Rename
    var showRenameAlert: Bool = false
    var renameText: String = ""
    var itemToRename: RemoteItem?

    // Clipboard (Copy/Move)
    var clipboard: ClipboardState?

    // Sync
    var showSyncSheet: Bool = false

    // Multi-file download (listing folders recursively before queueing)
    var isPreparingDownload: Bool = false

    // Text editor
    var showTextEditor: Bool = false
    var editorText: String = ""
    var editorOriginalText: String = ""
    var editingItem: RemoteItem?
    var isEditorLoading: Bool = false
    var isEditorSaving: Bool = false
    var editorError: String?
    @ObservationIgnored private var editorFileURL: URL?

    struct ClipboardState {
        let items: [RemoteItem]
        let connectionID: UUID
        let sourceBucket: String
        let sourcePrefix: String?
        let operation: ClipboardOperation
    }

    enum ClipboardOperation {
        case copy, cut
    }

    // MARK: - Service Abstraction

    private var service: (any RemoteFileService)?
    private var connectionID: UUID?
    private(set) var connectionType: ConnectionType?
    private(set) var serviceCapabilities: ServiceCapabilities?

    /// Incremented for every listing and connection attempt. A response is applied only if its
    /// token is still current, so a slow listing can't overwrite the folder the user moved to since.
    @ObservationIgnored private var requestGeneration = 0

    // MARK: - Capability Properties

    var canGeneratePresignedURL: Bool { serviceCapabilities?.supportsPresignedURLs ?? false }
    var canViewVersions: Bool { serviceCapabilities?.supportsVersioning ?? false }
    var canEditTags: Bool { serviceCapabilities?.supportsTagging ?? false }
    var canSync: Bool { serviceCapabilities?.supportsSync ?? false }
    var canCopyPaste: Bool { serviceCapabilities?.supportsServerSideCopy ?? false }
    var isS3: Bool { connectionType == .s3 }
    var isSFTP: Bool { connectionType == .sftp }

    enum SortOrder: String, CaseIterable {
        case name = "Name"
        case size = "Size"
        case date = "Date"
    }

    var sortedItems: [RemoteItem] {
        let filtered = searchText.isEmpty
            ? items
            : items.filter { $0.name.localizedCaseInsensitiveContains(searchText) }
        let sorted: [RemoteItem]
        switch sortOrder {
        case .name:
            sorted = filtered.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        case .size:
            sorted = filtered.sorted { ($0.size ?? 0) < ($1.size ?? 0) }
        case .date:
            sorted = filtered.sorted { ($0.lastModified ?? .distantPast) < ($1.lastModified ?? .distantPast) }
        }
        let folders = sorted.filter(\.isDirectory)
        let files = sorted.filter { !$0.isDirectory }
        return sortAscending ? folders + files : folders + files.reversed()
    }

    // MARK: - Connect

    func connect(to connection: S3Connection, secretKey: String) async {
        let token = beginConnecting(to: connection.id)
        let s3Service = S3Service(connection: connection, secretAccessKey: secretKey)
        guard token == requestGeneration else {
            try? await s3Service.shutdown()
            return
        }
        activate(s3Service, id: connection.id, type: .s3, capabilities: .s3)

        if let bucket = connection.defaultBucket, !bucket.isEmpty {
            currentBucket = bucket
            pathComponents = [bucket]
        }
        isConnecting = false
        await refresh()
    }

    func connect(to sftpConnection: SFTPConnection, credential: String) async {
        let token = beginConnecting(to: sftpConnection.id)
        let sftpService = SFTPService(connection: sftpConnection)
        let initialPath = sftpConnection.initialDirectory ?? "/"

        let initialItems: [RemoteItem]
        do {
            let authentication: SFTPAuthentication
            if sftpConnection.authMethod == .privateKey {
                authentication = .privateKey(
                    try sftpConnection.readPrivateKey(),
                    passphrase: credential.isEmpty ? nil : credential
                )
            } else {
                authentication = .password(credential)
            }
            try await sftpService.connect(authentication)
            initialItems = try await sftpService.listItems(container: "/", path: initialPath)
        } catch {
            try? await sftpService.shutdown()
            guard token == requestGeneration else { return }
            self.error = SFTPService.describeError(error)
            isConnecting = false
            isLoading = false
            return
        }

        // The user may have picked another connection while this one was connecting.
        guard token == requestGeneration else {
            try? await sftpService.shutdown()
            return
        }
        activate(sftpService, id: sftpConnection.id, type: .sftp, capabilities: .sftp)
        currentBucket = "/"
        currentPrefix = initialPath == "/" ? nil : initialPath
        pathComponents = Self.sftpPathComponents(for: initialPath)
        items = initialItems
        isConnecting = false
        isLoading = false
    }

    /// Resets browsing state and invalidates in-flight requests before a new connection.
    private func beginConnecting(to id: UUID) -> Int {
        requestGeneration += 1
        // Services of other connections stay registered so their running transfers continue.
        service = nil
        connectionID = id
        connectionType = nil
        serviceCapabilities = nil
        resetBrowsingState()
        isConnecting = true
        isLoading = true
        return requestGeneration
    }

    /// Makes `newService` the browsed service. Internal (not private) so tests can inject a fake.
    func activate(_ newService: any RemoteFileService, id: UUID, type: ConnectionType, capabilities: ServiceCapabilities) {
        let replaced = ServiceRegistry.shared.register(newService, for: id, type: type, capabilities: capabilities)
        if let replaced {
            Task { try? await replaced.shutdown() }
        }
        service = newService
        connectionID = id
        connectionType = type
        serviceCapabilities = capabilities
        error = nil
    }

    private func resetBrowsingState() {
        items = []
        selectedItem = nil
        selectedItemIDs = []
        currentBucket = nil
        currentPrefix = nil
        pathComponents = []
        searchText = ""
        previewImageData = nil
        error = nil
    }

    // MARK: - Disconnect

    /// Disconnects the browsed connection and shuts its service down (running transfers on it stop).
    func disconnect() async {
        requestGeneration += 1
        let id = connectionID
        service = nil
        connectionID = nil
        connectionType = nil
        serviceCapabilities = nil
        clipboard = nil
        isConnecting = false
        isLoading = false
        resetBrowsingState()
        if let id {
            await ServiceRegistry.shared.shutdown(connectionID: id)
        }
    }

    var isConnected: Bool {
        service != nil
    }

    var activeConnectionID: UUID? {
        connectionID
    }

    // MARK: - Navigation

    func loadBuckets() async {
        guard let service else { return }
        if isSFTP {
            currentBucket = "/"
            currentPrefix = nil
            pathComponents = ["/"]
            await loadCurrentPath()
            return
        }

        let token = beginRequest()
        do {
            let buckets = try await service.listContainers()
            guard token == requestGeneration else { return }
            items = buckets
            currentBucket = nil
            currentPrefix = nil
            pathComponents = []
        } catch {
            guard token == requestGeneration else { return }
            self.error = describeServiceError(error)
        }
        isLoading = false
    }

    func navigateToBucket(_ bucket: String) async {
        if isSFTP {
            // For SFTP the "bucket" row is the start directory.
            currentBucket = "/"
            currentPrefix = bucket == "/" ? nil : bucket
            pathComponents = Self.sftpPathComponents(for: bucket)
        } else {
            currentBucket = bucket
            currentPrefix = nil
            pathComponents = [bucket]
        }
        await loadCurrentPath()
    }

    func navigateToFolder(_ prefix: String) async {
        currentPrefix = prefix
        if isSFTP {
            pathComponents = Self.sftpPathComponents(for: prefix)
        } else if let bucket = currentBucket {
            pathComponents = [bucket] + prefix.split(separator: "/").map(String.init)
        }
        await loadCurrentPath()
    }

    func navigateUp() async {
        if isSFTP {
            guard pathComponents.count > 1 else { return }
            await navigateToPathComponent(at: pathComponents.count - 2)
        } else {
            guard pathComponents.count > 1 else {
                await loadBuckets()
                return
            }
            await navigateToPathComponent(at: pathComponents.count - 2)
        }
    }

    func navigateToPathComponent(at index: Int) async {
        guard pathComponents.indices.contains(index) else { return }
        pathComponents = Array(pathComponents.prefix(index + 1))
        if isSFTP {
            currentPrefix = index == 0 ? nil : "/" + pathComponents.dropFirst().joined(separator: "/") + "/"
        } else {
            currentPrefix = index == 0 ? nil : pathComponents.dropFirst().joined(separator: "/") + "/"
        }
        await loadCurrentPath()
    }

    func refresh() async {
        if currentBucket != nil {
            await loadCurrentPath()
        } else {
            await loadBuckets()
        }
    }

    /// Starts a request: invalidates older ones and shows the loading state.
    private func beginRequest() -> Int {
        requestGeneration += 1
        isLoading = true
        error = nil
        searchText = ""
        selectedItemIDs = []
        selectedItem = nil
        return requestGeneration
    }

    private func loadCurrentPath() async {
        guard let service, let bucket = currentBucket else { return }
        let token = beginRequest()
        let listPath = isSFTP ? (currentPrefix ?? "/") : currentPrefix

        do {
            let listed = try await service.listItems(container: bucket, path: listPath)
            guard token == requestGeneration else { return }
            items = listed
        } catch {
            guard token == requestGeneration else { return }
            let description = describeServiceError(error)
            if isS3 && description.contains("NoSuchBucket") {
                currentBucket = nil
                currentPrefix = nil
                pathComponents = []
                await loadBuckets()
                self.error = "Bucket \"\(bucket)\" not found"
                return
            }
            self.error = description
        }
        isLoading = false
    }

    private static func sftpPathComponents(for path: String) -> [String] {
        ["/"] + path.split(separator: "/").map(String.init)
    }

    // MARK: - Path Helpers

    /// Full remote path for a new child named `name` in the current folder.
    private func childPath(named name: String, isDirectory: Bool = false) -> String {
        let base: String
        if isSFTP {
            base = RemotePath.joinSFTP(currentPrefix ?? "/", name)
        } else {
            base = (currentPrefix ?? "") + name
        }
        return isDirectory ? base + "/" : base
    }

    // MARK: - Operations

    func createFolder(name: String) async {
        guard let service, let bucket = currentBucket else { return }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard RemotePath.isValidItemName(trimmed) else {
            error = "\"\(name)\" is not a valid folder name. Names cannot be empty or contain \"/\"."
            return
        }
        guard !items.contains(where: { $0.name == trimmed }) else {
            error = "An item named \"\(trimmed)\" already exists here."
            return
        }
        do {
            try await service.createFolder(container: bucket, path: childPath(named: trimmed))
            await refresh()
        } catch {
            self.error = describeServiceError(error)
        }
    }

    /// Confirm and delete multiple items (files and folders)
    func confirmDelete(_ items: [RemoteItem]) {
        itemsToDelete = items.filter { $0.kind != .bucket }
        guard !itemsToDelete.isEmpty else { return }
        showDeleteConfirmation = true
    }

    func executeDelete() async {
        guard let service, let bucket = currentBucket else { return }
        let targets = itemsToDelete
        itemsToDelete = []
        var failures: [String] = []

        for item in targets {
            do {
                try await service.deleteItem(container: bucket, path: item.id, isDirectory: item.isDirectory)
                items.removeAll { $0.id == item.id }
                selectedItemIDs.remove(item.id)
                if selectedItem?.id == item.id { selectedItem = nil }
            } catch {
                failures.append("\(item.name): \(describeServiceError(error))")
            }
        }
        if !failures.isEmpty {
            error = failures.count == 1
                ? "Could not delete \(failures[0])"
                : "Could not delete \(failures.count) items. First error — \(failures[0])"
        }
    }

    // MARK: - Uploads

    /// Queues uploads for files and folders. Folders are uploaded recursively, keeping their structure.
    /// The target folder is captured up front, so navigating away while a large folder is being
    /// scanned cannot redirect the upload.
    func queueUploads(of urls: [URL], into transferQueue: TransferQueue) async {
        guard let bucket = currentBucket, let connectionID else { return }
        let targetPrefix = currentPrefix
        let isSFTP = isSFTP
        let roots = urls.filter(\.isFileURL)

        var unreadable: [URL] = []
        for root in roots {
            let scan = await Self.collectUploadableFiles(at: root)
            unreadable += scan.unreadable
            for file in scan.files {
                let remotePath = isSFTP
                    ? RemotePath.joinSFTP(targetPrefix ?? "/", file.relativePath)
                    : (targetPrefix ?? "") + file.relativePath
                transferQueue.queueUpload(
                    connectionID: connectionID,
                    localURL: file.url,
                    container: bucket,
                    remotePath: remotePath,
                    totalBytes: file.size,
                    accessRoot: root
                )
            }
        }
        if !unreadable.isEmpty {
            let names = unreadable.prefix(3).map(\.lastPathComponent).joined(separator: ", ")
            let more = unreadable.count > 3 ? " and \(unreadable.count - 3) more" : ""
            error = "Could not read \(names)\(more); those items were not uploaded."
        }
    }

    /// Scans off the main actor: enumerating a folder with thousands of files takes noticeable time.
    @concurrent
    nonisolated static func collectUploadableFiles(at root: URL) async -> UploadScan {
        let isScoped = root.startAccessingSecurityScopedResource()
        defer { if isScoped { root.stopAccessingSecurityScopedResource() } }
        return scanUploads(at: root)
    }

    nonisolated struct UploadFile: Equatable, Sendable {
        let url: URL
        /// Path relative to the upload target, using `/` separators.
        let relativePath: String
        let size: Int64
    }

    /// Result of expanding a dropped/picked URL: the files to upload plus everything that could
    /// not be read (unreadable folders, files without metadata), so nothing is skipped silently.
    nonisolated struct UploadScan: Sendable {
        var files: [UploadFile] = []
        var unreadable: [URL] = []
    }

    /// Expands a dropped/picked URL into regular files with their relative remote paths.
    nonisolated static func uploadableFiles(at url: URL, fileManager: FileManager = .default) -> [UploadFile] {
        scanUploads(at: url, fileManager: fileManager).files
    }

    nonisolated static func scanUploads(at url: URL, fileManager: FileManager = .default) -> UploadScan {
        let keys: [URLResourceKey] = [.isRegularFileKey, .isDirectoryKey, .fileSizeKey]
        guard let values = try? url.resourceValues(forKeys: Set(keys)) else {
            return UploadScan(unreadable: [url])
        }
        guard values.isDirectory == true else {
            let size = Int64(values.fileSize ?? 0)
            return UploadScan(files: [UploadFile(url: url, relativePath: url.lastPathComponent, size: size)])
        }

        let root = url.standardizedFileURL
        // The error handler runs synchronously during enumeration on this thread.
        nonisolated(unsafe) var unreadable: [URL] = []
        guard let enumerator = fileManager.enumerator(at: root, includingPropertiesForKeys: keys, errorHandler: { failedURL, _ in
            unreadable.append(failedURL)
            return true   // keep going with the rest of the tree
        }) else {
            return UploadScan(unreadable: [url])
        }

        var scan = UploadScan()
        for case let fileURL as URL in enumerator {
            guard let fileValues = try? fileURL.resourceValues(forKeys: Set(keys)) else {
                unreadable.append(fileURL)
                continue
            }
            guard fileValues.isRegularFile == true, fileURL.lastPathComponent != ".DS_Store" else { continue }
            let relativeComponents = fileURL.standardizedFileURL.pathComponents.dropFirst(root.pathComponents.count)
            let relativePath = ([root.lastPathComponent] + relativeComponents).joined(separator: "/")
            scan.files.append(UploadFile(url: fileURL, relativePath: relativePath, size: Int64(fileValues.fileSize ?? 0)))
        }
        scan.unreadable = unreadable
        return scan
    }

    // MARK: - Download Planning

    /// Local folders and file requests for a multi-item download.
    struct DownloadPlan {
        var directories: [URL] = []
        var requests: [DownloadRequest] = []
        var totalBytes: Int64 { requests.reduce(0) { $0 + $1.totalBytes } }
    }

    /// Expands the selection into one `DownloadRequest` per file, mirroring the remote
    /// folder structure below `destinationFolder`. Folders are listed recursively.
    /// Every remote name is sanitised, so keys like `../../x` cannot escape the destination.
    func planDownload(of items: [RemoteItem], into destinationFolder: URL) async throws -> DownloadPlan {
        guard let service, let bucket = currentBucket else { return DownloadPlan() }
        var plan = DownloadPlan()

        for item in items {
            switch item.kind {
            case .bucket:
                continue
            case .file:
                plan.requests.append(DownloadRequest(
                    remotePath: item.id,
                    localURL: destinationFolder.appendingPathComponent(RemotePath.safeLocalComponent(item.name)),
                    totalBytes: item.size ?? 0
                ))
            case .folder:
                let folderURL = destinationFolder.appendingPathComponent(
                    RemotePath.safeLocalComponent(item.name),
                    isDirectory: true
                )
                plan.directories.append(folderURL)
                let files = try await service.listAllFiles(container: bucket, path: item.id)
                let folderPrefix = item.id.hasSuffix("/") ? item.id : item.id + "/"
                for file in files {
                    let relative = file.id.hasPrefix(folderPrefix)
                        ? String(file.id.dropFirst(folderPrefix.count))
                        : file.name
                    plan.requests.append(DownloadRequest(
                        remotePath: file.id,
                        localURL: RemotePath.localURL(for: relative, under: folderURL),
                        totalBytes: file.size ?? 0
                    ))
                }
            }
        }
        return plan
    }

    /// Items currently selected in the file table.
    var selectedItems: [RemoteItem] {
        items.filter { selectedItemIDs.contains($0.id) }
    }

    /// Whether the current selection can be downloaded (files/folders inside a container).
    var canDownloadSelection: Bool {
        currentBucket != nil && selectedItems.contains { $0.kind != .bucket }
    }

    // MARK: - Presigned URL (S3 only)

    func generatePresignedURL(for item: RemoteItem) async {
        guard isS3, let connectionID,
              let s3 = ServiceRegistry.shared.s3Service(for: connectionID),
              let bucket = currentBucket else { return }
        do {
            let expires = TimeAmount.seconds(Int64(presignedURLExpiration))
            let url = try await s3.generatePresignedURL(bucket: bucket, key: item.id, expiresIn: expires)
            presignedURL = url.absoluteString
            presignedURLItem = item
            showPresignedURLSheet = true
        } catch {
            self.error = S3ServiceError.describe(error)
        }
    }

    /// Re-signs the link shown in the sheet after the expiration picker changed.
    func regeneratePresignedURL() async {
        guard let item = presignedURLItem else { return }
        await generatePresignedURL(for: item)
    }

    func dismissPresignedURL() {
        showPresignedURLSheet = false
        presignedURL = nil
        presignedURLItem = nil
    }

    // MARK: - File Preview

    func previewItem(_ item: RemoteItem) async {
        guard let service, let bucket = currentBucket, !item.isDirectory else { return }
        // One fresh folder per preview: Quick Look needs the real file name for the type, and
        // two files with the same name in different folders must not overwrite each other.
        let root = AppPaths.temporaryDirectory("DriftPreview")
        try? FileManager.default.removeItem(at: root)
        let folder = AppPaths.temporaryDirectory("DriftPreview/\(UUID().uuidString)")
        let tempURL = folder.appendingPathComponent(RemotePath.safeLocalComponent(item.name))

        do {
            try await service.download(container: bucket, remotePath: item.id, to: tempURL, progress: nil)
            previewURL = tempURL
        } catch {
            self.error = describeServiceError(error)
        }
    }

    func loadThumbnail(for item: RemoteItem) async {
        previewImageData = nil
        guard let service, let bucket = currentBucket, let connectionID, item.isImage,
              let size = item.size, size <= 10 * 1024 * 1024 else { return }

        let cacheURL = AppPaths.temporaryDirectory("DriftThumbnails")
            .appendingPathComponent(Self.cacheKey(connectionID: connectionID, bucket: bucket, item: item))
            .appendingPathExtension(RemotePath.safeLocalComponent((item.name as NSString).pathExtension))

        do {
            if !FileManager.default.fileExists(atPath: cacheURL.path) {
                try await service.download(container: bucket, remotePath: item.id, to: cacheURL, progress: nil)
            }
            let data = try Data(contentsOf: cacheURL)
            // Selection may have changed while downloading.
            guard !Task.isCancelled, selectedItem?.id == item.id else { return }
            previewImageData = data
        } catch {
            try? FileManager.default.removeItem(at: cacheURL)
        }
    }

    /// Stable cache key for an object version: changes when the object is modified.
    private static func cacheKey(connectionID: UUID, bucket: String, item: RemoteItem) -> String {
        let identity = [
            connectionID.uuidString,
            bucket,
            item.id,
            String(item.size ?? -1),
            String(item.lastModified?.timeIntervalSince1970 ?? 0),
        ].joined(separator: "\u{1F}")
        return SHA256.hash(data: Data(identity.utf8)).prefix(16).map { String(format: "%02x", $0) }.joined()
    }

    // MARK: - Rename

    func startRename(_ item: RemoteItem) {
        guard item.kind != .bucket else { return }
        itemToRename = item
        renameText = item.name
        showRenameAlert = true
    }

    func executeRename() async {
        guard let service, let bucket = currentBucket, let item = itemToRename else { return }
        itemToRename = nil
        let newName = renameText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard newName != item.name else { return }
        guard RemotePath.isValidItemName(newName) else {
            error = "\"\(renameText)\" is not a valid name. Names cannot be empty or contain \"/\"."
            return
        }
        guard !items.contains(where: { $0.name == newName }) else {
            error = "An item named \"\(newName)\" already exists here."
            return
        }

        let newPath = childPath(named: newName, isDirectory: item.isDirectory && isS3)
        do {
            try await service.renameItem(container: bucket, oldPath: item.id, newPath: newPath, isDirectory: item.isDirectory)
            await refresh()
        } catch {
            self.error = describeServiceError(error)
        }
    }

    // MARK: - Clipboard (Copy/Move) — S3 only

    func copyItems() {
        setClipboard(.copy)
    }

    func cutItems() {
        setClipboard(.cut)
    }

    private func setClipboard(_ operation: ClipboardOperation) {
        guard canCopyPaste, let bucket = currentBucket, let connectionID else { return }
        let selected = items.filter { selectedItemIDs.contains($0.id) && $0.kind != .bucket }
        guard !selected.isEmpty else { return }
        clipboard = ClipboardState(
            items: selected,
            connectionID: connectionID,
            sourceBucket: bucket,
            sourcePrefix: currentPrefix,
            operation: operation
        )
    }

    var canPaste: Bool {
        canCopyPaste && currentBucket != nil && clipboard?.connectionID == connectionID && clipboard != nil
    }

    func paste() async {
        guard canPaste, let service, let bucket = currentBucket, let clip = clipboard else { return }
        let destinationPrefix = currentPrefix ?? ""
        let sameLocation = clip.sourceBucket == bucket && (clip.sourcePrefix ?? "") == destinationPrefix

        // Moving into the same folder is a no-op; never copy-then-delete onto the same key.
        if clip.operation == .cut && sameLocation {
            clipboard = nil
            return
        }

        do {
            for item in clip.items {
                let name = sameLocation ? uniqueCopyName(for: item.name) : item.name
                let destination = destinationPrefix + name + (item.isDirectory ? "/" : "")
                if item.isDirectory && clip.sourceBucket == bucket && RemotePath.isSameOrDescendant(destination, of: item.id) {
                    throw S3ServiceError.copyIntoItself(source: item.name)
                }
                try await service.copyItem(
                    sourceContainer: clip.sourceBucket,
                    sourcePath: item.id,
                    destinationContainer: bucket,
                    destinationPath: destination,
                    isDirectory: item.isDirectory
                )
                if clip.operation == .cut {
                    try await service.deleteItem(container: clip.sourceBucket, path: item.id, isDirectory: item.isDirectory)
                }
            }
            if clip.operation == .cut {
                clipboard = nil
            }
            await refresh()
        } catch {
            // Refresh first: starting a new listing clears `error`, which would hide this one.
            let message = describeServiceError(error)
            await refresh()
            self.error = message
        }
    }

    /// "report.pdf" → "report copy.pdf", "report copy 2.pdf", … (Finder's convention).
    private func uniqueCopyName(for name: String) -> String {
        let existing = Set(items.map(\.name))
        let ext = (name as NSString).pathExtension
        let stem = ext.isEmpty ? name : (name as NSString).deletingPathExtension
        var candidate = ext.isEmpty ? "\(stem) copy" : "\(stem) copy.\(ext)"
        var counter = 2
        while existing.contains(candidate) {
            candidate = ext.isEmpty ? "\(stem) copy \(counter)" : "\(stem) copy \(counter).\(ext)"
            counter += 1
        }
        return candidate
    }

    // MARK: - Bookmarks

    func bookmarkCurrentLocation() {
        guard let connectionID, let bucket = currentBucket else { return }
        let name = pathComponents.last ?? bucket
        BookmarkStore.shared.add(Bookmark(
            connectionID: connectionID,
            name: name,
            bucket: bucket,
            prefix: currentPrefix
        ))
    }

    func navigateToBookmark(_ bookmark: Bookmark) async {
        guard bookmark.connectionID == connectionID else { return }
        currentBucket = bookmark.bucket
        currentPrefix = bookmark.prefix
        let parts = bookmark.prefix?.split(separator: "/").map(String.init) ?? []
        pathComponents = (isSFTP ? ["/"] : [bookmark.bucket]) + parts
        await refresh()
    }

    // MARK: - Text Editor

    func editItem(_ item: RemoteItem) async {
        guard let service, let bucket = currentBucket, item.isTextEditable else { return }
        editingItem = item
        editorText = ""
        editorOriginalText = ""
        editorError = nil
        isEditorLoading = true
        showTextEditor = true

        let folder = AppPaths.temporaryDirectory("DriftEditor/\(UUID().uuidString)")
        let tempURL = folder.appendingPathComponent(RemotePath.safeLocalComponent(item.name))
        editorFileURL = tempURL

        do {
            try await service.download(container: bucket, remotePath: item.id, to: tempURL, progress: nil)
            let text = try String(contentsOf: tempURL, encoding: .utf8)
            guard editingItem?.id == item.id else { return }
            editorText = text
            editorOriginalText = text
        } catch is CocoaError {
            editorError = "The file is not valid UTF-8 text and cannot be edited here."
        } catch {
            editorError = describeServiceError(error)
        }
        isEditorLoading = false
    }

    func saveEditedItem() async {
        guard let service, let bucket = currentBucket, let item = editingItem, let tempURL = editorFileURL else { return }
        isEditorSaving = true
        editorError = nil

        do {
            let textToSave = editorText
            try textToSave.write(to: tempURL, atomically: true, encoding: .utf8)
            try await service.upload(localURL: tempURL, container: bucket, remotePath: item.id, progress: nil)
            editorOriginalText = textToSave
            closeEditor()
            await refresh()
        } catch {
            editorError = describeServiceError(error)
        }
        isEditorSaving = false
    }

    func closeEditor() {
        showTextEditor = false
        editingItem = nil
        editorText = ""
        editorOriginalText = ""
        editorError = nil
        if let folder = editorFileURL?.deletingLastPathComponent() {
            try? FileManager.default.removeItem(at: folder)
        }
        editorFileURL = nil
    }

    var editorHasUnsavedChanges: Bool {
        editorText != editorOriginalText
    }

    // MARK: - Private Helpers

    private func describeServiceError(_ error: Error) -> String {
        switch connectionType {
        case .sftp:
            return SFTPService.describeError(error)
        case .s3, .none:
            return S3ServiceError.describe(error)
        }
    }
}
