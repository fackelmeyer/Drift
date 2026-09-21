//
//  BrowserState.swift
//  Drift
//
//  Created by Jonas Fackelmeyer on 20.04.26.
//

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

    struct ClipboardState {
        let items: [RemoteItem]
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
        let folders = sorted.filter { $0.isDirectory }
        let files = sorted.filter { !$0.isDirectory }
        return sortAscending ? folders + files : folders + files.reversed()
    }

    // MARK: - S3 Connection

    func connect(to connection: S3Connection, secretKey: String) async {
        await shutdownOldService()

        let s3Service = S3Service(connection: connection, secretAccessKey: secretKey)
        self.service = s3Service
        self.connectionID = connection.id
        self.connectionType = .s3
        self.serviceCapabilities = .s3
        self.error = nil
        self.selectedItemIDs = []
        self.selectedItem = nil

        ServiceRegistry.shared.register(s3Service, for: connection.id, type: .s3, capabilities: .s3)

        if let bucket = connection.defaultBucket, !bucket.isEmpty {
            self.currentBucket = bucket
            self.currentPrefix = nil
            self.pathComponents = [bucket]
        } else {
            self.currentBucket = nil
            self.currentPrefix = nil
            self.pathComponents = []
        }

        await refresh()
    }

    // MARK: - SFTP Connection

    func connect(to sftpConnection: SFTPConnection, credential: String) async {
        await shutdownOldService()

        let sftpService = SFTPService(connection: sftpConnection)
        let initialPath = sftpConnection.initialDirectory ?? "/"

        // Connect AND immediately list — no gap between SFTP open and first operation
        let initialItems: [RemoteItem]
        do {
            if sftpConnection.authMethod == .privateKey, let keyPath = sftpConnection.privateKeyPath {
                let keyData = try Data(contentsOf: URL(fileURLWithPath: keyPath))
                try await sftpService.connect(privateKeyData: keyData, passphrase: credential.isEmpty ? nil : credential)
            } else {
                try await sftpService.connect(password: credential)
            }
            // List immediately after connect — mirrors the working test connection flow
            initialItems = try await sftpService.listItems(container: "/", path: initialPath)
        } catch {
            self.error = SFTPService.describeError(error)
            try? await sftpService.shutdown()
            return
        }

        self.service = sftpService
        self.connectionID = sftpConnection.id
        self.connectionType = .sftp
        self.serviceCapabilities = .sftp
        self.error = nil
        self.selectedItemIDs = []
        self.selectedItem = nil

        ServiceRegistry.shared.register(sftpService, for: sftpConnection.id, type: .sftp, capabilities: .sftp)

        // Set up path state
        self.currentBucket = "/"
        self.currentPrefix = initialPath == "/" ? nil : initialPath
        if initialPath == "/" {
            self.pathComponents = ["/"]
        } else {
            self.pathComponents = ["/"] + initialPath.split(separator: "/").map(String.init)
        }

        // Use the already-loaded items — no second SFTP call needed
        self.items = initialItems
        self.isLoading = false
    }

    // MARK: - Disconnect

    func disconnect() async {
        if let id = connectionID {
            ServiceRegistry.shared.unregister(connectionID: id)
        }
        try? await service?.shutdown()
        service = nil
        connectionID = nil
        connectionType = nil
        serviceCapabilities = nil
        currentBucket = nil
        currentPrefix = nil
        pathComponents = []
        items = []
        selectedItem = nil
        selectedItemIDs = []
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
        isLoading = true
        error = nil
        searchText = ""
        selectedItemIDs = []
        selectedItem = nil

        if isSFTP {
            // SFTP: load initial directory contents
            let initialPath = currentPrefix ?? "/"
            do {
                items = try await service.listItems(container: "/", path: initialPath == "/" ? "/" : initialPath)
                currentBucket = "/"
                if initialPath == "/" {
                    currentPrefix = nil
                    pathComponents = ["/"]
                }
            } catch {
                self.error = SFTPService.describeError(error)
            }
        } else {
            do {
                items = try await service.listContainers()
                currentBucket = nil
                currentPrefix = nil
                pathComponents = []
            } catch {
                self.error = S3ServiceError.describe(error)
            }
        }
        isLoading = false
    }

    func navigateToBucket(_ bucket: String) async {
        if isSFTP {
            // For SFTP, "bucket" is a directory path
            currentBucket = "/"
            currentPrefix = bucket == "/" ? nil : bucket
            pathComponents = ["/"]
            if bucket != "/" {
                pathComponents.append(contentsOf: bucket.split(separator: "/").map(String.init))
            }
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
            // SFTP: path components from absolute path
            let cleanPath = prefix.hasSuffix("/") ? String(prefix.dropLast()) : prefix
            let folderName = String(cleanPath.split(separator: "/").last ?? Substring(cleanPath))
            pathComponents.append(folderName)
        } else {
            let folderName = String(prefix.dropLast().split(separator: "/").last ?? Substring(prefix))
            pathComponents.append(folderName)
        }
        await loadCurrentPath()
    }

    func navigateUp() async {
        if isSFTP {
            guard pathComponents.count > 1 else { return }
            pathComponents.removeLast()
            if pathComponents.count <= 1 {
                currentPrefix = nil
            } else {
                currentPrefix = "/" + pathComponents.dropFirst().joined(separator: "/") + "/"
            }
            await loadCurrentPath()
        } else {
            guard pathComponents.count > 1 else {
                await loadBuckets()
                return
            }
            pathComponents.removeLast()
            if pathComponents.count == 1 {
                currentPrefix = nil
            } else {
                let prefix = pathComponents.dropFirst().joined(separator: "/") + "/"
                currentPrefix = prefix
            }
            await loadCurrentPath()
        }
    }

    func navigateToPathComponent(at index: Int) async {
        guard index < pathComponents.count else { return }
        if isSFTP {
            if index == 0 {
                currentPrefix = nil
                pathComponents = ["/"]
            } else {
                pathComponents = Array(pathComponents.prefix(index + 1))
                currentPrefix = "/" + pathComponents.dropFirst().joined(separator: "/") + "/"
            }
        } else {
            if index == 0 {
                currentPrefix = nil
                pathComponents = [pathComponents[0]]
            } else {
                pathComponents = Array(pathComponents.prefix(index + 1))
                let prefix = pathComponents.dropFirst().joined(separator: "/") + "/"
                currentPrefix = prefix
            }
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

    private func loadCurrentPath() async {
        guard let service, let bucket = currentBucket else { return }
        isLoading = true
        error = nil
        searchText = ""
        selectedItemIDs = []
        selectedItem = nil

        let listPath: String?
        if isSFTP {
            listPath = currentPrefix ?? "/"
        } else {
            listPath = currentPrefix
        }

        do {
            items = try await service.listItems(container: bucket, path: listPath)
        } catch {
            let description = describeServiceError(error)
            if isS3 && description.contains("NoSuchBucket") {
                self.error = "Bucket \"\(bucket)\" not found — showing bucket list"
                currentBucket = nil
                currentPrefix = nil
                pathComponents = []
                await loadBuckets()
                return
            }
            self.error = description
        }
        isLoading = false
    }

    // MARK: - Operations

    func createFolder(name: String) async {
        guard let service, let bucket = currentBucket else { return }
        let prefix: String
        if isSFTP {
            let basePath = currentPrefix ?? "/"
            prefix = basePath.hasSuffix("/") ? basePath + name : basePath + "/" + name
        } else {
            prefix = (currentPrefix ?? "") + name
        }
        do {
            try await service.createFolder(container: bucket, path: prefix)
            await refresh()
        } catch {
            self.error = describeServiceError(error)
        }
    }

    func deleteItem(_ item: RemoteItem) async {
        guard let service, let bucket = currentBucket else { return }
        do {
            try await service.deleteItem(container: bucket, path: item.id, isDirectory: item.isDirectory)
            items.removeAll { $0.id == item.id }
            if selectedItem?.id == item.id {
                selectedItem = nil
            }
            selectedItemIDs.remove(item.id)
        } catch {
            self.error = describeServiceError(error)
        }
    }

    /// Confirm and delete multiple items (files and folders)
    func confirmDelete(_ items: [RemoteItem]) {
        itemsToDelete = items
        showDeleteConfirmation = true
    }

    func executeDelete() async {
        for item in itemsToDelete {
            await deleteItem(item)
        }
        itemsToDelete = []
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
                    localURL: destinationFolder.appendingPathComponent(item.name),
                    totalBytes: item.size ?? 0
                ))
            case .folder:
                let folderURL = destinationFolder.appendingPathComponent(item.name, isDirectory: true)
                plan.directories.append(folderURL)
                let files = try await service.listAllFiles(container: bucket, path: item.id)
                for file in files {
                    let relative = file.id.hasPrefix(item.id)
                        ? String(file.id.dropFirst(item.id.count))
                        : file.name
                    var localURL = folderURL
                    for component in relative.split(separator: "/") {
                        localURL.appendPathComponent(String(component))
                    }
                    plan.requests.append(DownloadRequest(
                        remotePath: file.id,
                        localURL: localURL,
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
            showPresignedURLSheet = true
        } catch {
            self.error = S3ServiceError.describe(error)
        }
    }

    // MARK: - File Preview

    func previewItem(_ item: RemoteItem) async {
        guard let service, let bucket = currentBucket, !item.isDirectory else { return }
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("DriftPreview", isDirectory: true)
        try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        let tempURL = tempDir.appendingPathComponent(item.name)

        do {
            try await service.download(container: bucket, remotePath: item.id, to: tempURL, progress: nil)
            previewURL = tempURL
        } catch {
            self.error = describeServiceError(error)
        }
    }

    func loadThumbnail(for item: RemoteItem) async {
        guard let service, let bucket = currentBucket, item.isPreviewable else {
            previewImageData = nil
            return
        }
        guard let size = item.size, size <= 10 * 1024 * 1024 else {
            previewImageData = nil
            return
        }
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("DriftThumbnails", isDirectory: true)
        try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        let tempURL = tempDir.appendingPathComponent(item.name)

        do {
            if !FileManager.default.fileExists(atPath: tempURL.path) {
                try await service.download(container: bucket, remotePath: item.id, to: tempURL, progress: nil)
            }
            previewImageData = try Data(contentsOf: tempURL)
        } catch {
            previewImageData = nil
        }
    }

    // MARK: - Rename

    func startRename(_ item: RemoteItem) {
        itemToRename = item
        renameText = item.name
        showRenameAlert = true
    }

    func executeRename() async {
        guard let service, let bucket = currentBucket,
              let item = itemToRename else { return }
        let newName = renameText.trimmingCharacters(in: .whitespaces)
        guard !newName.isEmpty, newName != item.name else { return }

        let prefix = currentPrefix ?? (isSFTP ? "/" : "")
        do {
            if item.isDirectory {
                if isSFTP {
                    let oldPath = item.id
                    let basePath = prefix.hasSuffix("/") ? prefix : prefix + "/"
                    let newPath = basePath + newName
                    try await service.renameItem(container: bucket, oldPath: oldPath, newPath: newPath, isDirectory: true)
                } else {
                    let oldPrefix = item.id
                    let newPrefix = prefix + newName + "/"
                    try await service.renameItem(container: bucket, oldPath: oldPrefix, newPath: newPrefix, isDirectory: true)
                }
            } else {
                if isSFTP {
                    let basePath = prefix.hasSuffix("/") ? prefix : prefix + "/"
                    let newPath = basePath + newName
                    try await service.renameItem(container: bucket, oldPath: item.id, newPath: newPath, isDirectory: false)
                } else {
                    let newKey = prefix + newName
                    try await service.renameItem(container: bucket, oldPath: item.id, newPath: newKey, isDirectory: false)
                }
            }
            await refresh()
        } catch {
            self.error = describeServiceError(error)
        }
        itemToRename = nil
    }

    // MARK: - Clipboard (Copy/Move) — S3 only

    func copyItems() {
        guard canCopyPaste, let bucket = currentBucket else { return }
        let selected = items.filter { selectedItemIDs.contains($0.id) }
        guard !selected.isEmpty else { return }
        clipboard = ClipboardState(
            items: selected,
            sourceBucket: bucket,
            sourcePrefix: currentPrefix,
            operation: .copy
        )
    }

    func cutItems() {
        guard canCopyPaste, let bucket = currentBucket else { return }
        let selected = items.filter { selectedItemIDs.contains($0.id) }
        guard !selected.isEmpty else { return }
        clipboard = ClipboardState(
            items: selected,
            sourceBucket: bucket,
            sourcePrefix: currentPrefix,
            operation: .cut
        )
    }

    func paste() async {
        guard canCopyPaste, let service, let bucket = currentBucket,
              let clip = clipboard else { return }
        let destPrefix = currentPrefix ?? ""

        do {
            for item in clip.items {
                if item.isDirectory {
                    let destFolderPrefix = destPrefix + item.name + "/"
                    try await service.copyItem(container: clip.sourceBucket, sourcePath: item.id, destinationPath: destFolderPrefix, isDirectory: true)
                } else {
                    let destKey = destPrefix + item.name
                    try await service.copyItem(container: bucket, sourcePath: item.id, destinationPath: destKey, isDirectory: false)
                }
            }

            if clip.operation == .cut {
                for item in clip.items {
                    try await service.deleteItem(container: clip.sourceBucket, path: item.id, isDirectory: item.isDirectory)
                }
                clipboard = nil
            }

            await refresh()
        } catch {
            self.error = describeServiceError(error)
        }
    }

    // MARK: - Bookmarks

    func bookmarkCurrentLocation() {
        guard let connectionID, let bucket = currentBucket else { return }
        let name = pathComponents.last ?? bucket
        let bookmark = Bookmark(
            connectionID: connectionID,
            name: name,
            bucket: bucket,
            prefix: currentPrefix
        )
        BookmarkStore.shared.add(bookmark)
    }

    func navigateToBookmark(_ bookmark: Bookmark) async {
        currentBucket = bookmark.bucket
        currentPrefix = bookmark.prefix
        if isSFTP {
            pathComponents = ["/"]
            if let prefix = bookmark.prefix {
                let parts = prefix.split(separator: "/").map(String.init)
                pathComponents.append(contentsOf: parts)
            }
        } else {
            pathComponents = [bookmark.bucket]
            if let prefix = bookmark.prefix {
                let parts = prefix.split(separator: "/").map(String.init)
                pathComponents.append(contentsOf: parts)
            }
        }
        await refresh()
    }

    // MARK: - Text Editor

    func editItem(_ item: RemoteItem) async {
        guard let service, let bucket = currentBucket, item.isTextEditable else { return }
        editingItem = item
        editorError = nil
        isEditorLoading = true
        showTextEditor = true

        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("DriftEditor", isDirectory: true)
        try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        let tempURL = tempDir.appendingPathComponent(item.name)

        do {
            try await service.download(container: bucket, remotePath: item.id, to: tempURL, progress: nil)
            let text = try String(contentsOf: tempURL, encoding: .utf8)
            editorText = text
            editorOriginalText = text
        } catch {
            editorError = describeServiceError(error)
        }
        isEditorLoading = false
    }

    func saveEditedItem() async {
        guard let service, let bucket = currentBucket, let item = editingItem else { return }
        isEditorSaving = true
        editorError = nil

        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("DriftEditor", isDirectory: true)
        let tempURL = tempDir.appendingPathComponent(item.name)

        do {
            try editorText.write(to: tempURL, atomically: true, encoding: .utf8)
            try await service.upload(localURL: tempURL, container: bucket, remotePath: item.id, progress: nil)
            editorOriginalText = editorText
            showTextEditor = false
            editingItem = nil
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
    }

    var editorHasUnsavedChanges: Bool {
        editorText != editorOriginalText
    }

    // MARK: - Private Helpers

    private func shutdownOldService() async {
        if let oldService = service, let oldID = connectionID {
            ServiceRegistry.shared.unregister(connectionID: oldID)
            try? await oldService.shutdown()
        }
        service = nil
        connectionID = nil
        connectionType = nil
        serviceCapabilities = nil
    }

    private func describeServiceError(_ error: Error) -> String {
        switch connectionType {
        case .sftp:
            return SFTPService.describeError(error)
        case .s3, .none:
            return S3ServiceError.describe(error)
        }
    }
}
