//
//  DriftApp.swift
//  Drift
//
//  Created by Jonas Fackelmeyer on 20.04.26.
//

import SwiftUI
import ComposableArchitecture
import UniformTypeIdentifiers

@main
struct DriftApp: App {
    @State private var connectionStore = ConnectionStore()
    @State private var browserState = BrowserState()
    @State private var localBrowserState = LocalBrowserState()
    private let transferStore = Store(
        initialState: TransferFeature.State()
    ) {
        TransferFeature()
    }

    var body: some Scene {
        WindowGroup {
            MainWindow(
                connectionStore: connectionStore,
                browserState: browserState,
                localBrowserState: localBrowserState,
                transferStore: transferStore
            )
            .frame(minWidth: 820, minHeight: 500)
        }
        .windowStyle(.titleBar)
        .windowResizability(.contentMinSize)
        .defaultSize(width: 1100, height: 700)
        .commands {
            CommandGroup(after: .newItem) {
                Button("New Folder") {
                    browserState.showNewFolderAlert = true
                }
                .keyboardShortcut("n", modifiers: [.command, .shift])
                .disabled(browserState.currentBucket == nil)

                Button("Refresh") {
                    Task { await browserState.refresh() }
                }
                .keyboardShortcut("r")

                Button("Navigate Up") {
                    Task { await browserState.navigateUp() }
                }
                .keyboardShortcut(.upArrow, modifiers: [.command])

                Divider()

                Button("Rename") {
                    if let item = browserState.selectedItem { browserState.startRename(item) }
                }
                .keyboardShortcut(.return, modifiers: .command)
                .disabled(browserState.selectedItem == nil)

                Button("Copy Path") {
                    if let item = browserState.selectedItem {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(item.id, forType: .string)
                    }
                }
                .keyboardShortcut("c", modifiers: [.command, .option])
                .disabled(browserState.selectedItem == nil)

                Button("Move to Trash") {
                    let selected = browserState.items.filter { browserState.selectedItemIDs.contains($0.id) }
                    if !selected.isEmpty { browserState.confirmDelete(selected) }
                }
                .keyboardShortcut(.delete, modifiers: .command)
                .disabled(browserState.selectedItemIDs.isEmpty)
            }
        }

        Settings {
            SettingsView(connectionStore: connectionStore, transferStore: transferStore)
        }
    }
}

// MARK: - Settings View

struct SettingsView: View {
    var connectionStore: ConnectionStore
    let transferStore: StoreOf<TransferFeature>
    @State private var showFolderPicker = false
    @State private var backupStatus: String?

    var body: some View {
        Form {
            Section("Transfers") {
                Stepper(
                    "Max concurrent: \(AppSettings.shared.maxConcurrentTransfers)",
                    value: Binding(
                        get: { AppSettings.shared.maxConcurrentTransfers },
                        set: { newValue in
                            AppSettings.shared.maxConcurrentTransfers = newValue
                            transferStore.send(.updateMaxConcurrent(newValue))
                        }
                    ),
                    in: 1...8
                )

                HStack {
                    Text("Default download folder:")
                    Spacer()
                    if let folder = AppSettings.shared.defaultDownloadFolder {
                        Text(folder.lastPathComponent)
                            .foregroundStyle(.secondary)
                        Button("Clear") {
                            AppSettings.shared.defaultDownloadFolder = nil
                        }
                        .buttonStyle(.plain)
                        .foregroundStyle(.red)
                    } else {
                        Text("Ask every time")
                            .foregroundStyle(.secondary)
                    }
                    Button("Choose…") {
                        chooseDownloadFolder()
                    }
                }
            }

            Section("Connections") {
                HStack {
                    Button("Export…") { exportConnections() }
                    Button("Import…") { importConnections() }
                    Spacer()
                    if let backupStatus {
                        Text(backupStatus)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                Text("Export saves all connections **and their passwords** to a file you choose — keep it somewhere safe. Import restores them after reinstalling or rebuilding the app.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("History") {
                HStack {
                    Text("\(TransferLogStore.shared.entries.count) entries")
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("Clear History") {
                        TransferLogStore.shared.clear()
                    }
                    .disabled(TransferLogStore.shared.entries.isEmpty)
                }
            }

            Section("About") {
                Text("Drift — S3 & SFTP Client")
                Text("Version 0.1.0")
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .frame(width: 450, height: 280)
    }

    private func exportConnections() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.json]
        panel.nameFieldStringValue = "Drift Connections.json"
        panel.canCreateDirectories = true
        panel.message = "Export all connections and their passwords"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try connectionStore.exportData().write(to: url, options: .atomic)
            backupStatus = "Exported \(connectionStore.connections.count) connection(s)"
        } catch {
            backupStatus = "Export failed: \(error.localizedDescription)"
        }
    }

    private func importConnections() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json]
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.message = "Choose a Drift connections export to restore"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let data = try Data(contentsOf: url)
            let count = try connectionStore.importData(data)
            backupStatus = "Imported \(count) connection(s)"
        } catch {
            backupStatus = "Import failed: \(error.localizedDescription)"
        }
    }

    private func chooseDownloadFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = "Select"
        panel.message = "Choose default download folder"

        if panel.runModal() == .OK, let url = panel.url {
            AppSettings.shared.defaultDownloadFolder = url
        }
    }
}
