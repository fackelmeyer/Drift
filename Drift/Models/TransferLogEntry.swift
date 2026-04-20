import Foundation

nonisolated enum TransferLogStatus: String, Codable, Sendable {
    case completed
    case failed
}

nonisolated struct TransferLogEntry: Identifiable, Codable, Sendable {
    let id: UUID
    let fileName: String
    let bucket: String
    let remoteKey: String
    let direction: TransferDirection
    let totalBytes: Int64
    let status: TransferLogStatus
    let error: String?
    let completedAt: Date

    init(
        id: UUID = UUID(),
        fileName: String,
        bucket: String,
        remoteKey: String,
        direction: TransferDirection,
        totalBytes: Int64,
        status: TransferLogStatus,
        error: String? = nil,
        completedAt: Date = .now
    ) {
        self.id = id
        self.fileName = fileName
        self.bucket = bucket
        self.remoteKey = remoteKey
        self.direction = direction
        self.totalBytes = totalBytes
        self.status = status
        self.error = error
        self.completedAt = completedAt
    }
}
