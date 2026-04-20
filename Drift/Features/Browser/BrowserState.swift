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

    private var s3Service: S3Service?
    private var connectionID: UUID?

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

    // MARK: - Connection

    func connect(to connection: S3Connection, secretKey: String) {
        // Shutdown old service to avoid AWSClient resource leak
        if let oldService = s3Service, let oldID = connectionID {
            S3ServiceRegistry.shared.unregister(connectionID: oldID)
            let serviceToShutdown = oldService
            Task { try? await serviceToShutdown.shutdown() }
        }

        let service = S3Service(connection: connection, secretAccessKey: secretKey)
        self.s3Service = service
        self.connectionID = connection.id
        self.error = nil
        self.selectedItemIDs = []
        self.selectedItem = nil

        // Register for transfer engine access
        S3ServiceRegistry.shared.register(service, for: connection.id)

        if let bucket = connection.defaultBucket, !bucket.isEmpty {
            self.currentBucket = bucket
            self.currentPrefix = nil
            self.pathComponents = [bucket]
        } else {
            self.currentBucket = nil
            self.currentPrefix = nil
            self.pathComponents = []
        }

        Task { await refresh() }
    }

    func disconnect() async {
        if let id = connectionID {
            S3ServiceRegistry.shared.unregister(connectionID: id)
        }
        try? await s3Service?.shutdown()
        s3Service = nil
        connectionID = nil
        currentBucket = nil
        currentPrefix = nil
        pathComponents = []
        items = []
        selectedItem = nil
        selectedItemIDs = []
    }

    var isConnected: Bool {
        s3Service != nil
    }

    var activeConnectionID: UUID? {
        connectionID
    }

    // MARK: - Navigation

    func loadBuckets() async {
        guard let s3Service else { return }
        isLoading = true
        error = nil
        searchText = ""
        selectedItemIDs = []
        selectedItem = nil
        do {
            items = try await s3Service.listBuckets()
            currentBucket = nil
            currentPrefix = nil
            pathComponents = []
        } catch {
            self.error = S3ServiceError.describe(error)
        }
        isLoading = false
    }

    func navigateToBucket(_ bucket: String) async {
        currentBucket = bucket
        currentPrefix = nil
        pathComponents = [bucket]
        await loadCurrentPath()
    }

    func navigateToFolder(_ prefix: String) async {
        currentPrefix = prefix
        let folderName = String(prefix.dropLast().split(separator: "/").last ?? Substring(prefix))
        pathComponents.append(folderName)
        await loadCurrentPath()
    }

    func navigateUp() async {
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

    func navigateToPathComponent(at index: Int) async {
        guard index < pathComponents.count else { return }
        if index == 0 {
            currentPrefix = nil
            pathComponents = [pathComponents[0]]
        } else {
            pathComponents = Array(pathComponents.prefix(index + 1))
            let prefix = pathComponents.dropFirst().joined(separator: "/") + "/"
            currentPrefix = prefix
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
        guard let s3Service, let bucket = currentBucket else { return }
        isLoading = true
        error = nil
        searchText = ""
        selectedItemIDs = []
        selectedItem = nil
        do {
            items = try await s3Service.listObjects(bucket: bucket, prefix: currentPrefix)
        } catch {
            let description = S3ServiceError.describe(error)
            if description.contains("NoSuchBucket") {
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
        guard let s3Service, let bucket = currentBucket else { return }
        let prefix = (currentPrefix ?? "") + name
        do {
            try await s3Service.createFolder(bucket: bucket, prefix: prefix)
            await refresh()
        } catch {
            self.error = S3ServiceError.describe(error)
        }
    }

    func deleteItem(_ item: RemoteItem) async {
        guard let s3Service, let bucket = currentBucket else { return }
        do {
            if item.isDirectory {
                try await s3Service.deleteFolder(bucket: bucket, prefix: item.id)
            } else {
                try await s3Service.deleteObject(bucket: bucket, key: item.id)
            }
            items.removeAll { $0.id == item.id }
            if selectedItem?.id == item.id {
                selectedItem = nil
            }
            selectedItemIDs.remove(item.id)
        } catch {
            self.error = S3ServiceError.describe(error)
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

    // MARK: - Presigned URL

    func generatePresignedURL(for item: RemoteItem) async {
        guard let s3Service, let bucket = currentBucket else { return }
        do {
            let expires = TimeAmount.seconds(Int64(presignedURLExpiration))
            let url = try await s3Service.generatePresignedURL(bucket: bucket, key: item.id, expiresIn: expires)
            presignedURL = url.absoluteString
            showPresignedURLSheet = true
        } catch {
            self.error = S3ServiceError.describe(error)
        }
    }

    // MARK: - File Preview

    func previewItem(_ item: RemoteItem) async {
        guard let s3Service, let bucket = currentBucket, !item.isDirectory else { return }
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("DriftPreview", isDirectory: true)
        try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        let tempURL = tempDir.appendingPathComponent(item.name)

        do {
            try await s3Service.download(bucket: bucket, key: item.id, to: tempURL)
            previewURL = tempURL
        } catch {
            self.error = S3ServiceError.describe(error)
        }
    }

    func loadThumbnail(for item: RemoteItem) async {
        guard let s3Service, let bucket = currentBucket, item.isPreviewable else {
            previewImageData = nil
            return
        }
        // Only load thumbnails for files under 10MB
        guard let size = item.size, size <= 10 * 1024 * 1024 else {
            previewImageData = nil
            return
        }
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("DriftThumbnails", isDirectory: true)
        try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        let tempURL = tempDir.appendingPathComponent(item.name)

        do {
            // Skip re-download if already cached
            if !FileManager.default.fileExists(atPath: tempURL.path) {
                try await s3Service.download(bucket: bucket, key: item.id, to: tempURL)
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
        guard let s3Service, let bucket = currentBucket,
              let item = itemToRename else { return }
        let newName = renameText.trimmingCharacters(in: .whitespaces)
        guard !newName.isEmpty, newName != item.name else { return }

        let prefix = currentPrefix ?? ""
        do {
            if item.isDirectory {
                let oldPrefix = item.id
                let newPrefix = prefix + newName + "/"
                try await s3Service.copyFolder(bucket: bucket, sourcePrefix: oldPrefix, destPrefix: newPrefix)
                try await s3Service.deleteFolder(bucket: bucket, prefix: oldPrefix)
            } else {
                let newKey = prefix + newName
                try await s3Service.renameObject(bucket: bucket, oldKey: item.id, newKey: newKey)
            }
            await refresh()
        } catch {
            self.error = S3ServiceError.describe(error)
        }
        itemToRename = nil
    }

    // MARK: - Clipboard (Copy/Move)

    func copyItems() {
        guard let bucket = currentBucket else { return }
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
        guard let bucket = currentBucket else { return }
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
        guard let s3Service, let bucket = currentBucket,
              let clip = clipboard else { return }
        let destPrefix = currentPrefix ?? ""

        do {
            for item in clip.items {
                if item.isDirectory {
                    let destFolderPrefix = destPrefix + item.name + "/"
                    try await s3Service.copyFolder(bucket: clip.sourceBucket, sourcePrefix: item.id, destPrefix: destFolderPrefix)
                } else {
                    let destKey = destPrefix + item.name
                    try await s3Service.copyObject(bucket: bucket, sourceKey: item.id, destinationKey: destKey)
                }
            }

            // If cut, delete sources after copy
            if clip.operation == .cut {
                for item in clip.items {
                    if item.isDirectory {
                        try await s3Service.deleteFolder(bucket: clip.sourceBucket, prefix: item.id)
                    } else {
                        try await s3Service.deleteObject(bucket: clip.sourceBucket, key: item.id)
                    }
                }
                clipboard = nil
            }

            await refresh()
        } catch {
            self.error = S3ServiceError.describe(error)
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
        pathComponents = [bookmark.bucket]
        if let prefix = bookmark.prefix {
            let parts = prefix.split(separator: "/").map(String.init)
            pathComponents.append(contentsOf: parts)
        }
        await refresh()
    }

    // MARK: - Text Editor

    func editItem(_ item: RemoteItem) async {
        guard let s3Service, let bucket = currentBucket, item.isTextEditable else { return }
        editingItem = item
        editorError = nil
        isEditorLoading = true
        showTextEditor = true

        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("DriftEditor", isDirectory: true)
        try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        let tempURL = tempDir.appendingPathComponent(item.name)

        do {
            try await s3Service.download(bucket: bucket, key: item.id, to: tempURL)
            let text = try String(contentsOf: tempURL, encoding: .utf8)
            editorText = text
            editorOriginalText = text
        } catch {
            editorError = S3ServiceError.describe(error)
        }
        isEditorLoading = false
    }

    func saveEditedItem() async {
        guard let s3Service, let bucket = currentBucket, let item = editingItem else { return }
        isEditorSaving = true
        editorError = nil

        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("DriftEditor", isDirectory: true)
        let tempURL = tempDir.appendingPathComponent(item.name)

        do {
            try editorText.write(to: tempURL, atomically: true, encoding: .utf8)
            try await s3Service.upload(localURL: tempURL, bucket: bucket, key: item.id)
            editorOriginalText = editorText
            showTextEditor = false
            editingItem = nil
        } catch {
            editorError = S3ServiceError.describe(error)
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
}
