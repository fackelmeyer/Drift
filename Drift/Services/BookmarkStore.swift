import Foundation
import OSLog

@Observable
@MainActor
final class BookmarkStore {
    static let shared = BookmarkStore()

    var bookmarks: [Bookmark] = []

    @ObservationIgnored private let fileURL: URL
    @ObservationIgnored private static let logger = Logger(subsystem: AppPaths.logSubsystem, category: "Bookmarks")

    init(fileURL: URL = AppPaths.supportFile("bookmarks.json")) {
        self.fileURL = fileURL
        load()
    }

    func bookmarks(for connectionID: UUID) -> [Bookmark] {
        bookmarks.filter { $0.connectionID == connectionID }
    }

    /// Adds a bookmark unless the same location is already bookmarked.
    func add(_ bookmark: Bookmark) {
        let isDuplicate = bookmarks.contains {
            $0.connectionID == bookmark.connectionID && $0.bucket == bookmark.bucket && $0.prefix == bookmark.prefix
        }
        guard !isDuplicate else { return }
        bookmarks.append(bookmark)
        save()
    }

    func remove(_ bookmark: Bookmark) {
        bookmarks.removeAll { $0.id == bookmark.id }
        save()
    }

    /// Drops every bookmark of a deleted connection.
    func removeAll(for connectionID: UUID) {
        bookmarks.removeAll { $0.connectionID == connectionID }
        save()
    }

    private func load() {
        guard let data = try? Data(contentsOf: fileURL) else { return }
        do {
            bookmarks = try JSONDecoder().decode([Bookmark].self, from: data)
        } catch {
            Self.logger.error("Failed to load bookmarks: \(error.localizedDescription, privacy: .public)")
        }
    }

    private func save() {
        do {
            let data = try JSONEncoder().encode(bookmarks)
            try data.write(to: fileURL, options: .atomic)
        } catch {
            Self.logger.error("Failed to save bookmarks: \(error.localizedDescription, privacy: .public)")
        }
    }
}
