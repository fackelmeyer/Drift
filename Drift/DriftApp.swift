//
//  DriftApp.swift
//  Drift
//
//  Created by Jonas Fackelmeyer on 20.04.26.
//

import SwiftUI
import ComposableArchitecture

@main
struct DriftApp: App {
    @State private var connectionStore = ConnectionStore()
    @State private var browserState = BrowserState()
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
                transferStore: transferStore
            )
            .frame(minWidth: 800, minHeight: 500)
        }
        .windowStyle(.titleBar)
        .defaultSize(width: 1100, height: 700)
        .commands {
            CommandGroup(after: .newItem) {
                Button("Refresh") {
                    Task { await browserState.refresh() }
                }
                .keyboardShortcut("r")

                Button("Navigate Up") {
                    Task { await browserState.navigateUp() }
                }
                .keyboardShortcut(.upArrow, modifiers: [.command])
            }
        }

        Settings {
            SettingsView(transferStore: transferStore)
        }
    }
}

// MARK: - Settings View

struct SettingsView: View {
    let transferStore: StoreOf<TransferFeature>
    @State private var showFolderPicker = false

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
