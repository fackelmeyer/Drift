import AppKit
import Foundation
import OSLog

@Observable @MainActor
final class TransferLogStore {
    static let shared = TransferLogStore()
    static let maxEntries = 500

    var entries: [TransferLogEntry] = []

    @ObservationIgnored private let fileURL: URL?
    /// Coalesces writes: a batch of hundreds of files would otherwise rewrite the file per file.
    @ObservationIgnored private var pendingSave: Task<Void, Never>?
    @ObservationIgnored private static let logger = Logger(subsystem: AppPaths.logSubsystem, category: "TransferLog")

    /// - Parameter fileURL: Where to persist the log; `nil` keeps it in memory (tests).
    init(fileURL: URL? = AppPaths.supportFile("transfer_log.json")) {
        self.fileURL = fileURL
        load()
        // Flush a pending debounced write when the app quits.
        NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.flush() }
        }
    }

    func flush() {
        guard pendingSave != nil else { return }
        pendingSave?.cancel()
        pendingSave = nil
        save()
    }

    func append(_ entry: TransferLogEntry) {
        entries.insert(entry, at: 0)
        if entries.count > Self.maxEntries {
            entries.removeLast(entries.count - Self.maxEntries)
        }
        scheduleSave()
    }

    func clear() {
        entries.removeAll()
        pendingSave?.cancel()
        save()
    }

    private func scheduleSave() {
        pendingSave?.cancel()
        pendingSave = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(500))
            guard !Task.isCancelled else { return }
            self?.save()
        }
    }

    private func load() {
        guard let fileURL, let data = try? Data(contentsOf: fileURL) else { return }
        do {
            entries = try JSONDecoder().decode([TransferLogEntry].self, from: data)
        } catch {
            Self.logger.error("Failed to load transfer log: \(error.localizedDescription, privacy: .public)")
        }
    }

    private func save() {
        guard let fileURL else { return }
        do {
            let data = try JSONEncoder().encode(entries)
            try data.write(to: fileURL, options: .atomic)
        } catch {
            Self.logger.error("Failed to save transfer log: \(error.localizedDescription, privacy: .public)")
        }
    }
}
