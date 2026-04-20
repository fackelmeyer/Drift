import Foundation

// MARK: - S3 Provider Presets

enum S3Provider: String, CaseIterable, Identifiable, Codable, Sendable {
    case custom = "Custom"
    case aws = "Amazon S3"
    case cloudflareR2 = "Cloudflare R2"
    case minIO = "MinIO"
    case hetzner = "Hetzner Object Storage"
    case wasabi = "Wasabi"
    case backblazeB2 = "Backblaze B2"

    var id: String { rawValue }

    var defaultEndpoint: String {
        switch self {
        case .custom, .aws: return ""
        case .cloudflareR2: return "https://<account-id>.r2.cloudflarestorage.com"
        case .minIO: return "http://localhost:9000"
        case .hetzner: return "https://fsn1.your-objectstorage.com"
        case .wasabi: return "https://s3.wasabisys.com"
        case .backblazeB2: return "https://s3.us-west-004.backblazeb2.com"
        }
    }

    var defaultRegion: String {
        switch self {
        case .custom: return "us-east-1"
        case .aws: return "us-east-1"
        case .cloudflareR2: return "auto"
        case .minIO: return "us-east-1"
        case .hetzner: return "fsn1"
        case .wasabi: return "us-east-1"
        case .backblazeB2: return "us-west-004"
        }
    }

    var requiresForcePathStyle: Bool {
        switch self {
        case .custom, .aws: return false
        case .cloudflareR2, .minIO, .hetzner, .wasabi, .backblazeB2: return true
        }
    }
}

// MARK: - S3 Connection Model

struct S3Connection: Identifiable, Codable, Hashable, Sendable {
    let id: UUID
    var name: String
    var provider: S3Provider
    var endpoint: String
    var region: String
    var accessKeyID: String
    var forcePathStyle: Bool
    var defaultBucket: String?

    init(
        id: UUID = UUID(),
        name: String = "",
        provider: S3Provider = .custom,
        endpoint: String = "",
        region: String = "us-east-1",
        accessKeyID: String = "",
        forcePathStyle: Bool = false,
        defaultBucket: String? = nil
    ) {
        self.id = id
        self.name = name
        self.provider = provider
        self.endpoint = endpoint
        self.region = region
        self.accessKeyID = accessKeyID
        self.forcePathStyle = forcePathStyle
        self.defaultBucket = defaultBucket
    }
}

// MARK: - Connection Store

@Observable
final class ConnectionStore {
    var connections: [S3Connection] = []

    private let fileURL: URL

    init() {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        let driftDir = appSupport.appendingPathComponent("Drift", isDirectory: true)
        try? FileManager.default.createDirectory(at: driftDir, withIntermediateDirectories: true)
        self.fileURL = driftDir.appendingPathComponent("connections.json")
        load()
    }

    func save() {
        do {
            let data = try JSONEncoder().encode(connections)
            try data.write(to: fileURL, options: .atomic)
        } catch {
            print("Failed to save connections: \(error)")
        }
    }

    func load() {
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return }
        do {
            let data = try Data(contentsOf: fileURL)
            connections = try JSONDecoder().decode([S3Connection].self, from: data)
        } catch {
            print("Failed to load connections: \(error)")
        }
    }

    func add(_ connection: S3Connection) {
        connections.append(connection)
        save()
    }

    func update(_ connection: S3Connection) {
        if let index = connections.firstIndex(where: { $0.id == connection.id }) {
            connections[index] = connection
            save()
        }
    }

    func delete(_ connection: S3Connection) {
        connections.removeAll { $0.id == connection.id }
        save()
    }
}
