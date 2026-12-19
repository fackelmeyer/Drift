//
//  RemotePath.swift
//  Drift
//
//  Created by Jonas Fackelmeyer on 19.12.26.
//

import Foundation

/// Pure helpers for turning remote names and keys into safe local paths and request values.
/// Remote names are server-controlled input and must never be trusted as file-system paths.
nonisolated enum RemotePath {

    // MARK: - Local File Names

    /// A single, safe local path component for a remote name.
    ///
    /// S3 keys may contain `..` segments and a malicious SFTP server can send any file name,
    /// so `.`/`..`, empty names, path separators and NUL bytes are neutralised. This prevents
    /// downloads from escaping the folder the user picked (the "zip slip" class of bug).
    static func safeLocalComponent(_ name: String) -> String {
        let cleaned = name
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "\0", with: "")
        switch cleaned {
        case "", ".", "..":
            return "_"
        default:
            return cleaned
        }
    }

    /// Appends every `/`-separated segment of `relativePath` to `base` as a safe component.
    static func localURL(for relativePath: String, under base: URL) -> URL {
        relativePath
            .split(separator: "/", omittingEmptySubsequences: true)
            .reduce(base) { url, segment in
                url.appendingPathComponent(safeLocalComponent(String(segment)))
            }
    }

    /// Returns `url` if nothing exists there, otherwise "name 2.ext", "name 3.ext", … like Finder.
    static func uniqueFileURL(for url: URL, fileManager: FileManager = .default) -> URL {
        guard fileManager.fileExists(atPath: url.path) else { return url }
        let directory = url.deletingLastPathComponent()
        let ext = url.pathExtension
        let stem = url.deletingPathExtension().lastPathComponent
        var counter = 2
        while true {
            let name = ext.isEmpty ? "\(stem) \(counter)" : "\(stem) \(counter).\(ext)"
            let candidate = directory.appendingPathComponent(name)
            if !fileManager.fileExists(atPath: candidate.path) { return candidate }
            counter += 1
        }
    }

    // MARK: - Item Names

    /// Whether a user-entered name is usable for a new folder or a rename.
    /// A `/` would silently create nested keys on S3 (or move the item on SFTP), which turns
    /// a folder rename into "copy into itself, then delete the original".
    static func isValidItemName(_ name: String) -> Bool {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return !trimmed.isEmpty
            && trimmed != "."
            && trimmed != ".."
            && !trimmed.contains("/")
            && !trimmed.contains("\0")
    }

    // MARK: - Hierarchy

    /// Whether `candidate` is `ancestor` itself or lies below it. Both are folder paths/prefixes.
    static func isSameOrDescendant(_ candidate: String, of ancestor: String) -> Bool {
        let a = ancestor.hasSuffix("/") ? ancestor : ancestor + "/"
        let c = candidate.hasSuffix("/") ? candidate : candidate + "/"
        return c.hasPrefix(a)
    }

    /// Joins an SFTP directory path and a child name with exactly one separator.
    static func joinSFTP(_ directory: String, _ name: String) -> String {
        directory.hasSuffix("/") ? directory + name : directory + "/" + name
    }

    // MARK: - S3

    /// RFC 3986 unreserved characters plus `/`, which S3 keeps as the key separator.
    private static let s3KeyAllowed: CharacterSet = {
        var set = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        set.insert("/")
        return set
    }()

    /// Percent-encodes an S3 key for use in a URL path or the `x-amz-copy-source` header.
    static func encodeS3Key(_ key: String) -> String {
        key.addingPercentEncoding(withAllowedCharacters: s3KeyAllowed) ?? key
    }

    /// Value for `x-amz-copy-source`. AWS requires it URL-encoded; Soto passes it through as is,
    /// so keys with spaces, `+`, `%` or non-ASCII characters fail without this.
    static func s3CopySource(bucket: String, key: String, versionID: String? = nil) -> String {
        let source = "\(bucket)/\(encodeS3Key(key))"
        guard let versionID else { return source }
        let encodedVersion = versionID.addingPercentEncoding(withAllowedCharacters: s3KeyAllowed) ?? versionID
        return "\(source)?versionId=\(encodedVersion)"
    }

    /// Last path segment of an S3 key or prefix ("a/b/" → "b", "a/b.txt" → "b.txt").
    static func lastSegment(of key: String) -> String {
        let trimmed = key.hasSuffix("/") ? String(key.dropLast()) : key
        return trimmed.split(separator: "/").last.map(String.init) ?? trimmed
    }
}
