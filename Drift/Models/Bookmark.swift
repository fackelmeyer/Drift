import Foundation

struct Bookmark: Identifiable, Codable, Sendable {
    let id: UUID
    let connectionID: UUID
    var name: String
    let bucket: String
    let prefix: String?
    let createdAt: Date

    init(connectionID: UUID, name: String, bucket: String, prefix: String?, createdAt: Date = Date()) {
        self.id = UUID()
        self.connectionID = connectionID
        self.name = name
        self.bucket = bucket
        self.prefix = prefix
        self.createdAt = createdAt
    }
}
