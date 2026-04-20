import SwiftUI

struct SidebarView: View {
    @Bindable var connectionStore: ConnectionStore
    var browserState: BrowserState
    @State private var showAddConnection = false
    @State private var editingConnection: S3Connection?

    var body: some View {
        List(selection: Binding(
            get: { browserState.activeConnectionID },
            set: { _ in }
        )) {
            Section("S3 Connections") {
                ForEach(connectionStore.connections) { connection in
                    ConnectionRow(
                        connection: connection,
                        isConnected: browserState.activeConnectionID == connection.id
                    )
                    .tag(connection.id)
                    .simultaneousGesture(
                        TapGesture(count: 2)
                            .onEnded { connectTo(connection) }
                    )
                    .contextMenu {
                        Button("Connect") {
                            connectTo(connection)
                        }
                        .disabled(browserState.activeConnectionID == connection.id)

                        Button("Disconnect") {
                            Task { await browserState.disconnect() }
                        }
                        .disabled(browserState.activeConnectionID != connection.id)

                        Divider()

                        Button("Edit…") {
                            editingConnection = connection
                        }

                        Button("Delete", role: .destructive) {
                            deleteConnection(connection)
                        }
                    }
                }
            }

            if let connectionID = browserState.activeConnectionID {
                let connectionBookmarks = BookmarkStore.shared.bookmarks(for: connectionID)
                if !connectionBookmarks.isEmpty {
                    Section("Bookmarks") {
                        ForEach(connectionBookmarks) { bookmark in
                            HStack(spacing: 8) {
                                Image(systemName: "bookmark.fill")
                                    .foregroundStyle(.orange)
                                    .font(.caption)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(bookmark.name)
                                        .fontWeight(.medium)
                                    Text(bookmark.prefix ?? bookmark.bucket)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                            }
                            .padding(.vertical, 2)
                            .onTapGesture {
                                Task { await browserState.navigateToBookmark(bookmark) }
                            }
                            .contextMenu {
                                Button("Go to Bookmark") {
                                    Task { await browserState.navigateToBookmark(bookmark) }
                                }
                                Button("Remove", role: .destructive) {
                                    BookmarkStore.shared.remove(bookmark)
                                }
                            }
                        }
                    }
                }
            }
        }
        .listStyle(.sidebar)
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button {
                    showAddConnection = true
                } label: {
                    Label("Add Connection", systemImage: "plus")
                }
            }
        }
        .sheet(isPresented: $showAddConnection) {
            ConnectionFormView(connectionStore: connectionStore)
        }
        .sheet(item: $editingConnection) { connection in
            ConnectionFormView(
                connectionStore: connectionStore,
                existingConnection: connection
            )
        }
    }

    private func connectTo(_ connection: S3Connection) {
        do {
            let secret = try KeychainService.loadSecretKey(for: connection.id)
            browserState.connect(to: connection, secretKey: secret)
        } catch {
            browserState.error = "Failed to load credentials: \(error.localizedDescription)"
        }
    }

    private func deleteConnection(_ connection: S3Connection) {
        if browserState.activeConnectionID == connection.id {
            Task { await browserState.disconnect() }
        }
        try? KeychainService.deleteSecretKey(for: connection.id)
        connectionStore.delete(connection)
    }
}

// MARK: - Connection Row

struct ConnectionRow: View {
    let connection: S3Connection
    let isConnected: Bool

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: isConnected ? "externaldrive.fill.badge.checkmark" : "externaldrive")
                .foregroundStyle(isConnected ? .green : .secondary)
                .font(.title3)

            VStack(alignment: .leading, spacing: 2) {
                Text(connection.name)
                    .fontWeight(.medium)

                Text(connection.provider == .custom ? connection.endpoint : connection.provider.rawValue)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
        .padding(.vertical, 2)
    }
}
