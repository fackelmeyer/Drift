import Foundation

nonisolated enum TransferDirection: String, Codable, Sendable {
    case upload
    case download
}

nonisolated enum TransferStatus: String, Codable, Sendable {
    case queued
    case active
    case paused
    case completed
    case failed
}

nonisolated struct TransferItem: Identifiable, Equatable, Sendable {
    let id: UUID
    let connectionID: UUID
    let localURL: URL
    let container: String
    let remotePath: String
    let direction: TransferDirection
    var status: TransferStatus
    var progress: Double
    var bytesTransferred: Int64
    var totalBytes: Int64
    var error: String?
    let startedAt: Date
    var retryCount: Int
    let maxRetries: Int
    /// Set when this transfer belongs to a multi-file download (see `TransferGroup`).
    let groupID: UUID?
    /// Earliest time an automatic retry may start (exponential backoff).
    var notBefore: Date?
    /// Security-scoped URL (file or folder picked by the user) that grants sandbox access to
    /// `localURL` for uploads; access is held only while the transfer runs.
    let accessRoot: URL?

    var canRetry: Bool { retryCount < maxRetries }

    /// Resets progress and error state so the item can be queued again.
    mutating func requeue(notBefore: Date? = nil) {
        status = .queued
        progress = 0
        bytesTransferred = 0
        self.notBefore = notBefore
    }

    init(
        id: UUID = UUID(),
        connectionID: UUID,
        localURL: URL,
        container: String,
        remotePath: String,
        direction: TransferDirection,
        status: TransferStatus = .queued,
        progress: Double = 0,
        bytesTransferred: Int64 = 0,
        totalBytes: Int64 = 0,
        error: String? = nil,
        startedAt: Date = .now,
        retryCount: Int = 0,
        maxRetries: Int = 3,
        groupID: UUID? = nil,
        accessRoot: URL? = nil
    ) {
        self.id = id
        self.connectionID = connectionID
        self.localURL = localURL
        self.container = container
        self.remotePath = remotePath
        self.direction = direction
        self.status = status
        self.progress = progress
        self.bytesTransferred = bytesTransferred
        self.totalBytes = totalBytes
        self.error = error
        self.startedAt = startedAt
        self.retryCount = retryCount
        self.maxRetries = maxRetries
        self.groupID = groupID
        self.accessRoot = accessRoot
    }

    var displayName: String {
        localURL.lastPathComponent
    }

    var statusIcon: String {
        switch status {
        case .queued: return "clock"
        case .active: return direction == .upload ? "arrow.up.circle.fill" : "arrow.down.circle.fill"
        case .paused: return "pause.circle.fill"
        case .completed: return "checkmark.circle.fill"
        case .failed: return "xmark.circle.fill"
        }
    }

    var isActive: Bool {
        status == .active
    }

    var isTerminal: Bool {
        status == .completed || status == .failed
    }
}
