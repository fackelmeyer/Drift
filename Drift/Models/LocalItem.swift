//
//  LocalItem.swift
//  Drift
//
//  Created by Jonas Fackelmeyer on 20.04.26.
//

import Foundation

struct LocalItem: Identifiable, Hashable, Sendable {
    let id: String
    let name: String
    let url: URL
    let isDirectory: Bool
    let size: Int64?
    let lastModified: Date?

    var displaySize: String {
        guard let size, !isDirectory else { return "—" }
        return FileSize.formatted(bytes: size)
    }

    var displayDate: String {
        guard let lastModified else { return "—" }
        return Self.dateFormatter.string(from: lastModified)
    }

    var iconName: String {
        if isDirectory { return "folder.fill" }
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
