import Foundation
import OSLog

@Observable @MainActor
final class AppSettings {
    static let shared = AppSettings()

    static let concurrentTransferRange = 1...8

    private enum Keys {
        static let maxConcurrentTransfers = "maxConcurrentTransfers"
        static let defaultDownloadFolder = "defaultDownloadFolder"
    }

    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private static let logger = Logger(subsystem: AppPaths.logSubsystem, category: "Settings")

    /// The folder whose security scope is currently open. Each successful
    /// `startAccessingSecurityScopedResource()` must be balanced by exactly one `stop…` call.
    @ObservationIgnored private var scopedFolder: URL?

    var maxConcurrentTransfers: Int = 4 {
        didSet { defaults.set(maxConcurrentTransfers, forKey: Keys.maxConcurrentTransfers) }
    }

    /// Downloads go here without asking. Access stays open for the app's lifetime.
    private(set) var defaultDownloadFolder: URL?

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let stored = defaults.integer(forKey: Keys.maxConcurrentTransfers)
        if Self.concurrentTransferRange.contains(stored) {
            maxConcurrentTransfers = stored
        }
        restoreDownloadFolder()
    }

    /// Sets (or clears, with `nil`) the default download folder and persists it as a
    /// security-scoped bookmark so access survives relaunches inside the sandbox.
    func setDefaultDownloadFolder(_ url: URL?) {
        guard let url else {
            closeScope()
            defaultDownloadFolder = nil
            defaults.removeObject(forKey: Keys.defaultDownloadFolder)
            return
        }
        do {
            let data = try url.bookmarkData(options: .withSecurityScope, includingResourceValuesForKeys: nil, relativeTo: nil)
            defaults.set(data, forKey: Keys.defaultDownloadFolder)
        } catch {
            Self.logger.error("Could not bookmark download folder: \(error.localizedDescription, privacy: .public)")
        }
        openScope(url)
        defaultDownloadFolder = url
    }

    private func restoreDownloadFolder() {
        guard let data = defaults.data(forKey: Keys.defaultDownloadFolder) else { return }
        do {
            var isStale = false
            let url = try URL(
                resolvingBookmarkData: data,
                options: .withSecurityScope,
                relativeTo: nil,
                bookmarkDataIsStale: &isStale
            )
            openScope(url)
            if isStale, let refreshed = try? url.bookmarkData(options: .withSecurityScope, includingResourceValuesForKeys: nil, relativeTo: nil) {
                defaults.set(refreshed, forKey: Keys.defaultDownloadFolder)
            }
            defaultDownloadFolder = url
        } catch {
            Self.logger.error("Could not resolve download folder bookmark: \(error.localizedDescription, privacy: .public)")
            defaults.removeObject(forKey: Keys.defaultDownloadFolder)
        }
    }

    private func openScope(_ url: URL) {
        closeScope()
        if url.startAccessingSecurityScopedResource() {
            scopedFolder = url
        }
    }

    private func closeScope() {
        scopedFolder?.stopAccessingSecurityScopedResource()
        scopedFolder = nil
    }
}
