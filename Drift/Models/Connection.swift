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

// MARK: - Unified Connection Wrapper

enum Connection: Identifiable, Codable, Hashable, Sendable {
    case s3(S3Connection)
    case sftp(SFTPConnection)

    var id: UUID {
        switch self {
        case .s3(let c): return c.id
        case .sftp(let c): return c.id
        }
    }

    var name: String {
        switch self {
        case .s3(let c): return c.name
        case .sftp(let c): return c.name
        }
    }

    var connectionType: ConnectionType {
        switch self {
        case .s3: return .s3
        case .sftp: return .sftp
        }
    }

    var iconName: String {
        switch self {
        case .s3: return "externaldrive"
        case .sftp: return "server.rack"
        }
    }

    var subtitle: String {
        switch self {
        case .s3(let c):
            return c.provider == .custom ? c.endpoint : c.provider.rawValue
        case .sftp(let c):
            return "\(c.host):\(c.port)"
        }
    }
}

// MARK: - Connection Store

@Observable
final class ConnectionStore {
    var connections: [Connection] = []

    private let fileURL: URL
    private let backupURL: URL

    init() {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        let driftDir = appSupport.appendingPathComponent("Drift", isDirectory: true)
        try? FileManager.default.createDirectory(at: driftDir, withIntermediateDirectories: true)
        self.fileURL = driftDir.appendingPathComponent("connections.json")
        self.backupURL = driftDir.appendingPathComponent("connections.backup.json")
        load()
    }

    // MARK: - Convenience accessors

    var s3Connections: [S3Connection] {
        connections.compactMap { if case .s3(let c) = $0 { return c } else { return nil } }
    }

    var sftpConnections: [SFTPConnection] {
        connections.compactMap { if case .sftp(let c) = $0 { return c } else { return nil } }
    }

    // MARK: - Persistence

    /// Decodes a `Connection` but never throws — a single malformed/legacy entry becomes `nil`
    /// instead of failing the whole array, so one bad record can't wipe every connection.
    private struct FailableConnection: Decodable, Sendable {
        let value: Connection?
        init(from decoder: Decoder) throws {
            value = try? Connection(from: decoder)
        }
    }

    func save() {
        do {
            let data = try JSONEncoder().encode(connections)
            // Keep a one-generation backup so a bad write/crash/schema change can't lose everything.
            if FileManager.default.fileExists(atPath: fileURL.path) {
                try? FileManager.default.removeItem(at: backupURL)
                try? FileManager.default.copyItem(at: fileURL, to: backupURL)
            }
            try data.write(to: fileURL, options: .atomic)
        } catch {
            print("Failed to save connections: \(error)")
        }
    }

    func load() {
        guard FileManager.default.fileExists(atPath: fileURL.path),
              let data = try? Data(contentsOf: fileURL) else { return }

        // 1. Normal path: strict unified format.
        if let decoded = try? JSONDecoder().decode([Connection].self, from: data) {
            connections = decoded
            return
        }

        // 2. Migrate the original flat [S3Connection] format.
        if let legacy = try? JSONDecoder().decode([S3Connection].self, from: data) {
            connections = legacy.map { .s3($0) }
            save()
            return
        }

        // 3. Last resort: recover whatever entries are still valid instead of losing all of them.
        if let wrapped = try? JSONDecoder().decode([FailableConnection].self, from: data) {
            let recovered = wrapped.compactMap(\.value)
            if !recovered.isEmpty {
                connections = recovered
                save() // rewrite cleanly, dropping only the unrecoverable entries
            } else {
                // Nothing decoded but the file is non-empty — DON'T overwrite it, so the data
                // stays on disk for manual recovery instead of being silently destroyed.
                print("ConnectionStore: could not decode any of \(wrapped.count) stored connections; leaving file intact.")
            }
        }
    }

    // MARK: - Export / Import (portable backup)

    /// A self-contained backup of every connection and its secret. Import restores connections even
    /// after a reinstall, a re-signed build, or moving to another Mac.
    struct ExportBundle: Codable, Sendable {
        var version: Int = 1
        var connections: [Connection]
        /// connectionID.uuidString → secret (S3 secret key or SFTP password/passphrase).
        var secrets: [String: String]
    }

    private func serviceType(for connection: Connection) -> KeychainServiceType {
        connection.connectionType == .sftp ? .sftp : .s3
    }

    func exportData() throws -> Data {
        var secrets: [String: String] = [:]
        for connection in connections {
            if let secret = try? KeychainService.loadSecretKey(for: connection.id, serviceType: serviceType(for: connection)) {
                secrets[connection.id.uuidString] = secret
            }
        }
        let bundle = ExportBundle(connections: connections, secrets: secrets)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(bundle)
    }

    /// Imports a bundle, merging by connection id (existing entries are updated). Secrets are written
    /// back into the Data Protection keychain.
    @discardableResult
    func importData(_ data: Data) throws -> Int {
        let bundle = try JSONDecoder().decode(ExportBundle.self, from: data)
        for connection in bundle.connections {
            if let index = connections.firstIndex(where: { $0.id == connection.id }) {
                connections[index] = connection
            } else {
                connections.append(connection)
            }
            if let secret = bundle.secrets[connection.id.uuidString] {
                try? KeychainService.saveSecretKey(secret, for: connection.id, serviceType: serviceType(for: connection))
            }
        }
        save()
        return bundle.connections.count
    }

    // MARK: - S3 CRUD

    func addS3(_ connection: S3Connection) {
        connections.append(.s3(connection))
        save()
    }

    func updateS3(_ connection: S3Connection) {
        if let index = connections.firstIndex(where: { $0.id == connection.id }) {
            connections[index] = .s3(connection)
            save()
        }
    }

    // MARK: - SFTP CRUD

    func addSFTP(_ connection: SFTPConnection) {
        connections.append(.sftp(connection))
        save()
    }

    func updateSFTP(_ connection: SFTPConnection) {
        if let index = connections.firstIndex(where: { $0.id == connection.id }) {
            connections[index] = .sftp(connection)
            save()
        }
    }

    // MARK: - Generic

    func delete(_ connection: Connection) {
        connections.removeAll { $0.id == connection.id }
        save()
    }

    func deleteByID(_ id: UUID) {
        connections.removeAll { $0.id == id }
        save()
    }
}
