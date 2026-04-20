import Foundation

struct RemoteItem: Identifiable, Hashable, Sendable {
    let id: String
    let name: String
    let kind: Kind
    let size: Int64?
    let lastModified: Date?
    let storageClass: String?
    let contentType: String?

    enum Kind: String, Sendable, Hashable {
        case bucket
        case folder
        case file
    }

    var isDirectory: Bool {
        kind == .folder || kind == .bucket
    }

    var isTextEditable: Bool {
        guard kind == .file else { return false }
        guard let size, size <= 5 * 1024 * 1024 else { return false }
        let ext = (name as NSString).pathExtension.lowercased()
        return ["txt", "md", "json", "xml", "yaml", "yml", "csv", "log",
                "html", "css", "js", "ts", "py", "rb", "go", "rs", "swift",
                "sh", "bash", "zsh", "toml", "ini", "cfg", "conf", "env",
                "sql", "graphql", "proto", "dockerfile"].contains(ext)
    }

    var isPreviewable: Bool {
        let ext = (name as NSString).pathExtension.lowercased()
        return ["jpg", "jpeg", "png", "gif", "webp", "heic", "svg", "bmp", "tiff", "tif",
                "pdf", "txt", "md", "json", "xml", "csv", "log",
                "mp4", "mov", "mp3", "wav"].contains(ext)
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
        let ext = (name as NSString).pathExtension.lowercased()
        switch ext {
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

    private static let dateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateStyle = .medium
        f.timeStyle = .short
        return f
    }()
}
