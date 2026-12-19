import Foundation

struct RemoteItem: Identifiable, Hashable, Sendable {
    let id: String
    let name: String
    let kind: Kind
    let size: Int64?
    let lastModified: Date?
    let storageClass: String?
    let contentType: String?
    let permissions: UInt32?

    nonisolated init(
        id: String,
        name: String,
        kind: Kind,
        size: Int64?,
        lastModified: Date?,
        storageClass: String?,
        contentType: String?,
        permissions: UInt32? = nil
    ) {
        self.id = id
        self.name = name
        self.kind = kind
        self.size = size
        self.lastModified = lastModified
        self.storageClass = storageClass
        self.contentType = contentType
        self.permissions = permissions
    }

    enum Kind: String, Sendable, Hashable {
        case bucket
        case folder
        case file
    }

    var isDirectory: Bool {
        kind == .folder || kind == .bucket
    }

    private static let textExtensions: Set<String> = [
        "txt", "md", "json", "xml", "yaml", "yml", "csv", "log",
        "html", "css", "js", "ts", "py", "rb", "go", "rs", "swift",
        "sh", "bash", "zsh", "toml", "ini", "cfg", "conf", "env",
        "sql", "graphql", "proto",
    ]

    /// Extension-less or dot files that are plain text by convention.
    private static let textFileNames: Set<String> = [
        "dockerfile", "makefile", "readme", "license", ".env", ".gitignore",
        ".dockerignore", ".editorconfig", ".htaccess", ".bashrc", ".zshrc", ".profile",
    ]

    /// Formats `NSImage` can decode, used for the detail thumbnail.
    private static let imageExtensions: Set<String> = [
        "jpg", "jpeg", "png", "gif", "webp", "heic", "bmp", "tiff", "tif",
    ]

    private var lowercasedExtension: String {
        (name as NSString).pathExtension.lowercased()
    }

    var isTextEditable: Bool {
        guard kind == .file else { return false }
        guard let size, size <= 5 * 1024 * 1024 else { return false }
        return Self.textExtensions.contains(lowercasedExtension)
            || Self.textFileNames.contains(name.lowercased())
            || name.lowercased().hasPrefix(".env.")
    }

    /// Whether a small inline thumbnail can be shown in the detail pane.
    var isImage: Bool {
        kind == .file && Self.imageExtensions.contains(lowercasedExtension)
    }

    var displaySize: String {
        guard let size else { return "—" }
        return FileSize.formatted(bytes: size)
    }

    var displayDate: String {
        guard let lastModified else { return "—" }
        return Self.dateFormatter.string(from: lastModified)
    }

    var iconName: String {
        switch kind {
        case .bucket: return "tray.2.fill"
        case .folder: return "folder.fill"
        case .file: return fileIconName
        }
    }

    private var fileIconName: String {
        switch lowercasedExtension {
        case "jpg", "jpeg", "png", "gif", "webp", "heic", "svg":
            return "photo"
        case "mp4", "mov", "avi", "mkv":
            return "film"
        case "mp3", "wav", "aac", "flac":
            return "music.note"
        case "pdf":
            return "doc.richtext"
        case "zip", "gz", "tar", "rar", "7z":
            return "doc.zipper"
        case "json", "xml", "yaml", "yml":
            return "curlybraces"
        case "swift", "js", "ts", "py", "rb", "go", "rs":
            return "chevron.left.forwardslash.chevron.right"
        case "txt", "md", "csv", "log":
            return "doc.text"
        default:
            return "doc"
        }
    }

    // MARK: - SFTP Helpers

    var displayPermissions: String? {
        guard let permissions else { return nil }
        return Self.formatUnixPermissions(permissions)
    }

    private static func formatUnixPermissions(_ mode: UInt32) -> String {
        let perms = ["---", "--x", "-w-", "-wx", "r--", "r-x", "rw-", "rwx"]
        let owner = perms[Int((mode >> 6) & 0o7)]
        let group = perms[Int((mode >> 3) & 0o7)]
        let other = perms[Int(mode & 0o7)]
        return owner + group + other
    }

    private static let dateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateStyle = .medium
        f.timeStyle = .short
        return f
    }()
}
