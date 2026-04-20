import SwiftUI

struct SyncView: View {
    let bucket: String
    let prefix: String?
    let connectionID: UUID?
    @Binding var isPresented: Bool

    @State private var localFolder: URL?
    @State private var direction: SyncDirection = .upload
    @State private var deleteExtraFiles = false
    @State private var isSyncing = false
    @State private var syncProgress: String = ""
    @State private var error: String?
    @State private var completed = false

    enum SyncDirection: String, CaseIterable {
        case upload = "Local → S3"
        case download = "S3 → Local"
    }

    var body: some View {
        VStack(spacing: 16) {
            Text("Sync")
                .font(.headline)

            s3PathRow
            localFolderRow
            directionPicker
            deleteToggle
            statusSection
            actionButtons
        }
        .padding(20)
        .frame(width: 500)
    }

    private var s3PathRow: some View {
        HStack {
            Text("S3 Path:")
                .foregroundStyle(.secondary)
            Text("s3://\(bucket)/\(prefix ?? "")")
                .font(.system(.body, design: .monospaced))
                .lineLimit(1)
            Spacer()
        }
    }

    private var localFolderRow: some View {
        HStack {
            Text("Local Folder:")
                .foregroundStyle(.secondary)
            if let folder = localFolder {
                Text(folder.path)
                    .font(.system(.body, design: .monospaced))
                    .lineLimit(1)
                    .truncationMode(.middle)
            } else {
                Text("Not selected")
                    .foregroundStyle(.tertiary)
            }
            Spacer()
            Button("Choose…") {
                chooseFolder()
            }
        }
    }

    private var directionPicker: some View {
        Picker("Direction", selection: $direction) {
            ForEach(SyncDirection.allCases, id: \.self) { dir in
                Text(dir.rawValue).tag(dir)
            }
        }
        .pickerStyle(.segmented)
    }

    private var deleteToggle: some View {
        Toggle("Delete files at destination not present at source", isOn: $deleteExtraFiles)
            .font(.callout)
    }

    @ViewBuilder
    private var statusSection: some View {
        if isSyncing {
            ProgressView()
            if !syncProgress.isEmpty {
                Text(syncProgress)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }

        if let error {
            Text(error)
                .font(.caption)
                .foregroundStyle(.red)
        }

        if completed {
            Label("Sync completed", systemImage: "checkmark.circle.fill")
                .foregroundStyle(.green)
        }
    }

    private var actionButtons: some View {
        HStack {
            Button("Cancel") {
                isPresented = false
            }
            .keyboardShortcut(.cancelAction)

            Spacer()

            Button("Start Sync") {
                Task { await startSync() }
            }
            .buttonStyle(.borderedProminent)
            .disabled(localFolder == nil || isSyncing)
            .keyboardShortcut(.defaultAction)
        }
    }

    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK {
            localFolder = panel.url
        }
    }

    private func startSync() async {
        guard let localFolder,
              let connectionID,
              let service = S3ServiceRegistry.shared.service(for: connectionID) else { return }

        isSyncing = true
        error = nil
        completed = false
        syncProgress = "Syncing…"

        let syncPrefix = prefix ?? ""

        do {
            switch direction {
            case .upload:
                try await service.syncLocalToS3(
                    localPath: localFolder,
                    bucket: bucket,
                    prefix: syncPrefix,
                    delete: deleteExtraFiles
                )
            case .download:
                try await service.syncS3ToLocal(
                    bucket: bucket,
                    prefix: syncPrefix,
                    localPath: localFolder,
                    delete: deleteExtraFiles
                )
            }
            completed = true
            syncProgress = ""
        } catch {
            self.error = S3ServiceError.describe(error)
        }

        isSyncing = false
    }
}
