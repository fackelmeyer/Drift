//
//  TransferQueueTests.swift
//  DriftTests
//
//  Created by Jonas Fackelmeyer on 19.12.26.
//

import Foundation
import Synchronization
import Testing
@testable import Drift

// MARK: - Helpers

/// Thread-safe box for values written from transfer closures.
final class Locked<Value: Sendable>: Sendable {
    private let mutex: Mutex<Value>

    init(_ value: Value) {
        mutex = Mutex(value)
    }

    var value: Value {
        mutex.withLock { $0 }
    }

    func mutate(_ body: (inout Value) -> Void) {
        mutex.withLock { body(&$0) }
    }
}

/// A one-shot latch: `wait()` suspends until `open()` was called.
actor Gate {
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        guard !isOpen else { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func open() {
        isOpen = true
        waiters.forEach { $0.resume() }
        waiters = []
    }
}

@MainActor
func eventually(
    _ condition: () -> Bool,
    sourceLocation: SourceLocation = #_sourceLocation
) async {
    for _ in 0..<1_000 {
        if condition() { return }
        try? await Task.sleep(for: .milliseconds(2))
    }
    Issue.record("Condition was not met in time", sourceLocation: sourceLocation)
}

private struct Failure: Error {}

// MARK: - Tests

@MainActor
struct TransferQueueTests {
    private let connectionID = UUID()
    private let fileURL = URL(fileURLWithPath: "/tmp/file.bin")

    private func makeClient(
        run: @escaping @concurrent @Sendable (TransferJob, @escaping @Sendable (Double) -> Void) async throws -> Void,
        isRetryable: @escaping @Sendable (Error) -> Bool = { _ in false },
        archive: @escaping @concurrent @Sendable (ArchiveTarget) async throws -> Void = { _ in },
        removeItem: @escaping @concurrent @Sendable (URL) async -> Void = { _ in },
        log: @escaping @Sendable (TransferLogEntry) async -> Void = { _ in }
    ) -> TransferClient {
        TransferClient(
            run: run,
            describeError: { error, _ in String(describing: error) },
            isRetryable: isRetryable,
            archive: archive,
            removeItem: removeItem,
            log: log
        )
    }

    private func makeQueue(
        maxConcurrent: Int = 4,
        client: TransferClient,
        sleep: @escaping @Sendable (Duration) async throws -> Void = { _ in },
        now: @escaping @Sendable () -> Date = { Date(timeIntervalSince1970: 0) }
    ) -> TransferQueue {
        TransferQueue(maxConcurrent: maxConcurrent, client: client, progressInterval: .zero, sleep: sleep, now: now)
    }

    private func upload(_ queue: TransferQueue, _ remotePath: String = "file.bin", bytes: Int64 = 100) {
        queue.queueUpload(connectionID: connectionID, localURL: fileURL, container: "bucket", remotePath: remotePath, totalBytes: bytes)
    }

    private func archiveGroup(fileCount: Int) -> (TransferGroup, ArchiveTarget) {
        let target = ArchiveTarget(
            stagingRoot: URL(fileURLWithPath: "/tmp/stage"),
            stagingDirectory: URL(fileURLWithPath: "/tmp/stage/x"),
            destination: URL(fileURLWithPath: "/tmp/x.zip")
        )
        let group = TransferGroup(name: "x.zip", fileCount: fileCount, totalBytes: Int64(fileCount), destination: target.destination, archive: target)
        return (group, target)
    }

    // MARK: Completion

    @Test func `a successful transfer completes with full progress and is logged`() async {
        let logged = Locked<[TransferLogEntry]>([])
        let queue = makeQueue(client: makeClient(
            run: { _, progress in progress(0.5) },
            log: { entry in logged.mutate { $0.append(entry) } }
        ))

        upload(queue)
        await queue.waitUntilIdle()

        let transfer = queue.transfers.first
        #expect(transfer?.status == .completed)
        #expect(transfer?.progress == 1)
        #expect(transfer?.bytesTransferred == 100)
        #expect(logged.value.map(\.status) == [.completed])
    }

    @Test func `progress is clamped and converted to bytes while running`() async {
        let gate = Gate()
        let queue = makeQueue(client: makeClient(run: { _, progress in
            progress(0.25)
            await gate.wait()
            progress(7)
            await gate.wait()
        }))

        upload(queue, bytes: 200)
        await eventually { queue.transfers.first?.bytesTransferred == 50 }
        await gate.open()
        await queue.waitUntilIdle()
        #expect(queue.transfers.first?.status == .completed)
        #expect(queue.transfers.first?.progress == 1)
    }

    // MARK: Scheduling

    @Test func `start next never exceeds the concurrency limit`() async {
        let queue = makeQueue(maxConcurrent: 2, client: makeClient(run: { _, _ in
            try await Task.sleep(for: .seconds(3_600))
        }))

        for index in 0..<5 { upload(queue, "f\(index)") }

        #expect(queue.activeCount == 2)
        #expect(queue.queuedCount == 3)

        for transfer in queue.transfers { queue.cancel(id: transfer.id) }
        await queue.waitUntilIdle()
        #expect(queue.transfers.isEmpty)
    }

    @Test func `raising the limit starts waiting transfers`() async {
        let queue = makeQueue(maxConcurrent: 1, client: makeClient(run: { _, _ in
            try await Task.sleep(for: .seconds(3_600))
        }))
        for index in 0..<3 { upload(queue, "f\(index)") }
        #expect(queue.activeCount == 1)

        queue.updateMaxConcurrent(3)
        #expect(queue.activeCount == 3)

        for transfer in queue.transfers { queue.cancel(id: transfer.id) }
        await queue.waitUntilIdle()
    }

    // MARK: Pause & Stale Results

    @Test func `late results of a paused transfer do not resurrect it`() async {
        let gate = Gate()
        let queue = makeQueue(client: makeClient(run: { _, progress in
            // Ignores cancellation on purpose, like a network call that finishes anyway.
            await gate.wait()
            progress(0.7)
        }))

        upload(queue)
        let id = queue.transfers[0].id
        queue.pause(id: id)
        await gate.open()
        await queue.waitUntilIdle()

        #expect(queue.transfer(id: id)?.status == .paused)
        #expect(queue.transfer(id: id)?.progress == 0)
    }

    @Test func `a late result of an old run cannot finish a resumed transfer`() async {
        let firstRunGate = Gate()
        let attempts = Locked(0)
        let queue = makeQueue(client: makeClient(run: { _, _ in
            attempts.mutate { $0 += 1 }
            if attempts.value == 1 {
                await firstRunGate.wait()   // finishes "successfully" after being cancelled
            } else {
                try await Task.sleep(for: .seconds(3_600))
            }
        }))

        upload(queue)
        let id = queue.transfers[0].id
        await eventually { attempts.value == 1 }
        queue.pause(id: id)
        queue.resume(id: id)

        // The old run finishes "successfully" after being stopped; the queue must ignore that
        // and only then start the new run.
        await firstRunGate.open()
        await eventually { attempts.value == 2 }
        #expect(queue.transfer(id: id)?.status == .active)

        queue.cancel(id: id)
        await queue.waitUntilIdle()
    }

    // MARK: Errors & Retries

    @Test func `non retryable errors fail immediately and are logged`() async {
        let logged = Locked<[TransferLogEntry]>([])
        let queue = makeQueue(client: makeClient(
            run: { _, _ in throw Failure() },
            isRetryable: { _ in false },
            log: { entry in logged.mutate { $0.append(entry) } }
        ))

        upload(queue)
        await queue.waitUntilIdle()

        #expect(queue.transfers.first?.status == .failed)
        #expect(queue.transfers.first?.retryCount == 0)
        #expect(logged.value.map(\.status) == [.failed])
    }

    @Test func `retries wait for the backoff before starting again`() async {
        let now = Locked(Date(timeIntervalSince1970: 0))
        let backoffGate = Gate()
        let sleeps = Locked<[Duration]>([])
        let attempts = Locked(0)
        let queue = makeQueue(
            client: makeClient(
                run: { _, _ in
                    attempts.mutate { $0 += 1 }
                    if attempts.value == 1 { throw Failure() }
                },
                isRetryable: { _ in true }
            ),
            sleep: { duration in
                sleeps.mutate { $0.append(duration) }
                await backoffGate.wait()
            },
            now: { now.value }
        )

        upload(queue)
        let id = queue.transfers[0].id
        await eventually { queue.transfer(id: id)?.retryCount == 1 }
        #expect(queue.transfer(id: id)?.status == .queued)
        await eventually { sleeps.value == [.seconds(2)] }

        // Another slot opening must not bypass the backoff.
        queue.startNext()
        #expect(queue.transfer(id: id)?.status == .queued)

        now.mutate { $0 = Date(timeIntervalSince1970: 2) }
        await backoffGate.open()
        await queue.waitUntilIdle()
        #expect(queue.transfer(id: id)?.status == .completed)
        #expect(attempts.value == 2)
    }

    @Test func `manual retry resets the retry budget`() async {
        let attempts = Locked(0)
        let queue = makeQueue(client: makeClient(run: { _, _ in
            attempts.mutate { $0 += 1 }
            if attempts.value == 1 { throw Failure() }
        }))

        upload(queue)
        await queue.waitUntilIdle()
        let id = queue.transfers[0].id
        #expect(queue.transfer(id: id)?.status == .failed)

        queue.retry(id: id)
        await queue.waitUntilIdle()
        #expect(queue.transfer(id: id)?.status == .completed)
        #expect(queue.transfer(id: id)?.error == nil)
    }

    // MARK: Groups

    @Test func `zip groups archive once every member finished`() async {
        let archived = Locked<[ArchiveTarget]>([])
        let (group, target) = archiveGroup(fileCount: 2)
        let queue = makeQueue(client: makeClient(
            run: { _, _ in },
            archive: { archive in archived.mutate { $0.append(archive) } }
        ))

        queue.queueDownloadBatch(connectionID: connectionID, container: "b", group: group, requests: [
            DownloadRequest(remotePath: "a", localURL: URL(fileURLWithPath: "/tmp/stage/x/a"), totalBytes: 1),
            DownloadRequest(remotePath: "b", localURL: URL(fileURLWithPath: "/tmp/stage/x/b"), totalBytes: 1),
        ])
        await queue.waitUntilIdle()

        #expect(queue.group(id: group.id)?.status == .completed)
        #expect(archived.value == [target])
    }

    @Test func `a failed member fails the group without archiving`() async {
        let archived = Locked(0)
        let (group, _) = archiveGroup(fileCount: 2)
        let queue = makeQueue(client: makeClient(
            run: { job, _ in if job.remotePath == "b" { throw Failure() } },
            archive: { _ in archived.mutate { $0 += 1 } }
        ))

        queue.queueDownloadBatch(connectionID: connectionID, container: "b", group: group, requests: [
            DownloadRequest(remotePath: "a", localURL: URL(fileURLWithPath: "/tmp/stage/x/a"), totalBytes: 1),
            DownloadRequest(remotePath: "b", localURL: URL(fileURLWithPath: "/tmp/stage/x/b"), totalBytes: 1),
        ])
        await queue.waitUntilIdle()

        #expect(queue.group(id: group.id)?.status == .failed("1 of 2 files failed"))
        #expect(archived.value == 0)
    }

    @Test func `cancelling a zip group stops its members and removes the staging folder`() async {
        let removed = Locked<[URL]>([])
        let (group, target) = archiveGroup(fileCount: 1)
        let queue = makeQueue(client: makeClient(
            run: { _, _ in try await Task.sleep(for: .seconds(3_600)) },
            removeItem: { url in removed.mutate { $0.append(url) } }
        ))

        queue.queueDownloadBatch(connectionID: connectionID, container: "b", group: group, requests: [
            DownloadRequest(remotePath: "a", localURL: URL(fileURLWithPath: "/tmp/stage/x/a"), totalBytes: 1),
        ])
        queue.cancelGroup(id: group.id)
        await queue.waitUntilIdle()

        #expect(queue.transfers.isEmpty)
        #expect(queue.group(id: group.id)?.status == .failed("Cancelled"))
        #expect(removed.value == [target.stagingRoot])
    }

    @Test func `an empty batch completes immediately`() async {
        let group = TransferGroup(name: "empty", fileCount: 0, totalBytes: 0, destination: fileURL, archive: nil)
        let queue = makeQueue(client: makeClient(run: { _, _ in }))
        queue.queueDownloadBatch(connectionID: connectionID, container: "b", group: group, requests: [])
        #expect(queue.group(id: group.id)?.status == .completed)
    }

    // MARK: Review Findings

    @Test func `clearing finished rows never drops failed members of a group that is still running`() async {
        let archived = Locked(0)
        let gate = Gate()
        let (group, _) = archiveGroup(fileCount: 2)
        let queue = makeQueue(client: makeClient(
            run: { job, _ in
                if job.remotePath == "a" { throw Failure() }
                await gate.wait()
            },
            archive: { _ in archived.mutate { $0 += 1 } }
        ))
        queue.queueDownloadBatch(connectionID: connectionID, container: "b", group: group, requests: [
            DownloadRequest(remotePath: "a", localURL: URL(fileURLWithPath: "/tmp/stage/x/a"), totalBytes: 1),
            DownloadRequest(remotePath: "b", localURL: URL(fileURLWithPath: "/tmp/stage/x/b"), totalBytes: 1),
        ])
        await eventually { queue.transfers.first { $0.remotePath == "a" }?.status == .failed }

        queue.clearCompleted()
        await gate.open()
        await queue.waitUntilIdle()

        #expect(archived.value == 0)
        #expect(queue.group(id: group.id)?.status == .failed("1 of 2 files failed"))
    }

    @Test func `a client that throws CancellationError on its own does not block the slot`() async {
        let attempts = Locked(0)
        let queue = makeQueue(maxConcurrent: 1, client: makeClient(
            run: { job, _ in
                attempts.mutate { $0 += 1 }
                if job.remotePath == "first" { throw CancellationError() }
            }
        ))
        upload(queue, "first")
        upload(queue, "second")
        await queue.waitUntilIdle()

        #expect(queue.transfers.first { $0.remotePath == "first" }?.status == .failed)
        #expect(queue.transfers.first { $0.remotePath == "second" }?.status == .completed)
    }

    @Test func `a retry still starts when the wall clock jumped backwards during the backoff`() async {
        let now = Locked(Date(timeIntervalSince1970: 1_000))
        let attempts = Locked(0)
        let queue = makeQueue(
            client: makeClient(
                run: { _, _ in
                    attempts.mutate { $0 += 1 }
                    if attempts.value == 1 { throw Failure() }
                },
                isRetryable: { _ in true }
            ),
            sleep: { _ in now.mutate { $0 = Date(timeIntervalSince1970: 0) } },   // clock set back
            now: { now.value }
        )

        upload(queue)
        await queue.waitUntilIdle()
        #expect(queue.transfers.first?.status == .completed)
        #expect(attempts.value == 2)
    }

    @Test func `a resumed transfer starts only after the paused run has fully stopped`() async {
        let firstRunGate = Gate()
        let running = Locked(0)
        let maxOverlap = Locked(0)
        let attempts = Locked(0)
        let queue = makeQueue(client: makeClient(run: { _, _ in
            attempts.mutate { $0 += 1 }
            running.mutate { $0 += 1 }
            maxOverlap.mutate { $0 = max($0, running.value) }
            if attempts.value == 1 { await firstRunGate.wait() }   // ignores cancellation
            running.mutate { $0 -= 1 }
        }))

        upload(queue)
        let id = queue.transfers[0].id
        await eventually { attempts.value == 1 }
        queue.pause(id: id)
        queue.resume(id: id)
        try? await Task.sleep(for: .milliseconds(30))
        #expect(attempts.value == 1)          // the new run waits for the old one

        await firstRunGate.open()
        await queue.waitUntilIdle()
        #expect(attempts.value == 2)
        #expect(maxOverlap.value == 1)
        #expect(queue.transfer(id: id)?.status == .completed)
    }

    // MARK: Clearing

    @Test func `clearing finished rows keeps running ones`() async {
        let queue = makeQueue(client: makeClient(run: { job, _ in
            switch job.remotePath {
            case "bad": throw Failure()
            case "slow": try await Task.sleep(for: .seconds(3_600))
            default: break
            }
        }))
        upload(queue, "ok")
        upload(queue, "bad")
        upload(queue, "slow")
        await eventually { queue.transfers.filter(\.isTerminal).count == 2 }

        #expect(queue.hasClearableItems)
        queue.clearCompleted()
        #expect(queue.transfers.map(\.remotePath) == ["slow"])

        queue.cancel(id: queue.transfers[0].id)
        await queue.waitUntilIdle()
    }
}
