import QuickLook
import SwiftUI
import UniformTypeIdentifiers

struct BrowserView: View {
    @Bindable var state: BrowserState
    let transferQueue: TransferQueue

    var body: some View {
        browserContent
            .modifier(BrowserDialogsModifier(state: state, transferQueue: transferQueue))
    }

    @ViewBuilder
    private var browserContent: some View {
        VStack(spacing: 0) {
            if !state.pathComponents.isEmpty {
                BreadcrumbBar(state: state)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(.bar)
                Divider()
            }

            // Action errors must not replace the listing the user is working in.
            if let error = state.error, !state.items.isEmpty, state.isConnected, !state.isLoading {
                BrowserErrorBanner(message: error) { state.error = nil }
                Divider()
            }

            if state.isLoading {
                ProgressView(state.isConnecting ? "Connecting…" : "Loading…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let error = state.error, state.items.isEmpty || !state.isConnected {
                BrowserErrorView(error: error, onRetry: state.isConnected ? { Task { await state.refresh() } } : nil)
            } else if state.items.isEmpty && state.isConnected {
                BrowserEmptyView(onUpload: state.currentBucket == nil ? nil : { state.showUploadPicker = true })
            } else if !state.isConnected {
                BrowserDisconnectedView()
            } else {
                FileTableView(state: state, transferQueue: transferQueue)
            }
        }
        .overlay {
            if state.isPreparingDownload {
                ProgressView("Preparing download…")
                    .padding(20)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
            }
        }
    }
}

// MARK: - Dialogs Modifier

/// Bundles all alerts, sheets, and overlays to keep BrowserView body lean for the type checker.
struct BrowserDialogsModifier: ViewModifier {
    @Bindable var state: BrowserState
    let transferQueue: TransferQueue

    func body(content: Content) -> some View {
        content
            .fileImporter(
                isPresented: $state.showUploadPicker,
                allowedContentTypes: [.item],
                allowsMultipleSelection: true
            ) { result in
                handleUpload(result)
            }
            .alert("New Folder", isPresented: $state.showNewFolderAlert) {
                TextField("Folder name", text: $state.newFolderName)
                Button("Create") {
                    let name = state.newFolderName
                    state.newFolderName = ""
                    Task { await state.createFolder(name: name) }
                }
                .disabled(!RemotePath.isValidItemName(state.newFolderName))
                Button("Cancel", role: .cancel) {
                    state.newFolderName = ""
                }
            }
            .alert("Rename", isPresented: $state.showRenameAlert) {
                TextField("New name", text: $state.renameText)
                Button("Rename") {
                    Task { await state.executeRename() }
                }
                .disabled(!RemotePath.isValidItemName(state.renameText))
                Button("Cancel", role: .cancel) {
                    state.itemToRename = nil
                }
            }
            .confirmationDialog(
                deleteConfirmationTitle,
                isPresented: $state.showDeleteConfirmation,
                titleVisibility: .visible
            ) {
                Button("Delete", role: .destructive) {
                    Task { await state.executeDelete() }
                }
                Button("Cancel", role: .cancel) {
                    state.itemsToDelete = []
                }
            } message: {
                deleteConfirmationMessage
            }
            .sheet(isPresented: $state.showPresignedURLSheet) {
                PresignedURLSheet(state: state)
            }
            .sheet(isPresented: $state.showTextEditor) {
                TextEditorSheet(state: state)
            }
            .quickLookPreview($state.previewURL)
    }

    private var deleteConfirmationTitle: String {
        let count = state.itemsToDelete.count
        if count == 1, let item = state.itemsToDelete.first {
            return "Delete \"\(item.name)\"?"
        }
        return "Delete \(count) items?"
    }

    @ViewBuilder
    private var deleteConfirmationMessage: some View {
        if state.itemsToDelete.contains(where: { $0.isDirectory }) {
            Text("Folders and their contents will be permanently deleted. This cannot be undone.")
        } else {
            Text("This cannot be undone.")
        }
    }

    private func handleUpload(_ result: Result<[URL], Error>) {
        switch result {
        case .success(let urls):
            Task { await state.queueUploads(of: urls, into: transferQueue) }
        case .failure(let error):
            state.error = "Could not open the selected files: \(error.localizedDescription)"
        }
    }
}

// MARK: - Breadcrumb Bar

struct BreadcrumbBar: View {
    @Bindable var state: BrowserState

    var body: some View {
        HStack(spacing: 4) {
            Button {
                Task { await state.loadBuckets() }
            } label: {
                Image(systemName: state.isSFTP ? "server.rack" : "tray.2.fill")
                    .font(.caption)
            }
            .buttonStyle(.plain)

            ForEach(Array(state.pathComponents.enumerated()), id: \.offset) { index, component in
                Image(systemName: "chevron.right")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)

                Button(component) {
                    Task { await state.navigateToPathComponent(at: index) }
                }
                .buttonStyle(.plain)
                .font(.callout)
                .fontWeight(index == state.pathComponents.count - 1 ? .semibold : .regular)
            }

            Spacer()

            if state.currentBucket != nil {
                Button {
                    state.bookmarkCurrentLocation()
                } label: {
                    Image(systemName: "bookmark.fill")
                        .font(.caption)
                }
                .buttonStyle(.plain)
                .help("Bookmark this location")
            }

            Picker("Sort", selection: $state.sortOrder) {
                ForEach(BrowserState.SortOrder.allCases, id: \.self) { order in
                    Text(order.rawValue).tag(order)
                }
            }
            .pickerStyle(.segmented)
            .frame(width: 200)

            Button {
                state.sortAscending.toggle()
            } label: {
                Image(systemName: state.sortAscending ? "arrow.up" : "arrow.down")
                    .font(.caption)
            }
            .buttonStyle(.plain)
        }
    }
}

// MARK: - File Table

struct FileTableView: View {
    @Bindable var state: BrowserState
    let transferQueue: TransferQueue

    var body: some View {
        tableWithModifiers
    }

    private var tableWithModifiers: some View {
        baseTable
            .dropDestination(for: URL.self) { (urls: [URL], _: CGPoint) -> Bool in
                return handleDropUpload(urls)
            }
            .contextMenu(forSelectionType: String.self) { ids in
                FileContextMenu(state: state, transferQueue: transferQueue, selectedIDs: ids)
            } primaryAction: { ids in
                handlePrimaryAction(ids)
            }
            .onChange(of: state.selectedItemIDs) { _, newValue in
                state.selectedItem = newValue.first.flatMap { id in
                    state.items.first { $0.id == id }
                }
            }
            .onKeyPress(.return) { handleReturnKey() }
            .onKeyPress(.space) { handleSpaceKey() }
            .onKeyPress(.delete) { handleDeleteKey() }
    }

    private var baseTable: some View {
        Table(of: RemoteItem.self, selection: $state.selectedItemIDs) {
            TableColumn("Name") { item in
                HStack(spacing: 6) {
                    Image(systemName: item.iconName)
                        .foregroundStyle(item.isDirectory ? Color.accentColor : Color.secondary)
                        .frame(width: 16)
                    Text(item.name)
                        .lineLimit(1)
                }
            }
            .width(min: 150, ideal: 300)

            TableColumn("Size") { item in
                Text(item.displaySize)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
            .width(min: 60, ideal: 80)

            TableColumn("Modified") { item in
                Text(item.displayDate)
                    .foregroundStyle(.secondary)
            }
            .width(min: 100, ideal: 150)

            TableColumn("Class") { item in
                Text(item.storageClass ?? "—")
                    .foregroundStyle(.tertiary)
                    .font(.caption)
            }
            .width(min: 60, ideal: 80)
        } rows: {
            ForEach(state.sortedItems) { item in
                TableRow(item)
            }
        }
    }

    // MARK: - Key Handlers

    private func handlePrimaryAction(_ selectedIDs: Set<String>) {
        guard let itemID = selectedIDs.first,
              let item = state.items.first(where: { $0.id == itemID }) else { return }
        if item.isDirectory {
            Task { await navigateToItem(item) }
        } else {
            Task { await state.previewItem(item) }
        }
    }

    private func handleReturnKey() -> KeyPress.Result {
        if let item = state.selectedItem, item.isDirectory {
            Task { await navigateToItem(item) }
            return .handled
        }
        return .ignored
    }

    private func handleSpaceKey() -> KeyPress.Result {
        if let item = state.selectedItem, !item.isDirectory {
            Task { await state.previewItem(item) }
            return .handled
        }
        return .ignored
    }

    private func handleDeleteKey() -> KeyPress.Result {
        let selected = state.selectedItems.filter { $0.kind != .bucket }
        if !selected.isEmpty {
            state.confirmDelete(selected)
            return .handled
        }
        return .ignored
    }

    // MARK: - Navigation

    private func navigateToItem(_ item: RemoteItem) async {
        switch item.kind {
        case .bucket:
            await state.navigateToBucket(item.id)
        case .folder:
            await state.navigateToFolder(item.id)
        case .file:
            break
        }
    }

    // MARK: - Drag & Drop

    /// Returns `false` when there is no folder to upload into (e.g. the bucket list is showing).
    private func handleDropUpload(_ urls: [URL]) -> Bool {
        guard state.currentBucket != nil else { return false }
        Task { await state.queueUploads(of: urls, into: transferQueue) }
        return true
    }
}

// MARK: - Context Menu (separate struct for type-checker)

struct FileContextMenu: View {
    var state: BrowserState
    let transferQueue: TransferQueue
    let selectedIDs: Set<String>

    private var downloader: DownloadCoordinator {
        DownloadCoordinator(state: state, transferQueue: transferQueue)
    }

    var body: some View {
        let selectedItems = state.items.filter { selectedIDs.contains($0.id) }

        if selectedIDs.isEmpty {
            emptyAreaMenu
        } else if let item = selectedItems.first, selectedItems.count == 1 {
            singleItemMenu(item)
        } else {
            multiItemMenu(selectedItems)
        }
    }

    @ViewBuilder
    private var emptyAreaMenu: some View {
        if state.currentBucket != nil {
            Button("New Folder") { state.showNewFolderAlert = true }
            Button("Upload Files…") { state.showUploadPicker = true }
            if state.canPaste {
                Button("Paste") { Task { await state.paste() } }
            }
        }
    }

    @ViewBuilder
    private func singleItemMenu(_ item: RemoteItem) -> some View {
        if item.isDirectory {
            Button("Open") {
                Task {
                    if item.kind == .bucket {
                        await state.navigateToBucket(item.id)
                    } else {
                        await state.navigateToFolder(item.id)
                    }
                }
            }
            if item.kind == .folder {
                Divider()
                Button("Download Folder…") { downloader.download([item]) }
                Button("Download as ZIP…") { downloader.downloadAsZip([item]) }
            }
        }
        if !item.isDirectory {
            Button("Preview") { Task { await state.previewItem(item) } }
            if item.isTextEditable {
                Button("Edit") { Task { await state.editItem(item) } }
            }
            Button("Download…") { downloader.download([item]) }
            if state.canGeneratePresignedURL {
                Divider()
                Button("Share Link…") { Task { await state.generatePresignedURL(for: item) } }
            }
        }
        if item.kind != .bucket {
            Divider()
            Button("Rename…") { state.startRename(item) }
            if state.canCopyPaste {
                clipboardMenu(for: [item])
            }
        }
        Divider()
        Button(state.isSFTP ? "Copy Path" : "Copy Key") {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(item.id, forType: .string)
        }
        if item.kind != .bucket {
            Divider()
            Button("Delete…", role: .destructive) { state.confirmDelete([item]) }
        }
    }

    @ViewBuilder
    private func multiItemMenu(_ items: [RemoteItem]) -> some View {
        if state.currentBucket != nil, items.contains(where: { $0.kind != .bucket }) {
            Button("Download \(items.count) Items…") { downloader.download(items) }
            Button("Download as ZIP…") { downloader.downloadAsZip(items) }
            Divider()
        }
        if state.canCopyPaste, state.currentBucket != nil {
            clipboardMenu(for: items)
            Divider()
        }
        if state.currentBucket != nil {
            Button("Delete \(items.count) Items…", role: .destructive) {
                state.confirmDelete(items)
            }
        }
    }

    @ViewBuilder
    private func clipboardMenu(for items: [RemoteItem]) -> some View {
        Button("Copy") {
            state.selectedItemIDs = Set(items.map(\.id))
            state.copyItems()
        }
        Button("Cut") {
            state.selectedItemIDs = Set(items.map(\.id))
            state.cutItems()
        }
        if state.canPaste {
            Button("Paste") { Task { await state.paste() } }
        }
    }
}

// MARK: - Empty / Error States

struct BrowserEmptyView: View {
    /// `nil` when there is no folder to upload into (an empty bucket list).
    let onUpload: (() -> Void)?

    var body: some View {
        ContentUnavailableView {
            Label("No Items", systemImage: "tray")
        } description: {
            Text(onUpload == nil ? "No buckets found for these credentials." : "This location is empty.")
        } actions: {
            if let onUpload {
                Button("Upload Files", action: onUpload)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

struct BrowserDisconnectedView: View {
    var body: some View {
        ContentUnavailableView {
            Label("Not Connected", systemImage: "network.slash")
        } description: {
            Text("Double-click a connection in the sidebar to browse it.")
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

struct BrowserErrorView: View {
    let error: String
    let onRetry: (() -> Void)?

    var body: some View {
        ContentUnavailableView {
            Label("Error", systemImage: "exclamationmark.triangle")
        } description: {
            Text(error)
                .textSelection(.enabled)
        } actions: {
            if let onRetry {
                Button("Retry", action: onRetry)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// Non-blocking banner for errors of actions (rename, delete, paste) while a listing is visible.
struct BrowserErrorBanner: View {
    let message: String
    let onDismiss: () -> Void

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
            Text(message)
                .font(.callout)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button("Dismiss", action: onDismiss)
                .buttonStyle(.borderless)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(.orange.opacity(0.12))
    }
}

// MARK: - Presigned URL Sheet

struct PresignedURLSheet: View {
    @Bindable var state: BrowserState

    var body: some View {
        VStack(spacing: 16) {
            Text("Share Link")
                .font(.headline)

            Picker("Expires in", selection: $state.presignedURLExpiration) {
                Text("15 minutes").tag(900)
                Text("1 hour").tag(3600)
                Text("6 hours").tag(21600)
                Text("24 hours").tag(86400)
                Text("7 days").tag(604800)
            }
            .pickerStyle(.segmented)
            // The URL embeds its expiry in the signature, so a new duration needs a new signature.
            .onChange(of: state.presignedURLExpiration) {
                Task { await state.regeneratePresignedURL() }
            }

            if let url = state.presignedURL {
                GroupBox {
                    Text(url)
                        .font(.system(.caption, design: .monospaced))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }

                Button("Copy to Clipboard") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(url, forType: .string)
                }
                .buttonStyle(.borderedProminent)
            }

            Button("Done") {
                state.dismissPresignedURL()
            }
            .keyboardShortcut(.defaultAction)
        }
        .padding(20)
        .frame(width: 500)
    }
}
