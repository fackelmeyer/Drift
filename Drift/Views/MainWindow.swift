import SwiftUI
import ComposableArchitecture

struct MainWindow: View {
    @State private var columnVisibility: NavigationSplitViewVisibility = .automatic
    @Bindable var connectionStore: ConnectionStore
    @Bindable var browserState: BrowserState
    @Bindable var localBrowserState: LocalBrowserState
    let transferStore: StoreOf<TransferFeature>

    var body: some View {
        NavigationSplitView(columnVisibility: $columnVisibility) {
            SidebarView(
                connectionStore: connectionStore,
                browserState: browserState,
                localBrowserState: localBrowserState
            )
            .navigationSplitViewColumnWidth(min: 200, ideal: 260, max: 350)
        } content: {
            BrowserView(
                state: browserState,
                localBrowserState: localBrowserState,
                transferStore: transferStore
            )
            .navigationSplitViewColumnWidth(min: 340, ideal: 440)
        } detail: {
            DetailView(selectedItem: browserState.selectedItem, browserState: browserState)
                .navigationSplitViewColumnWidth(min: 260, ideal: 320)
        }
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                toolbarItems
            }
        }
        .navigationTitle(browserState.currentBucket ?? "Drift")
        .navigationSubtitle(browserState.currentPrefix ?? "")
        .safeAreaInset(edge: .bottom, spacing: 0) {
            // Inset (not overlay) so the file list resizes to sit ABOVE the panel — the bottom
            // rows stay reachable and scrollable instead of being hidden behind it.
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
