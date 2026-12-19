import AppKit
import SwiftUI

struct DetailView: View {
    let selectedItem: RemoteItem?
    var browserState: BrowserState?

    var body: some View {
        if let item = selectedItem {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    // Thumbnail preview
                    if item.isImage,
                       let imageData = browserState?.previewImageData,
                       let nsImage = NSImage(data: imageData) {
                        Image(nsImage: nsImage)
                            .resizable()
                            .aspectRatio(contentMode: .fit)
                            .frame(maxHeight: 200)
                            .clipShape(RoundedRectangle(cornerRadius: 8))
                            .frame(maxWidth: .infinity)
                    }

                    // Icon & Name
                    HStack(spacing: 12) {
                        Image(systemName: item.iconName)
                            .font(.system(size: 40))
                            .foregroundStyle(item.isDirectory ? Color.accentColor : Color.secondary)

                        VStack(alignment: .leading, spacing: 4) {
                            Text(item.name)
                                .font(.title2)
                                .fontWeight(.semibold)
                                .textSelection(.enabled)

                            Text(item.kind.rawValue.capitalized)
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        }
                    }

                    Divider()

                    // Metadata
                    metadataSection(item)

                    Divider()

                    // Actions
                    actionsSection(item)

                    // Tags (S3 files only)
                    // `.id` gives each object fresh @State: without it, tags loaded for the
                    // previously selected file would stay on screen and "Save Tags" would
                    // write them onto the newly selected object.
                    if !item.isDirectory && browserState?.canEditTags == true, let bucket = browserState?.currentBucket {
                        Divider()
                        TagsSection(
                            bucket: bucket,
                            key: item.id,
                            connectionID: browserState?.activeConnectionID
                        )
                        .id("tags-\(bucket)-\(item.id)")
                    }

                    // Versions (S3 files only)
                    if !item.isDirectory && browserState?.canViewVersions == true, let bucket = browserState?.currentBucket {
                        Divider()
                        DisclosureGroup("Versions") {
                            VersionListView(
                                bucket: bucket,
                                key: item.id,
                                connectionID: browserState?.activeConnectionID
                            )
                        }
                        .id("versions-\(bucket)-\(item.id)")
                    }

                    Spacer()
                }
                .padding(20)
            }
            .task(id: item.id) {
                await browserState?.loadThumbnail(for: item)
            }
        } else {
            ContentUnavailableView {
                Label("No Selection", systemImage: "square.dashed")
            } description: {
                Text("Select a file or folder to see its details.")
            }
        }
    }

    @ViewBuilder
    private func metadataSection(_ item: RemoteItem) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Information")
                .font(.headline)

            MetadataRow(label: browserState?.isSFTP == true ? "Path" : "Key", value: item.id)
            MetadataRow(label: "Size", value: item.displaySize)
            MetadataRow(label: "Modified", value: item.displayDate)

            if let storageClass = item.storageClass {
                MetadataRow(label: "Storage Class", value: storageClass)
            }

            if let contentType = item.contentType {
                MetadataRow(label: "Content Type", value: contentType)
            }

            if let perms = item.displayPermissions {
                MetadataRow(label: "Permissions", value: perms)
            }
        }
    }

    @ViewBuilder
    private func actionsSection(_ item: RemoteItem) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Actions")
                .font(.headline)

            HStack(spacing: 8) {
                if !item.isDirectory {
                    Button {
                        Task { await browserState?.previewItem(item) }
                    } label: {
                        Label("Preview", systemImage: "eye")
                    }

                    if browserState?.canGeneratePresignedURL == true {
                        Button {
                            Task { await browserState?.generatePresignedURL(for: item) }
                        } label: {
                            Label("Share Link", systemImage: "link")
                        }
                    }
                }

                if browserState?.isS3 == true, let bucket = browserState?.currentBucket, item.kind != .bucket {
                    Button {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString("s3://\(bucket)/\(item.id)", forType: .string)
                    } label: {
                        Label("Copy S3 URI", systemImage: "doc.on.doc")
                    }
                }

                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(item.id, forType: .string)
                } label: {
                    Label(browserState?.isSFTP == true ? "Copy Path" : "Copy Key", systemImage: "key")
                }
            }
        }
    }
}

// MARK: - Metadata Row

struct MetadataRow: View {
    let label: String
    let value: String

    var body: some View {
        HStack(alignment: .top) {
            Text(label)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .frame(width: 100, alignment: .trailing)

            Text(value)
                .font(.subheadline)
                .textSelection(.enabled)
        }
    }
}

// MARK: - Tags Section

struct TagsSection: View {
    let bucket: String
    let key: String
    let connectionID: UUID?

    @State private var tags: [TagEntry] = []
    @State private var savedTags: [TagEntry] = []
    @State private var isLoading = false
    @State private var error: String?
    @State private var isSaving = false

    /// S3 allows at most 10 tags per object, keys up to 128 and values up to 256 characters.
    private static let maxTags = 10

    private var validationMessage: String? {
        let keys = tags.map { $0.key.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        if Set(keys).count != keys.count { return "Tag keys must be unique" }
        if tags.contains(where: { $0.key.count > 128 }) { return "Tag keys can have at most 128 characters" }
        if tags.contains(where: { $0.value.count > 256 }) { return "Tag values can have at most 256 characters" }
        return nil
    }

    private var hasChanges: Bool {
        tags.map { [$0.key, $0.value] } != savedTags.map { [$0.key, $0.value] }
    }

    struct TagEntry: Identifiable {
        let id = UUID()
        var key: String
        var value: String
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Tags")
                    .font(.headline)
                Spacer()
                if tags.count < Self.maxTags {
                    Button {
                        tags.append(TagEntry(key: "", value: ""))
                    } label: {
                        Image(systemName: "plus")
                            .font(.caption)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Add tag")
                }
            }

            if isLoading {
                ProgressView()
            } else {
                tagsList
                if let message = error ?? validationMessage {
                    Text(message)
                        .font(.caption)
                        .foregroundStyle(.red)
                        .textSelection(.enabled)
                }
                saveButton
            }
        }
        .task {
            await loadTags()
        }
    }

    @ViewBuilder
    private var tagsList: some View {
        ForEach(Array(tags.enumerated()), id: \.element.id) { index, _ in
            HStack(spacing: 8) {
                TextField("Key", text: $tags[index].key)
                    .textFieldStyle(.roundedBorder)
                    .font(.caption)
                TextField("Value", text: $tags[index].value)
                    .textFieldStyle(.roundedBorder)
                    .font(.caption)
                Button {
                    tags.remove(at: index)
                } label: {
                    Image(systemName: "minus.circle")
                        .foregroundStyle(.red)
                        .font(.caption)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Remove tag")
            }
        }
        if tags.isEmpty {
            Text("No tags")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private var saveButton: some View {
        Button {
            Task { await saveTags() }
        } label: {
            if isSaving {
                ProgressView()
                    .controlSize(.small)
            } else {
                Text("Save Tags")
            }
        }
        .buttonStyle(.bordered)
        .disabled(isSaving || !hasChanges || validationMessage != nil)
    }

    private func loadTags() async {
        guard let connectionID,
              let service = ServiceRegistry.shared.s3Service(for: connectionID) else { return }
        isLoading = true
        error = nil
        do {
            let s3Tags = try await service.getObjectTags(bucket: bucket, key: key)
            tags = s3Tags.map { TagEntry(key: $0.key, value: $0.value) }
            savedTags = tags
        } catch {
            self.error = S3ServiceError.describe(error)
        }
        isLoading = false
    }

    private func saveTags() async {
        guard let connectionID,
              let service = ServiceRegistry.shared.s3Service(for: connectionID) else { return }
        isSaving = true
        error = nil
        let validTags = tags
            .map { TagEntry(key: $0.key.trimmingCharacters(in: .whitespaces), value: $0.value) }
            .filter { !$0.key.isEmpty }
        do {
            try await service.putObjectTags(
                bucket: bucket,
                key: key,
                tags: validTags.map { S3Service.S3Tag(key: $0.key, value: $0.value) }
            )
            tags = validTags
            savedTags = validTags
        } catch {
            self.error = S3ServiceError.describe(error)
        }
        isSaving = false
    }
}
