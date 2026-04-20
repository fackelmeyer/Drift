import Foundation

@Observable @MainActor
final class AppSettings {
    static let shared = AppSettings()

    var maxConcurrentTransfers: Int = 4 {
        didSet { UserDefaults.standard.set(maxConcurrentTransfers, forKey: "maxConcurrentTransfers") }
    }

    var defaultDownloadFolder: URL? {
        didSet {
            if let url = defaultDownloadFolder {
                if let data = try? url.bookmarkData(options: .withSecurityScope) {
                    UserDefaults.standard.set(data, forKey: "defaultDownloadFolder")
                }
            } else {
                UserDefaults.standard.removeObject(forKey: "defaultDownloadFolder")
            }
        }
    }

    private init() { load() }

    private func load() {
        let stored = UserDefaults.standard.integer(forKey: "maxConcurrentTransfers")
        if stored > 0 {
            maxConcurrentTransfers = stored
        }

        if let data = UserDefaults.standard.data(forKey: "defaultDownloadFolder") {
            var isStale = false
            if let url = try? URL(resolvingBookmarkData: data, options: .withSecurityScope, bookmarkDataIsStale: &isStale) {
                if isStale {
                    // Re-save the bookmark
                    if let newData = try? url.bookmarkData(options: .withSecurityScope) {
                        UserDefaults.standard.set(newData, forKey: "defaultDownloadFolder")
                    }
                }
                defaultDownloadFolder = url
            }
        }
    }
}
