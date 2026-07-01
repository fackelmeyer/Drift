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
    @Bindable var localBrowserState: LocalBrowserState
    @State private var showAddS3Connection = false
    @State private var showAddSFTPConnection = false
    @State private var editingS3Connection: S3Connection?
    @State private var editingSFTPConnection: SFTPConnection?
    @State private var localPaneHeight: CGFloat = 200

    var body: some View {
        connectionsList
            .safeAreaInset(edge: .bottom, spacing: 0) {
                VStack(spacing: 0) {
                    SidebarDragDivider(height: $localPaneHeight)
                    localFilesPane
                        .frame(height: localPaneHeight)
                }
            }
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
    }

    // MARK: - Connections List

    @ViewBuilder
    private var connectionsList: some View {
        List(selection: Binding(
            get: { browserState.activeConnectionID },
            set: { _ in }
        )) {
            s3Section
            sftpSection
            bookmarksSection
        }
        .listStyle(.sidebar)
    }

    // MARK: - Local Files Pane

    @ViewBuilder
    private var localFilesPane: some View {
        VStack(spacing: 0) {
            HStack {
                Label("Local Files", systemImage: "internaldrive")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 4)

            Divider()

            LocalFileBrowserView(state: localBrowserState)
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

                    Button("Delete", role: .destructive) {
                        deleteS3Connection(connection)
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

                    Button("Delete", role: .destructive) {
                        deleteSFTPConnection(connection)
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

    // MARK: - S3 Actions

    private func connectToS3(_ connection: S3Connection) {
        do {
            let secret = try KeychainService.loadSecretKey(for: connection.id)
            Task { await browserState.connect(to: connection, secretKey: secret) }
        } catch {
            browserState.error = "Failed to load credentials: \(error.localizedDescription)"
        }
    }

    private func deleteS3Connection(_ connection: S3Connection) {
        if browserState.activeConnectionID == connection.id {
            Task { await browserState.disconnect() }
        }
        try? KeychainService.deleteSecretKey(for: connection.id)
        connectionStore.deleteByID(connection.id)
    }

    // MARK: - SFTP Actions

    private func connectToSFTP(_ connection: SFTPConnection) {
        do {
            let credential = try KeychainService.loadSecretKey(for: connection.id, serviceType: .sftp)
            Task { await browserState.connect(to: connection, credential: credential) }
        } catch {
            if connection.authMethod == .privateKey {
                // Private key auth may not need a passphrase
                Task { await browserState.connect(to: connection, credential: "") }
            } else {
                browserState.error = "Failed to load SFTP credentials: \(error.localizedDescription)"
            }
        }
    }

    private func deleteSFTPConnection(_ connection: SFTPConnection) {
        if browserState.activeConnectionID == connection.id {
            Task { await browserState.disconnect() }
        }
        try? KeychainService.deleteSecretKey(for: connection.id, serviceType: .sftp)
        SFTPService.clearKnownHostKey(host: connection.host, port: connection.port)
        connectionStore.deleteByID(connection.id)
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
            Image(systemName: isConnected ? "server.rack.fill" : "server.rack")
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

// MARK: - Draggable Divider

struct SidebarDragDivider: View {
    @Binding var height: CGFloat
    @State private var dragStartHeight: CGFloat?

    var body: some View {
        Rectangle()
            .fill(Color(nsColor: .separatorColor))
            .frame(height: 1)
            .overlay {
                Color.clear
                    .frame(height: 8)
                    .contentShape(Rectangle())
                    .onHover { hovering in
                        if hovering {
                            NSCursor.resizeUpDown.push()
                        } else {
                            NSCursor.pop()
                        }
                    }
                    .gesture(
                        DragGesture(minimumDistance: 1)
                            .onChanged { value in
                                if dragStartHeight == nil {
                                    dragStartHeight = height
                                }
                                let newHeight = (dragStartHeight ?? height) - value.translation.height
                                height = min(500, max(80, newHeight))
                            }
                            .onEnded { _ in
                                dragStartHeight = nil
                            }
                    )
            }
    }
}
