//
//  DriftTests.swift
//  DriftTests
//
//  Created by Jonas Fackelmeyer on 20.04.26.
//

import Foundation
import Testing
@testable import Drift

// MARK: - RemotePath

struct RemotePathTests {
    @Test(arguments: [
        ("report.pdf", "report.pdf"),
        ("..", "_"),
        (".", "_"),
        ("", "_"),
        ("a/b", "a_b"),
        ("nul\0byte", "nulbyte"),
    ])
    func `safe local component neutralises dangerous names`(input: String, expected: String) {
        #expect(RemotePath.safeLocalComponent(input) == expected)
    }

    @Test func `relative remote paths cannot escape the destination`() {
        let base = URL(fileURLWithPath: "/tmp/downloads", isDirectory: true)
        let url = RemotePath.localURL(for: "../../etc/passwd", under: base)
        #expect(url.standardizedFileURL.path.hasPrefix(base.path + "/"))
        #expect(url.lastPathComponent == "passwd")
    }

    @Test(arguments: ["new folder", "Ünïcødé", "file.txt"])
    func `valid item names`(name: String) {
        #expect(RemotePath.isValidItemName(name))
    }

    @Test(arguments: ["", "   ", ".", "..", "a/b", "/"])
    func `invalid item names`(name: String) {
        #expect(!RemotePath.isValidItemName(name))
    }

    @Test func `descendant detection respects segment boundaries`() {
        #expect(RemotePath.isSameOrDescendant("photos/2024/", of: "photos/"))
        #expect(RemotePath.isSameOrDescendant("photos/", of: "photos"))
        #expect(!RemotePath.isSameOrDescendant("photos-old/", of: "photos/"))
    }

    @Test func `copy source is percent encoded but keeps slashes`() {
        #expect(RemotePath.s3CopySource(bucket: "b", key: "a dir/ä+b%.txt") == "b/a%20dir/%C3%A4%2Bb%25.txt")
        #expect(RemotePath.s3CopySource(bucket: "b", key: "k", versionID: "v+1") == "b/k?versionId=v%2B1")
    }

    @Test func `last segment of keys and prefixes`() {
        #expect(RemotePath.lastSegment(of: "a/b/") == "b")
        #expect(RemotePath.lastSegment(of: "a/b.txt") == "b.txt")
        #expect(RemotePath.lastSegment(of: "root") == "root")
    }

    @Test func `unique file url appends a counter like Finder`() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let original = directory.appendingPathComponent("photo.jpg")
        #expect(RemotePath.uniqueFileURL(for: original) == original)
        FileManager.default.createFile(atPath: original.path, contents: Data())
        #expect(RemotePath.uniqueFileURL(for: original).lastPathComponent == "photo 2.jpg")
    }
}

// MARK: - S3 URLs

@MainActor
struct S3ObjectURLTests {
    @Test func `custom endpoints use path style with an encoded key`() throws {
        let connection = S3Connection(endpoint: "https://minio.local:9000", region: "us-east-1")
        let url = try #require(S3Service.objectURL(connection: connection, bucket: "media", key: "a b/c#d.txt"))
        #expect(url.absoluteString == "https://minio.local:9000/media/a%20b/c%23d.txt")
    }

    @Test func `aws uses virtual hosted style`() throws {
        let connection = S3Connection(region: "eu-central-1")
        let url = try #require(S3Service.objectURL(connection: connection, bucket: "media", key: "x.png"))
        #expect(url.absoluteString == "https://media.s3.eu-central-1.amazonaws.com/x.png")
    }

    @Test func `buckets with dots fall back to path style for valid TLS`() throws {
        let connection = S3Connection(region: "us-east-1")
        let url = try #require(S3Service.objectURL(connection: connection, bucket: "my.bucket", key: "x"))
        #expect(url.absoluteString == "https://s3.us-east-1.amazonaws.com/my.bucket/x")
    }

    @Test func `endpoints without scheme are rejected`() {
        let connection = S3Connection(endpoint: "minio.local:9000")
        #expect(S3Service.objectURL(connection: connection, bucket: "b", key: "k") == nil)
    }
}

// MARK: - Known Hosts

struct KnownHostsTests {
    private let keyA = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIAEslO1eC0uzPnwWX+IWmgicHAAHgluWaGRIgJGomUZk"
    private let keyB = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIE+WoOVS3F+8hozvQct2zI4L0e4Ue4xUNsvszZfAYw7N"

    @Test func `fingerprint matches ssh-keygen output`() {
        // `ssh-keygen -lf key.pub -E sha256` for keyA
        #expect(KnownHostsStore.fingerprint(ofOpenSSHKey: keyA) == "SHA256:1OOVsZv9epVdalHeI01Jp/zjT1yAcMFUQw3DP6eRu7o")
    }

    @Test func `first use is trusted, same key matches, changed key is rejected`() {
        let store = KnownHostsStore(fileURL: nil)
        let validator = TrustOnFirstUseValidator(host: "Example.com", port: 22, store: store)

        guard case .trustedNewHost = validator.evaluate(presentedKey: keyA) else {
            Issue.record("Expected first use to be trusted")
            return
        }
        #expect(validator.evaluate(presentedKey: keyA) == .matched)
        #expect(validator.evaluate(presentedKey: keyB) == .mismatch(
            expected: KnownHostsStore.fingerprint(ofOpenSSHKey: keyA),
            presented: KnownHostsStore.fingerprint(ofOpenSSHKey: keyB)
        ))
        // Host names are case-insensitive, ports are not.
        #expect(store.trustedKey(host: "example.com", port: 22) == keyA)
        #expect(store.trustedKey(host: "example.com", port: 2222) == nil)
    }

    @Test func `forgetting a host trusts the next key`() {
        let store = KnownHostsStore(fileURL: nil)
        store.trust(keyA, host: "h", port: 22)
        store.forget(host: "h", port: 22)
        let validator = TrustOnFirstUseValidator(host: "h", port: 22, store: store)
        guard case .trustedNewHost = validator.evaluate(presentedKey: keyB) else {
            Issue.record("Expected the new key to be trusted after forgetting")
            return
        }
    }

    @Test func `entries persist across instances`() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: file) }
        KnownHostsStore(fileURL: file).trust(keyA, host: "h", port: 22)
        #expect(KnownHostsStore(fileURL: file).trustedKey(host: "h", port: 22) == keyA)
    }
}

// MARK: - Retry Classification

struct TransferErrorClassifierTests {
    @Test func `local file errors and missing connections are not retried`() {
        #expect(!TransferErrorClassifier.isRetryable(CocoaError(.fileNoSuchFile)))
        #expect(!TransferErrorClassifier.isRetryable(TransferError.noConnection))
        #expect(!TransferErrorClassifier.isRetryable(SFTPServiceError.invalidKey("x")))
    }

    @Test func `unknown and connection errors are retried`() {
        #expect(TransferErrorClassifier.isRetryable(URLError(.networkConnectionLost)))
        #expect(TransferErrorClassifier.isRetryable(SFTPServiceError.notConnected))
    }
}

// MARK: - Uploads

@MainActor
struct UploadExpansionTests {

    @Test func `unreadable subfolders are reported instead of silently skipped`() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("drift-scan-\(UUID().uuidString)")
        let locked = root.appendingPathComponent("locked")
        try FileManager.default.createDirectory(at: locked, withIntermediateDirectories: true)
        try Data("a".utf8).write(to: root.appendingPathComponent("a.txt"))
        try Data("b".utf8).write(to: locked.appendingPathComponent("b.txt"))
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: locked.path)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: locked.path)
            try? FileManager.default.removeItem(at: root)
        }

        let scan = BrowserState.scanUploads(at: root)
        #expect(scan.files.map(\.relativePath) == ["\(root.lastPathComponent)/a.txt"])
        #expect(scan.unreadable.map(\.lastPathComponent) == ["locked"])
    }
    @Test func `folders expand recursively with relative paths and skip DS_Store`() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
            .appendingPathComponent("Project", isDirectory: true)
        let nested = root.appendingPathComponent("src/lib", isDirectory: true)
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root.deletingLastPathComponent()) }
        FileManager.default.createFile(atPath: root.appendingPathComponent("README.md").path, contents: Data("hi".utf8))
        FileManager.default.createFile(atPath: nested.appendingPathComponent("a.swift").path, contents: Data())
        FileManager.default.createFile(atPath: root.appendingPathComponent(".DS_Store").path, contents: Data())

        let files = BrowserState.uploadableFiles(at: root)
        #expect(Set(files.map(\.relativePath)) == ["Project/README.md", "Project/src/lib/a.swift"])
        #expect(files.first { $0.relativePath == "Project/README.md" }?.size == 2)
    }

    @Test func `a single file uploads under its own name`() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).txt")
        FileManager.default.createFile(atPath: file.path, contents: Data("abc".utf8))
        defer { try? FileManager.default.removeItem(at: file) }
        #expect(BrowserState.uploadableFiles(at: file) == [
            .init(url: file, relativePath: file.lastPathComponent, size: 3),
        ])
    }
}

// MARK: - RemoteItem

@MainActor
struct RemoteItemTests {
    private func file(_ name: String, size: Int64 = 10) -> RemoteItem {
        RemoteItem(id: name, name: name, kind: .file, size: size, lastModified: nil, storageClass: nil, contentType: nil)
    }

    @Test func `dot files and extension-less text files are editable`() {
        #expect(file(".env").isTextEditable)
        #expect(file(".env.production").isTextEditable)
        #expect(file("Dockerfile").isTextEditable)
        #expect(!file("photo.jpg").isTextEditable)
        #expect(!file("huge.txt", size: 6 * 1024 * 1024).isTextEditable)
    }

    @Test func `only decodable images get thumbnails`() {
        #expect(file("a.PNG").isImage)
        #expect(!file("movie.mp4").isImage)
        #expect(!file("doc.pdf").isImage)
    }
}
