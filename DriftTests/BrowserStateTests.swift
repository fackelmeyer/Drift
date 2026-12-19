//
//  BrowserStateTests.swift
//  DriftTests
//
//  Created by Jonas Fackelmeyer on 19.12.26.
//

import Foundation
import Testing
@testable import Drift

/// In-memory stand-in for S3 or SFTP that records calls and can hold listings back.
actor FakeRemoteService: RemoteFileService {
    var listings: [String: [RemoteItem]] = [:]
    var recursiveFiles: [String: [RemoteItem]] = [:]
    private(set) var copies: [(String, String, String, String)] = []
    private(set) var deletions: [String] = []
    private(set) var renames: [(String, String)] = []
    private var heldListings: [String: CheckedContinuation<Void, Never>] = [:]
    private var pathsToHold: Set<String> = []

    static func describeError(_ error: Error) -> String { "\(error)" }

    func setListing(_ items: [RemoteItem], for path: String) { listings[path] = items }
    func setRecursiveFiles(_ items: [RemoteItem], for path: String) { recursiveFiles[path] = items }
    func hold(_ path: String) { pathsToHold.insert(path) }
    func release(_ path: String) { heldListings.removeValue(forKey: path)?.resume() }
    func isHolding(_ path: String) -> Bool { heldListings[path] != nil }

    func listContainers() async throws -> [RemoteItem] { listings["<root>"] ?? [] }

    func listItems(container: String, path: String?) async throws -> [RemoteItem] {
        let key = path ?? ""
        if pathsToHold.remove(key) != nil {
            await withCheckedContinuation { heldListings[key] = $0 }
        }
        return listings[key] ?? []
    }

    func listAllFiles(container: String, path: String) async throws -> [RemoteItem] {
        recursiveFiles[path] ?? []
    }

    func upload(localURL: URL, container: String, remotePath: String, progress: (@Sendable (Double) -> Void)?) async throws {}
    func download(container: String, remotePath: String, to localURL: URL, progress: (@Sendable (Double) -> Void)?) async throws {}
    func deleteItem(container: String, path: String, isDirectory: Bool) async throws { deletions.append(path) }
    func createFolder(container: String, path: String) async throws {}
    func renameItem(container: String, oldPath: String, newPath: String, isDirectory: Bool) async throws {
        renames.append((oldPath, newPath))
    }
    func copyItem(sourceContainer: String, sourcePath: String, destinationContainer: String, destinationPath: String, isDirectory: Bool) async throws {
        copies.append((sourceContainer, sourcePath, destinationContainer, destinationPath))
    }
    func shutdown() async throws {}
}

@MainActor
struct BrowserStateTests {
    private func file(_ key: String) -> RemoteItem {
        RemoteItem(id: key, name: RemotePath.lastSegment(of: key), kind: .file, size: 1, lastModified: nil, storageClass: nil, contentType: nil)
    }

    private func folder(_ prefix: String) -> RemoteItem {
        RemoteItem(id: prefix, name: RemotePath.lastSegment(of: prefix), kind: .folder, size: nil, lastModified: nil, storageClass: nil, contentType: nil)
    }

    private func makeState(_ service: FakeRemoteService, bucket: String = "bucket") -> BrowserState {
        let state = BrowserState()
        state.activate(service, id: UUID(), type: .s3, capabilities: .s3)
        state.currentBucket = bucket
        state.pathComponents = [bucket]
        return state
    }

    @Test func `a slow listing cannot overwrite the folder the user moved to`() async throws {
        let service = FakeRemoteService()
        await service.setListing([file("slow/old.txt")], for: "slow/")
        await service.setListing([file("fast/new.txt")], for: "fast/")
        await service.hold("slow/")
        let state = makeState(service)

        let slow = Task { await state.navigateToFolder("slow/") }
        while await !service.isHolding("slow/") { await Task.yield() }
        await state.navigateToFolder("fast/")
        await service.release("slow/")
        await slow.value

        #expect(state.items.map(\.id) == ["fast/new.txt"])
        #expect(state.currentPrefix == "fast/")
        #expect(!state.isLoading)
    }

    @Test func `download plans keep traversal keys inside the destination`() async throws {
        let service = FakeRemoteService()
        await service.setRecursiveFiles([file("docs/../../evil.sh"), file("docs/a/b.txt")], for: "docs/")
        let state = makeState(service)
        let destination = URL(fileURLWithPath: "/tmp/dl", isDirectory: true)

        let plan = try await state.planDownload(of: [folder("docs/"), file("..")], into: destination)

        for request in plan.requests {
            #expect(request.localURL.standardizedFileURL.path.hasPrefix(destination.path + "/"), "\(request.localURL.path)")
        }
        #expect(plan.requests.map(\.localURL.lastPathComponent).contains("b.txt"))
    }

    @Test func `moving items into the folder they came from changes nothing`() async {
        let service = FakeRemoteService()
        let state = makeState(service)
        state.currentPrefix = "photos/"
        state.items = [file("photos/a.jpg")]
        state.selectedItemIDs = ["photos/a.jpg"]

        state.cutItems()
        await state.paste()

        #expect(await service.copies.isEmpty)
        #expect(await service.deletions.isEmpty)
        #expect(state.clipboard == nil)
    }

    @Test func `pasting a folder into itself is refused before anything is deleted`() async {
        let service = FakeRemoteService()
        let state = makeState(service)
        state.items = [folder("photos/")]
        state.selectedItemIDs = ["photos/"]
        state.cutItems()

        state.currentPrefix = "photos/"
        await state.paste()

        #expect(await service.copies.isEmpty)
        #expect(await service.deletions.isEmpty)
        #expect(state.error?.contains("into itself") == true)
    }

    @Test func `copying within one folder creates a Finder style copy name`() async {
        let service = FakeRemoteService()
        let state = makeState(service)
        state.items = [file("a.txt"), file("a copy.txt")]
        state.selectedItemIDs = ["a.txt"]

        state.copyItems()
        await state.paste()

        let copies = await service.copies
        #expect(copies.count == 1)
        #expect(copies.first?.3 == "a copy 2.txt")
    }

    @Test func `pasting across buckets copies from the source bucket`() async {
        let service = FakeRemoteService()
        let state = makeState(service, bucket: "source")
        state.items = [file("a.txt")]
        state.selectedItemIDs = ["a.txt"]
        state.copyItems()

        state.currentBucket = "target"
        await state.paste()

        let copy = await service.copies.first
        #expect(copy?.0 == "source")
        #expect(copy?.2 == "target")
    }

    @Test func `rename rejects slashes and existing names`() async {
        let service = FakeRemoteService()
        let state = makeState(service)
        state.items = [folder("a/"), file("b.txt")]

        state.startRename(state.items[0])
        state.renameText = "x/y"
        await state.executeRename()
        state.startRename(state.items[0])
        state.renameText = "b.txt"
        await state.executeRename()

        #expect(await service.renames.isEmpty)
        #expect(state.error != nil)
    }

    @Test func `renaming an S3 folder keeps the trailing slash`() async {
        let service = FakeRemoteService()
        let state = makeState(service)
        state.items = [folder("a/")]

        state.startRename(state.items[0])
        state.renameText = "b"
        await state.executeRename()

        let renames = await service.renames
        #expect(renames.first?.0 == "a/")
        #expect(renames.first?.1 == "b/")
    }
}
