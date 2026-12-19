import SwiftUI

struct MainWindow: View {
    @State private var columnVisibility: NavigationSplitViewVisibility = .all
    @Bindable var connectionStore: ConnectionStore
    @Bindable var browserState: BrowserState
    let transferQueue: TransferQueue

    var body: some View {
        NavigationSplitView(columnVisibility: $columnVisibility) {
            SidebarView(
                connectionStore: connectionStore,
                browserState: browserState
            )
            .navigationSplitViewColumnWidth(min: 200, ideal: 240, max: 320)
        } content: {
            BrowserView(
                state: browserState,
                transferQueue: transferQueue
            )
            .navigationSplitViewColumnWidth(min: 300, ideal: 500)
        } detail: {
            DetailView(selectedItem: browserState.selectedItem, browserState: browserState)
        }
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                toolbarItems
            }
        }
        .navigationTitle(browserState.isSFTP ? (browserState.pathComponents.last ?? "Drift") : (browserState.currentBucket ?? "Drift"))
        .navigationSubtitle(browserState.currentPrefix ?? "")
        .overlay(alignment: .bottom) {
            if transferQueue.showTransferPanel {
                TransferListView(queue: transferQueue)
                    .frame(height: 200)
                    .background(.ultraThinMaterial)
                    .transition(.move(edge: .bottom))
            }
        }
        .animation(.easeInOut(duration: 0.25), value: transferQueue.showTransferPanel)
        .searchable(text: $browserState.searchText, placement: .toolbar, prompt: "Filter files…")
        .sheet(isPresented: $browserState.showSyncSheet) {
            SyncView(
                bucket: browserState.currentBucket ?? "",
                prefix: browserState.currentPrefix,
                connectionID: browserState.activeConnectionID,
                isPresented: $browserState.showSyncSheet
            )
        }
    }

    @ViewBuilder
    private var toolbarItems: some View {
        // ⌘R lives in the app's command menu; a second binding here would conflict.
        Button {
            Task { await browserState.refresh() }
        } label: {
            Label("Refresh", systemImage: "arrow.clockwise")
        }
        .disabled(!browserState.isConnected)
        .help("Refresh (⌘R)")

        Button {
            browserState.showNewFolderAlert = true
        } label: {
            Label("New Folder", systemImage: "folder.badge.plus")
        }
        .keyboardShortcut("n", modifiers: [.command, .shift])
        .disabled(browserState.currentBucket == nil)
        .help("New Folder (⇧⌘N)")

        Button {
            browserState.showUploadPicker = true
        } label: {
            Label("Upload", systemImage: "arrow.up.doc")
        }
        .keyboardShortcut("u")
        .disabled(browserState.currentBucket == nil)
        .help("Upload Files (⌘U)")

        Button {
            DownloadCoordinator(state: browserState, transferQueue: transferQueue)
                .download(browserState.selectedItems)
        } label: {
            Label("Download", systemImage: "arrow.down.doc")
        }
        .keyboardShortcut("d")
        .disabled(!browserState.canDownloadSelection)
        .help("Download the selected files and folders (⌘D)")

        if browserState.canSync {
            Button {
                browserState.showSyncSheet = true
            } label: {
                Label("Sync", systemImage: "arrow.triangle.2.circlepath")
            }
            .disabled(browserState.currentBucket == nil)
        }

        Button {
            transferQueue.toggleTransferPanel()
        } label: {
            Label("Transfers", systemImage: "arrow.up.arrow.down.circle")
        }
        .badge(transferQueue.activeCount)
    }
}
