import QuickLook
import SwiftUI
import ComposableArchitecture
import UniformTypeIdentifiers

struct BrowserView: View {
    @Bindable var state: BrowserState
    var localBrowserState: LocalBrowserState
    let transferStore: StoreOf<TransferFeature>

    var body: some View {
        browserContent
            .modifier(BrowserDialogsModifier(state: state, localBrowserState: localBrowserState, transferStore: transferStore))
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

            if let opError = state.operationError {
                OperationErrorBanner(message: opError) { state.operationError = nil }
            }

            if state.isLoading {
                ProgressView("Loading…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let error = state.error {
                BrowserErrorView(error: error) {
                    Task { await state.refresh() }
                }
            } else if state.items.isEmpty {
                BrowserEmptyView {
                    state.showUploadPicker = true
                }
            } else {
                FileTableView(state: state, localBrowserState: localBrowserState, transferStore: transferStore)
            }
        }
    }
}

// MARK: - Dialogs Modifier

/// Bundles all alerts, sheets, and overlays to keep BrowserView body lean for the type checker.
struct BrowserDialogsModifier: ViewModifier {
    @Bindable var state: BrowserState
    var localBrowserState: LocalBrowserState
    let transferStore: StoreOf<TransferFeature>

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
                Button("Cancel", role: .cancel) {
                    state.newFolderName = ""
                }
            }
            .alert("Rename", isPresented: $state.showRenameAlert) {
                TextField("New name", text: $state.renameText)
                Button("Rename") {
                    Task { await state.executeRename() }
                }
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
        guard case .success(let urls) = result else { return }
        guard let bucket = state.currentBucket else { return }
        guard let connectionID = state.activeConnectionID else { return }
        let prefix = state.currentPrefix ?? ""

        for url in urls {
            let remotePath: String
            if state.isSFTP {
                let basePath = prefix.hasSuffix("/") ? prefix : prefix + "/"
                remotePath = basePath + url.lastPathComponent
            } else {
                remotePath = prefix + url.lastPathComponent
            }
            let fileSize = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int64) ?? 0
            transferStore.send(.queueUpload(
                connectionID: connectionID,
                localURL: url,
                container: bucket,
                remotePath: remotePath,
                totalBytes: fileSize
            ))
        }
    }
}

// MARK: - Breadcrumb Bar

struct BreadcrumbBar: View {
    @Bindable var state: BrowserState

    var body: some View {
        HStack(spacing: 4) {
            // Path can grow arbitrarily deep — scroll it horizontally instead of pushing the
            // trailing sort controls off-screen.
            ScrollView(.horizontal, showsIndicators: false) {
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
                }
            }

            Spacer(minLength: 8)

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
    var localBrowserState: LocalBrowserState
    let transferStore: StoreOf<TransferFeature>
    @FocusState private var tableFocused: Bool

    var body: some View {
        tableWithModifiers
    }

    private var tableWithModifiers: some View {
        baseTable
            // Keep first-responder focus on the table so arrow-key navigation, type-select, and the
            // key handlers below keep working after every navigation/refresh (which reloads `items`).
            .focused($tableFocused)
            .onAppear { tableFocused = true }
            .onChange(of: state.items) { _, _ in tableFocused = true }
            .dropDestination(for: URL.self) { urls, _ in
                handleDropUpload(urls)
                return true
            }
            .contextMenu(forSelectionType: String.self) { ids in
                FileContextMenu(state: state, localBrowserState: localBrowserState, transferStore: transferStore, selectedIDs: ids)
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
            // `.onDeleteCommand` is the idiomatic macOS list-delete (Backspace / Edit▸Delete);
            // `.deleteForward` additionally catches the literal "Entf"/⌦ key. Finder's ⌘⌫ lives in
            // the app's Edit menu (DriftApp.commands).
            .onDeleteCommand { deleteSelection() }
            .onKeyPress(.deleteForward) { handleDeleteKey() }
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
        let selected = state.items.filter { state.selectedItemIDs.contains($0.id) }
        if !selected.isEmpty {
            state.confirmDelete(selected)
            return .handled
        }
        return .ignored
    }

    private func deleteSelection() {
        let selected = state.items.filter { state.selectedItemIDs.contains($0.id) }
        if !selected.isEmpty { state.confirmDelete(selected) }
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

    // MARK: - Download

    func downloadItem(_ item: RemoteItem) {
        guard let bucket = state.currentBucket else { return }
        guard let connectionID = state.activeConnectionID else { return }

        let destinationURL: URL

        if let localDir = localBrowserState.currentDirectory {
            _ = localDir.startAccessingSecurityScopedResource()
            destinationURL = localDir.appendingPathComponent(item.name)
        } else if let defaultFolder = AppSettings.shared.defaultDownloadFolder {
            _ = defaultFolder.startAccessingSecurityScopedResource()
            destinationURL = defaultFolder.appendingPathComponent(item.name)
        } else {
            let panel = NSSavePanel()
            panel.nameFieldStringValue = item.name
            panel.canCreateDirectories = true
            guard panel.runModal() == .OK, let url = panel.url else { return }
            destinationURL = url
        }

        transferStore.send(.queueDownload(
            connectionID: connectionID,
            container: bucket,
            remotePath: item.id,
            destination: destinationURL,
            totalBytes: item.size ?? 0
        ))
    }

    // MARK: - Drag & Drop

    private func handleDropUpload(_ urls: [URL]) {
        guard let bucket = state.currentBucket else { return }
        guard let connectionID = state.activeConnectionID else { return }
        let prefix = state.currentPrefix ?? ""

        for url in urls {
            guard url.isFileURL else { continue }
            let remotePath: String
            if state.isSFTP {
                let basePath = prefix.hasSuffix("/") ? prefix : prefix + "/"
                remotePath = basePath + url.lastPathComponent
            } else {
                remotePath = prefix + url.lastPathComponent
            }
            let fileSize = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int64) ?? 0
            transferStore.send(.queueUpload(
                connectionID: connectionID,
                localURL: url,
                container: bucket,
                remotePath: remotePath,
                totalBytes: fileSize
            ))
        }
    }
}

// MARK: - Context Menu (separate struct for type-checker)

struct FileContextMenu: View {
    var state: BrowserState
    var localBrowserState: LocalBrowserState
    let transferStore: StoreOf<TransferFeature>
    let selectedIDs: Set<String>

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
        Button("New Folder") { state.showNewFolderAlert = true }
        Button("Upload Files…") { state.showUploadPicker = true }
        if state.canCopyPaste, state.clipboard != nil {
            Button("Paste") { Task { await state.paste() } }
        }
    }

    @ViewBuilder
    private func singleItemMenu(_ item: RemoteItem) -> some View {
        if item.isDirectory {
            Button("Open") {
                Task {
                    await state.navigateToFolder(item.id)
                }
            }
        }
        if !item.isDirectory {
            Button("Preview") { Task { await state.previewItem(item) } }
            if item.isTextEditable {
                Button("Edit") { Task { await state.editItem(item) } }
            }
            Button("Download…") { downloadItem(item) }
            if state.canGeneratePresignedURL {
                Divider()
                Button("Share Link…") { Task { await state.generatePresignedURL(for: item) } }
            }
        }
        Divider()
        Button("Rename…") { state.startRename(item) }
        if state.canCopyPaste {
            clipboardMenu(for: [item])
        }
        Divider()
        Button("Copy Key") {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(item.id, forType: .string)
        }
        Divider()
        Button("Delete…", role: .destructive) { state.confirmDelete([item]) }
    }

    @ViewBuilder
    private func multiItemMenu(_ items: [RemoteItem]) -> some View {
        if state.canCopyPaste {
            clipboardMenu(for: items)
            Divider()
        }
        Button("Delete \(items.count) Items…", role: .destructive) {
            state.confirmDelete(items)
        }
    }

    private func downloadItem(_ item: RemoteItem) {
        guard let bucket = state.currentBucket,
              let connectionID = state.activeConnectionID else { return }

        let destinationURL: URL

        if let localDir = localBrowserState.currentDirectory {
            _ = localDir.startAccessingSecurityScopedResource()
            destinationURL = localDir.appendingPathComponent(item.name)
        } else if let defaultFolder = AppSettings.shared.defaultDownloadFolder {
            _ = defaultFolder.startAccessingSecurityScopedResource()
            destinationURL = defaultFolder.appendingPathComponent(item.name)
        } else {
            let panel = NSSavePanel()
            panel.nameFieldStringValue = item.name
            panel.canCreateDirectories = true
            guard panel.runModal() == .OK, let url = panel.url else { return }
            destinationURL = url
        }

        transferStore.send(.queueDownload(
            connectionID: connectionID, container: bucket,
            remotePath: item.id, destination: destinationURL, totalBytes: item.size ?? 0
        ))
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
        if state.clipboard != nil {
            Button("Paste") { Task { await state.paste() } }
        }
    }
}

// MARK: - Operation Error Banner

/// Transient, dismissible banner for a failed discrete operation. Auto-dismisses after a few
/// seconds and never replaces the file list (unlike the full-pane `BrowserErrorView`).
struct OperationErrorBanner: View {
    let message: String
    let onDismiss: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
            Text(message)
                .font(.callout)
                .lineLimit(2)
                .textSelection(.enabled)
            Spacer(minLength: 8)
            Button(action: onDismiss) {
                Image(systemName: "xmark.circle.fill")
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
            .help("Dismiss")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(.orange.opacity(0.12))
        .task(id: message) {
            try? await Task.sleep(for: .seconds(6))
            onDismiss()
        }
    }
}

// MARK: - Empty / Error States

struct BrowserEmptyView: View {
    let onUpload: () -> Void

    var body: some View {
        ContentUnavailableView {
            Label("No Items", systemImage: "tray")
        } description: {
            Text("This location is empty.")
        } actions: {
            Button("Upload Files", action: onUpload)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

struct BrowserErrorView: View {
    let error: String
    let onRetry: () -> Void

    var body: some View {
        ContentUnavailableView {
            Label("Error", systemImage: "exclamationmark.triangle")
        } description: {
            Text(error)
        } actions: {
            Button("Retry", action: onRetry)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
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
                state.showPresignedURLSheet = false
                state.presignedURL = nil
            }
        }
        .padding(20)
        .frame(width: 500)
    }
}
