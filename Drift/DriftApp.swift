//
//  DriftApp.swift
//  Drift
//
//  Created by Jonas Fackelmeyer on 20.04.26.
//

import SwiftUI

@main
struct DriftApp: App {
    @State private var connectionStore = ConnectionStore()
    @State private var browserState = BrowserState()
    @State private var transferQueue = TransferQueue(maxConcurrent: AppSettings.shared.maxConcurrentTransfers)

    var body: some Scene {
        WindowGroup {
            MainWindow(
                connectionStore: connectionStore,
                browserState: browserState,
                transferQueue: transferQueue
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
                .disabled(!browserState.isConnected)

                Button("Navigate Up") {
                    Task { await browserState.navigateUp() }
                }
                .keyboardShortcut(.upArrow, modifiers: [.command])
                .disabled(!browserState.isConnected || browserState.pathComponents.isEmpty)
            }
        }

        Settings {
            SettingsView(transferQueue: transferQueue)
        }
    }
}

// MARK: - Settings View

struct SettingsView: View {
    let transferQueue: TransferQueue

    private var appVersion: String {
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? "?"
        let build = info?["CFBundleVersion"] as? String ?? "?"
        return "Version \(version) (\(build))"
    }

    var body: some View {
        Form {
            Section("Transfers") {
                Stepper(
                    "Max concurrent: \(AppSettings.shared.maxConcurrentTransfers)",
                    value: Binding(
                        get: { AppSettings.shared.maxConcurrentTransfers },
                        set: { newValue in
                            AppSettings.shared.maxConcurrentTransfers = newValue
                            transferQueue.updateMaxConcurrent(newValue)
                        }
                    ),
                    in: AppSettings.concurrentTransferRange
                )

                HStack {
                    Text("Default download folder:")
                    Spacer()
                    if let folder = AppSettings.shared.defaultDownloadFolder {
                        Text(folder.lastPathComponent)
                            .foregroundStyle(.secondary)
                        Button("Clear") {
                            AppSettings.shared.setDefaultDownloadFolder(nil)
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
                Text(appVersion)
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
            AppSettings.shared.setDefaultDownloadFolder(url)
        }
    }
}
