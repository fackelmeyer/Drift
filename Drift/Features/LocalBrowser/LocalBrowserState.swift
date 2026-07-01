//
//  LocalBrowserState.swift
//  Drift
//
//  Created by Jonas Fackelmeyer on 20.04.26.
//

import AppKit
import Foundation

@Observable
@MainActor
final class LocalBrowserState {

    // MARK: - State

    var items: [LocalItem] = []
    var currentDirectory: URL?
    var pathComponents: [String] = []
    var isLoading: Bool = false
    var error: String?
    var sortOrder: SortOrder = .name
    var sortAscending: Bool = true

    enum SortOrder: String, CaseIterable {
        case name = "Name"
        case size = "Size"
        case date = "Date"
    }

    // MARK: - Directory Watcher

    @ObservationIgnored private var watcherSource: DispatchSourceFileSystemObject?
    @ObservationIgnored private var watcherFD: Int32 = -1

    // MARK: - Bookmark Persistence Keys

    private static let bookmarkKey = "localBrowserRootBookmark"

    // MARK: - Computed

    var sortedItems: [LocalItem] {
        let sorted: [LocalItem]
        switch sortOrder {
        case .name:
            sorted = items.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        case .size:
            sorted = items.sorted { ($0.size ?? 0) < ($1.size ?? 0) }
        case .date:
            sorted = items.sorted { ($0.lastModified ?? .distantPast) < ($1.lastModified ?? .distantPast) }
        }
        let folders = sorted.filter { $0.isDirectory }
        let files = sorted.filter { !$0.isDirectory }
        return sortAscending
            ? folders + files
            : folders.reversed() + files.reversed()
    }

    // MARK: - Init

    init() {
        restoreFromBookmark()
    }

    // MARK: - Folder Selection

    func chooseRootFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = "Select"
        panel.message = "Choose a local folder to browse"

        guard panel.runModal() == .OK, let url = panel.url else { return }
        setRootDirectory(url)
    }

    func setRootDirectory(_ url: URL) {
        currentDirectory?.stopAccessingSecurityScopedResource()

        if let data = try? url.bookmarkData(options: .withSecurityScope) {
            UserDefaults.standard.set(data, forKey: Self.bookmarkKey)
        }

        _ = url.startAccessingSecurityScopedResource()
        currentDirectory = url
        pathComponents = buildPathComponents(for: url)
        loadDirectory()
    }

    // MARK: - Navigation

    func navigateToFolder(_ item: LocalItem) {
        guard item.isDirectory else { return }
        currentDirectory = item.url
        pathComponents = buildPathComponents(for: item.url)
        loadDirectory()
    }

    func navigateUp() {
        guard let current = currentDirectory else { return }
        guard pathComponents.count > 1 else { return }
        let parent = current.deletingLastPathComponent()
        currentDirectory = parent
        pathComponents = buildPathComponents(for: parent)
        loadDirectory()
    }

    func navigateToPathComponent(at index: Int) {
        guard index < pathComponents.count else { return }

        // Reconstruct URL from path components
        guard let rootURL = resolveRootURL() else { return }
        let rootComponents = rootURL.pathComponents.filter { $0 != "/" }

        // Find where our displayed components start in the root
        let fullComponents = rootComponents.prefix(rootComponents.count - pathComponents.count + index + 1)
        var target = URL(fileURLWithPath: "/")
        for component in fullComponents {
            target = target.appendingPathComponent(component)
        }

        currentDirectory = target
        pathComponents = Array(pathComponents.prefix(index + 1))
        loadDirectory()
    }

    func refresh() {
        loadDirectory()
    }

    // MARK: - Directory Loading

    func loadDirectory() {
        guard let directory = currentDirectory else { return }
        isLoading = true
        error = nil

        let resourceKeys: Set<URLResourceKey> = [
            .nameKey, .isDirectoryKey, .fileSizeKey, .contentModificationDateKey
        ]

        do {
            let contents = try FileManager.default.contentsOfDirectory(
                at: directory,
                includingPropertiesForKeys: Array(resourceKeys),
                options: [.skipsHiddenFiles]
            )

            items = contents.compactMap { url -> LocalItem? in
                guard let values = try? url.resourceValues(forKeys: resourceKeys) else { return nil }
                return LocalItem(
                    id: url.path,
                    name: values.name ?? url.lastPathComponent,
                    url: url,
                    isDirectory: values.isDirectory ?? false,
                    size: values.fileSize.map { Int64($0) },
                    lastModified: values.contentModificationDate
                )
            }
        } catch {
            self.error = error.localizedDescription
            items = []
        }

        isLoading = false
        startWatching(directory)
    }

    // MARK: - Directory Watching

    private func startWatching(_ directory: URL) {
        stopWatching()

        let fd = open(directory.path, O_EVTONLY)
        guard fd >= 0 else { return }
        watcherFD = fd

        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd,
            eventMask: [.write, .rename, .delete, .link],
            queue: .main
        )

        source.setEventHandler { [weak self] in
            Task { @MainActor in
                self?.loadDirectory()
            }
        }

        source.setCancelHandler {
            close(fd)
        }

        source.resume()
        watcherSource = source
    }

    private func stopWatching() {
        watcherSource?.cancel()
        watcherSource = nil
        watcherFD = -1
    }

    // MARK: - Persistence

    private func restoreFromBookmark() {
        guard let data = UserDefaults.standard.data(forKey: Self.bookmarkKey) else { return }
        var isStale = false
        guard let url = try? URL(
            resolvingBookmarkData: data,
            options: .withSecurityScope,
            bookmarkDataIsStale: &isStale
        ) else { return }

        if isStale {
            if let newData = try? url.bookmarkData(options: .withSecurityScope) {
                UserDefaults.standard.set(newData, forKey: Self.bookmarkKey)
            }
        }

        _ = url.startAccessingSecurityScopedResource()
        currentDirectory = url
        pathComponents = buildPathComponents(for: url)
        loadDirectory()
    }

    private func resolveRootURL() -> URL? {
        guard let data = UserDefaults.standard.data(forKey: Self.bookmarkKey) else { return nil }
        var isStale = false
        return try? URL(resolvingBookmarkData: data, options: .withSecurityScope, bookmarkDataIsStale: &isStale)
    }

    // MARK: - Helpers

    private func buildPathComponents(for url: URL) -> [String] {
        url.pathComponents.filter { $0 != "/" }
    }

    deinit {
        watcherSource?.cancel()
        watcherSource = nil
        watcherFD = -1
    }
}
