import SwiftUI
import ComposableArchitecture

struct MainWindow: View {
    @State private var columnVisibility: NavigationSplitViewVisibility = .all
    @Bindable var connectionStore: ConnectionStore
    @Bindable var browserState: BrowserState
    let transferStore: StoreOf<TransferFeature>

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
                transferStore: transferStore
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
        .navigationTitle(browserState.currentBucket ?? "Drift")
        .navigationSubtitle(browserState.currentPrefix ?? "")
        .overlay(alignment: .bottom) {
            if transferStore.showTransferPanel {
                TransferListView(store: transferStore)
                    .frame(height: 200)
                    .background(.ultraThinMaterial)
                    .transition(.move(edge: .bottom))
            }
        }
        .animation(.easeInOut(duration: 0.25), value: transferStore.showTransferPanel)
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
        Button {
            Task { await browserState.refresh() }
        } label: {
            Label("Refresh", systemImage: "arrow.clockwise")
        }
        .keyboardShortcut("r")

        Button {
            browserState.showNewFolderAlert = true
        } label: {
            Label("New Folder", systemImage: "folder.badge.plus")
        }

        Button {
            browserState.showUploadPicker = true
        } label: {
            Label("Upload", systemImage: "arrow.up.doc")
        }
        .keyboardShortcut("u")

        Button {
            DownloadCoordinator(state: browserState, transferStore: transferStore)
                .download(browserState.selectedItems)
        } label: {
            Label("Download", systemImage: "arrow.down.doc")
        }
        .keyboardShortcut("d")
        .disabled(!browserState.canDownloadSelection)
        .help("Download the selected files and folders")

        if browserState.canSync {
            Button {
                browserState.showSyncSheet = true
            } label: {
                Label("Sync", systemImage: "arrow.triangle.2.circlepath")
            }
            .disabled(browserState.currentBucket == nil)
        }

        Button {
            transferStore.send(.toggleTransferPanel)
        } label: {
            Label("Transfers", systemImage: "arrow.up.arrow.down.circle")
        }
        .badge(transferStore.activeCount)
    }
}
