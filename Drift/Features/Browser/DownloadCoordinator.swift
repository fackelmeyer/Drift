//
//  DownloadCoordinator.swift
//  Drift
//
//  Created by Jonas Fackelmeyer on 21.09.26.
//

import AppKit
import UniformTypeIdentifiers

/// Turns a browser selection into queued downloads.
///
/// - Single file: save panel (or the default download folder) — unchanged behaviour.
/// - Folders / multi-selection: one destination folder, remote structure mirrored locally,
///   every file queued as part of a `TransferGroup`.
/// - "Download as ZIP": same, but staged in a temp folder and zipped once all files arrived.
@MainActor
struct DownloadCoordinator {
    let state: BrowserState
    let transferQueue: TransferQueue

    // MARK: - Entry Points

    func download(_ items: [RemoteItem]) {
        let items = downloadable(items)
        guard !items.isEmpty else { return }

        if items.count == 1, let item = items.first, item.kind == .file {
            downloadSingleFile(item)
            return
        }

        guard let folder = destinationFolder(itemCount: items.count) else { return }
        let name = groupName(for: items)
        Task {
            await queue(items, into: folder, groupName: name, destination: folder, archive: nil)
        }
    }

    func downloadAsZip(_ items: [RemoteItem]) {
        let items = downloadable(items)
        guard !items.isEmpty else { return }

        let name = RemotePath.safeLocalComponent(groupName(for: items))
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.zip]
        panel.nameFieldStringValue = name + ".zip"
        panel.canCreateDirectories = true
        panel.message = "Choose where to save the ZIP archive"
        guard panel.runModal() == .OK, let zipURL = panel.url else { return }

        // Stage under a unique temp root; the inner folder becomes the archive's top-level entry.
        let archiveName = zipURL.deletingPathExtension().lastPathComponent
        let stagingRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("DriftArchive", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        let stagingDirectory = stagingRoot.appendingPathComponent(archiveName, isDirectory: true)
        let archive = ArchiveTarget(stagingRoot: stagingRoot, stagingDirectory: stagingDirectory, destination: zipURL)

        Task {
            await queue(items, into: stagingDirectory, groupName: archiveName + ".zip", destination: zipURL, archive: archive)
        }
    }

    // MARK: - Single File

    private func downloadSingleFile(_ item: RemoteItem) {
        guard let bucket = state.currentBucket,
              let connectionID = state.activeConnectionID else { return }

        let safeName = RemotePath.safeLocalComponent(item.name)
        let destinationURL: URL
        if let defaultFolder = AppSettings.shared.defaultDownloadFolder {
            // No save panel here, so never overwrite silently: "file 2.txt" like Safari/Finder.
            destinationURL = RemotePath.uniqueFileURL(for: defaultFolder.appendingPathComponent(safeName))
        } else {
            let panel = NSSavePanel()
            panel.nameFieldStringValue = safeName
            panel.canCreateDirectories = true
            guard panel.runModal() == .OK, let url = panel.url else { return }
            destinationURL = url
        }

        transferQueue.queueDownload(
            connectionID: connectionID,
            container: bucket,
            remotePath: item.id,
            destination: destinationURL,
            totalBytes: item.size ?? 0
        )
    }

    // MARK: - Batch

    private func queue(
        _ items: [RemoteItem],
        into folder: URL,
        groupName: String,
        destination: URL,
        archive: ArchiveTarget?
    ) async {
        guard let bucket = state.currentBucket,
              let connectionID = state.activeConnectionID else { return }

        state.isPreparingDownload = true
        defer { state.isPreparingDownload = false }

        let plan: BrowserState.DownloadPlan
        do {
            plan = try await state.planDownload(of: items, into: folder)
            let fm = FileManager.default
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
            for directory in plan.directories {
                try fm.createDirectory(at: directory, withIntermediateDirectories: true)
            }
            for request in plan.requests {
                try fm.createDirectory(
                    at: request.localURL.deletingLastPathComponent(),
                    withIntermediateDirectories: true
                )
            }
        } catch {
            state.error = "Could not prepare download: \(error.localizedDescription)"
            if let archive { try? FileManager.default.removeItem(at: archive.stagingRoot) }
            return
        }

        let group = TransferGroup(
            name: groupName,
            fileCount: plan.requests.count,
            totalBytes: plan.totalBytes,
            destination: destination,
            archive: archive
        )
        transferQueue.queueDownloadBatch(
            connectionID: connectionID,
            container: bucket,
            group: group,
            requests: plan.requests
        )
    }

    // MARK: - Helpers

    private func downloadable(_ items: [RemoteItem]) -> [RemoteItem] {
        guard state.currentBucket != nil else { return [] }
        return items.filter { $0.kind != .bucket }
    }

    private func destinationFolder(itemCount: Int) -> URL? {
        if let defaultFolder = AppSettings.shared.defaultDownloadFolder {
            return defaultFolder
        }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = "Download"
        panel.message = itemCount == 1
            ? "Choose where to save the folder"
            : "Choose where to save \(itemCount) items"
        guard panel.runModal() == .OK, let url = panel.url else { return nil }
        return url
    }

    private func groupName(for items: [RemoteItem]) -> String {
        if items.count == 1, let item = items.first {
            return item.name
        }
        let location = state.pathComponents.last ?? ""
        let base = (location.isEmpty || location == "/") ? "Download" : location
        return "\(base) (\(items.count) items)"
    }
}
