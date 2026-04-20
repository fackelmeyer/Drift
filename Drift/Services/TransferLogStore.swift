import Foundation

@Observable @MainActor
final class TransferLogStore {
    static let shared = TransferLogStore()

    var entries: [TransferLogEntry] = []

    private let fileURL: URL

    private init() {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        let driftDir = appSupport.appendingPathComponent("Drift", isDirectory: true)
        try? FileManager.default.createDirectory(at: driftDir, withIntermediateDirectories: true)
        self.fileURL = driftDir.appendingPathComponent("transfer_log.json")
        load()
    }

    func append(_ entry: TransferLogEntry) {
        entries.insert(entry, at: 0)
        // Keep last 500 entries
        if entries.count > 500 {
            entries = Array(entries.prefix(500))
        }
        save()
    }

    func clear() {
        entries.removeAll()
        save()
    }

    private func load() {
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return }
        do {
            let data = try Data(contentsOf: fileURL)
            entries = try JSONDecoder().decode([TransferLogEntry].self, from: data)
        } catch {
            print("Failed to load transfer log: \(error)")
        }
    }

    private func save() {
        do {
            let data = try JSONEncoder().encode(entries)
            try data.write(to: fileURL, options: .atomic)
        } catch {
            print("Failed to save transfer log: \(error)")
        }
    }
}
