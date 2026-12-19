//
//  SidebarView.swift
//  Drift
//
//  Created by Jonas Fackelmeyer on 20.04.26.
//

import SwiftUI

struct SidebarView: View {
    @Bindable var connectionStore: ConnectionStore
    var browserState: BrowserState
    @State private var showAddS3Connection = false
    @State private var showAddSFTPConnection = false
    @State private var editingS3Connection: S3Connection?
    @State private var editingSFTPConnection: SFTPConnection?
    @State private var connectionPendingDeletion: Connection?

    var body: some View {
        List(selection: Binding(
            get: { browserState.activeConnectionID },
            set: { _ in }
        )) {
            s3Section
            sftpSection
            bookmarksSection
        }
        .listStyle(.sidebar)
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Menu {
                    Button("S3 Connection") {
                        showAddS3Connection = true
                    }
                    Button("SFTP Connection") {
                        showAddSFTPConnection = true
                    }
                } label: {
                    Label("Add Connection", systemImage: "plus")
                }
            }
        }
        .sheet(isPresented: $showAddS3Connection) {
            ConnectionFormView(connectionStore: connectionStore)
        }
        .sheet(isPresented: $showAddSFTPConnection) {
            SFTPConnectionFormView(connectionStore: connectionStore)
        }
        .sheet(item: $editingS3Connection) { connection in
            ConnectionFormView(
                connectionStore: connectionStore,
                existingConnection: connection
            )
        }
        .sheet(item: $editingSFTPConnection) { connection in
            SFTPConnectionFormView(
                connectionStore: connectionStore,
                existingConnection: connection
            )
        }
        .confirmationDialog(
            "Delete \"\(connectionPendingDeletion?.name ?? "")\"?",
            isPresented: Binding(
                get: { connectionPendingDeletion != nil },
                set: { if !$0 { connectionPendingDeletion = nil } }
            ),
            titleVisibility: .visible,
            presenting: connectionPendingDeletion
        ) { connection in
            Button("Delete", role: .destructive) {
                delete(connection)
            }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("The connection, its stored credentials and its bookmarks will be removed. Files on the server are not affected.")
        }
    }

    // MARK: - S3 Section

    @ViewBuilder
    private var s3Section: some View {
        Section("S3 Connections") {
            ForEach(connectionStore.s3Connections) { connection in
                S3ConnectionRow(
                    connection: connection,
                    isConnected: browserState.activeConnectionID == connection.id
                )
                .tag(connection.id)
                .simultaneousGesture(
                    TapGesture(count: 2)
                        .onEnded { connectToS3(connection) }
                )
                .contextMenu {
                    Button("Connect") {
                        connectToS3(connection)
                    }
                    .disabled(browserState.activeConnectionID == connection.id)

                    Button("Disconnect") {
                        Task { await browserState.disconnect() }
                    }
                    .disabled(browserState.activeConnectionID != connection.id)

                    Divider()

                    Button("Edit…") {
                        editingS3Connection = connection
                    }

                    Button("Delete…", role: .destructive) {
                        connectionPendingDeletion = .s3(connection)
                    }
                }
            }
        }
    }

    // MARK: - SFTP Section

    @ViewBuilder
    private var sftpSection: some View {
        Section("SFTP Connections") {
            ForEach(connectionStore.sftpConnections) { connection in
                SFTPConnectionRow(
                    connection: connection,
                    isConnected: browserState.activeConnectionID == connection.id
                )
                .tag(connection.id)
                .simultaneousGesture(
                    TapGesture(count: 2)
                        .onEnded { connectToSFTP(connection) }
                )
                .contextMenu {
                    Button("Connect") {
                        connectToSFTP(connection)
                    }
                    .disabled(browserState.activeConnectionID == connection.id)

                    Button("Disconnect") {
                        Task { await browserState.disconnect() }
                    }
                    .disabled(browserState.activeConnectionID != connection.id)

                    Divider()

                    Button("Edit…") {
                        editingSFTPConnection = connection
                    }

                    Button("Reset Host Key") {
                        KnownHostsStore.shared.forget(host: connection.host, port: connection.port)
                    }
                    .help("Forget the stored host key, e.g. after the server was reinstalled. The next connection trusts the key it presents.")

                    Button("Delete…", role: .destructive) {
                        connectionPendingDeletion = .sftp(connection)
                    }
                }
            }
        }
    }

    // MARK: - Bookmarks Section

    @ViewBuilder
    private var bookmarksSection: some View {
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

    // MARK: - Actions

    private func connectToS3(_ connection: S3Connection) {
        do {
            let secret = try KeychainService.loadSecretKey(for: connection.id)
            Task { await browserState.connect(to: connection, secretKey: secret) }
        } catch {
            browserState.error = "Failed to load credentials: \(error.localizedDescription)"
        }
    }

    private func connectToSFTP(_ connection: SFTPConnection) {
        // A key without passphrase has no keychain entry; an empty credential is correct then.
        let credential = (try? KeychainService.loadSecretKey(for: connection.id, serviceType: .sftp)) ?? ""
        Task { await browserState.connect(to: connection, credential: credential) }
    }

    private func delete(_ connection: Connection) {
        let id = connection.id
        let serviceType: KeychainServiceType = connection.connectionType == .sftp ? .sftp : .s3
        Task {
            if browserState.activeConnectionID == id {
                await browserState.disconnect()
            } else {
                // Not browsed, but it may still be registered for running transfers.
                await ServiceRegistry.shared.shutdown(connectionID: id)
            }
        }
        do {
            try KeychainService.deleteSecretKey(for: id, serviceType: serviceType)
        } catch {
            browserState.error = "The connection was removed, but its credentials could not be deleted from the keychain: \(error.localizedDescription)"
        }
        BookmarkStore.shared.removeAll(for: id)
        connectionStore.deleteByID(id)
    }
}

// MARK: - S3 Connection Row

struct S3ConnectionRow: View {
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

// MARK: - SFTP Connection Row

struct SFTPConnectionRow: View {
    let connection: SFTPConnection
    let isConnected: Bool

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "server.rack")
                .foregroundStyle(isConnected ? .green : .secondary)
                .font(.title3)

            VStack(alignment: .leading, spacing: 2) {
                Text(connection.name)
                    .fontWeight(.medium)

                Text(verbatim: "\(connection.host):\(connection.port)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
        .padding(.vertical, 2)
    }
}
