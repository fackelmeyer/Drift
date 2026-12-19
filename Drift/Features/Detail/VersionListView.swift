import SwiftUI

struct VersionListView: View {
    let bucket: String
    let key: String
    let connectionID: UUID?

    @State private var versions: [S3Service.ObjectVersion] = []
    @State private var isLoading = false
    @State private var error: String?

    var body: some View {
        Group {
            if isLoading {
                ProgressView()
                    .frame(maxWidth: .infinity, alignment: .center)
            } else if let error {
                Text(error)
                    .font(.caption)
                    .foregroundStyle(.red)
            } else if versions.isEmpty {
                Text("No versions available")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                versionList
            }
        }
        .task {
            await loadVersions()
        }
    }

    @ViewBuilder
    private var versionList: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(versions) { version in
                VersionRow(
                    version: version,
                    bucket: bucket,
                    key: key,
                    connectionID: connectionID,
                    onReload: { Task { await loadVersions() } },
                    onError: { error = $0 }
                )
            }
        }
    }

    private func loadVersions() async {
        guard let connectionID,
              let service = ServiceRegistry.shared.s3Service(for: connectionID) else { return }
        isLoading = true
        error = nil
        do {
            versions = try await service.listObjectVersions(bucket: bucket, key: key)
        } catch {
            self.error = S3ServiceError.describe(error)
        }
        isLoading = false
    }
}

// MARK: - Version Row

struct VersionRow: View {
    let version: S3Service.ObjectVersion
    let bucket: String
    let key: String
    let connectionID: UUID?
    let onReload: () -> Void
    let onError: (String) -> Void

    @State private var isRestoring = false

    private static let dateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateStyle = .medium
        f.timeStyle = .short
        return f
    }()

    var body: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 4) {
                    Text(version.id.count > 12 ? version.id.prefix(12) + "…" : version.id)
                        .font(.system(.caption, design: .monospaced))
                    if version.isLatest {
                        Text("Latest")
                            .font(.caption2)
                            .padding(.horizontal, 4)
                            .padding(.vertical, 1)
                            .background(.blue.opacity(0.2))
                            .clipShape(Capsule())
                    }
                    if version.isDeleteMarker {
                        Text("Delete Marker")
                            .font(.caption2)
                            .foregroundStyle(.red)
                    }
                }
                HStack(spacing: 8) {
                    if let date = version.lastModified {
                        Text(Self.dateFormatter.string(from: date))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    if let size = version.size {
                        Text(FileSize.formatted(bytes: size))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }

            Spacer()

            if !version.isLatest && !version.isDeleteMarker {
                Button("Restore") {
                    Task { await restoreVersion() }
                }
                .font(.caption)
                .buttonStyle(.bordered)
                .disabled(isRestoring)
                .help("Copy this version over the current one. The current version stays in the history.")
            }
        }
        .padding(.vertical, 2)
    }

    private func restoreVersion() async {
        guard let connectionID,
              let service = ServiceRegistry.shared.s3Service(for: connectionID) else { return }
        isRestoring = true
        defer { isRestoring = false }
        do {
            try await service.restoreObjectVersion(bucket: bucket, key: key, versionId: version.id)
            onReload()
        } catch {
            onError("Restore failed: \(S3ServiceError.describe(error))")
        }
    }
}
