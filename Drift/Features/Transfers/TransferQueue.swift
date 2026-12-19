//
//  TransferQueue.swift
//  Drift
//
//  Created by Jonas Fackelmeyer on 20.04.26.
//

import Foundation
import Observation

/// The transfer engine: a bounded queue of uploads and downloads with pause, resume, cancel,
/// automatic retries with exponential backoff, and multi-file groups (optionally zipped).
///
/// State lives on the main actor so SwiftUI can observe it directly; the transfers themselves run
/// off the main actor inside `TransferClient`. Every running transfer is tagged with a run token,
/// so results that arrive after a pause, cancel or restart are recognised as stale and dropped.
@MainActor
@Observable
final class TransferQueue {

    /// Progress updates are coalesced to at most one per interval per transfer; a 32 KiB SFTP
    /// chunk loop would otherwise update the UI tens of thousands of times for a large file.
    static let defaultProgressInterval: Duration = .milliseconds(150)

    private(set) var transfers: [TransferItem] = []
    private(set) var groups: [TransferGroup] = []
    private(set) var maxConcurrent: Int
    var showTransferPanel = false

    @ObservationIgnored private let client: TransferClient
    @ObservationIgnored private let progressInterval: Duration
    @ObservationIgnored private let sleep: @Sendable (Duration) async throws -> Void
    @ObservationIgnored private let now: @Sendable () -> Date

    /// Run token of each transfer that is currently executing.
    @ObservationIgnored private var runTokens: [UUID: UUID] = [:]
    /// Every task this queue spawned and that has not finished yet, keyed by its own token.
    @ObservationIgnored private var tasks: [UUID: Task<Void, Never>] = [:]
    /// Paused runs that may still be unwinding (NIO requests cannot always be interrupted).
    /// A resumed run waits for them, so two runs never write the same temp or remote file.
    @ObservationIgnored private var stoppedRuns: [UUID: Task<Void, Never>] = [:]

    init(
        maxConcurrent: Int = 4,
        client: TransferClient = .live,
        progressInterval: Duration = TransferQueue.defaultProgressInterval,
        sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.maxConcurrent = max(1, maxConcurrent)
        self.client = client
        self.progressInterval = progressInterval
        self.sleep = sleep
        self.now = now
    }

    // MARK: - Derived State

    var activeCount: Int { transfers.count(where: { $0.status == .active }) }
    var hasActiveTransfers: Bool { activeCount > 0 }
    var completedCount: Int { transfers.count(where: { $0.status == .completed }) }
    var queuedCount: Int { transfers.count(where: { $0.status == .queued }) }

    /// Whether "Clear" has anything to remove (completed or permanently failed rows/groups).
    var hasClearableItems: Bool {
        transfers.contains(where: \.isTerminal) || groups.contains(where: \.status.isTerminal)
    }

    /// Transfers that are not part of any group — shown as individual rows.
    var ungroupedTransfers: [TransferItem] {
        transfers.filter { $0.groupID == nil }
    }

    func transfers(in groupID: UUID) -> [TransferItem] {
        transfers.filter { $0.groupID == groupID }
    }

    func transfer(id: UUID) -> TransferItem? {
        transfers.first { $0.id == id }
    }

    func group(id: UUID) -> TransferGroup? {
        groups.first { $0.id == id }
    }

    // MARK: - Queueing

    func queueUpload(
        connectionID: UUID,
        localURL: URL,
        container: String,
        remotePath: String,
        totalBytes: Int64,
        accessRoot: URL? = nil
    ) {
        transfers.append(TransferItem(
            connectionID: connectionID,
            localURL: localURL,
            container: container,
            remotePath: remotePath,
            direction: .upload,
            totalBytes: totalBytes,
            accessRoot: accessRoot
        ))
        showTransferPanel = true
        startNext()
    }

    func queueDownload(connectionID: UUID, container: String, remotePath: String, destination: URL, totalBytes: Int64) {
        transfers.append(TransferItem(
            connectionID: connectionID,
            localURL: destination,
            container: container,
            remotePath: remotePath,
            direction: .download,
            totalBytes: totalBytes
        ))
        showTransferPanel = true
        startNext()
    }

    func queueDownloadBatch(connectionID: UUID, container: String, group: TransferGroup, requests: [DownloadRequest]) {
        groups.append(group)
        transfers.append(contentsOf: requests.map { request in
            TransferItem(
                connectionID: connectionID,
                localURL: request.localURL,
                container: container,
                remotePath: request.remotePath,
                direction: .download,
                totalBytes: request.totalBytes,
                groupID: group.id
            )
        })
        showTransferPanel = true
        if requests.isEmpty {
            // Nothing to transfer (e.g. an empty folder): finish the group right away.
            finishGroupIfDone(group.id)
        } else {
            startNext()
        }
    }

    // MARK: - Scheduling

    /// Fills every free slot with the oldest queued transfer whose backoff has elapsed.
    func startNext() {
        let currentDate = now()
        var freeSlots = maxConcurrent - activeCount
        guard freeSlots > 0 else { return }
        for index in transfers.indices where freeSlots > 0 {
            let item = transfers[index]
            guard item.status == .queued, (item.notBefore ?? .distantPast) <= currentDate else { continue }
            transfers[index].status = .active
            transfers[index].notBefore = nil
            start(transfers[index])
            freeSlots -= 1
        }
    }

    func updateMaxConcurrent(_ value: Int) {
        maxConcurrent = max(1, value)
        startNext()
    }

    func toggleTransferPanel() {
        showTransferPanel.toggle()
    }

    // MARK: - User Actions

    func pause(id: UUID) {
        guard let index = index(of: id), transfers[index].status == .active else { return }
        stopRun(of: id, resumable: true)
        transfers[index].requeue()
        transfers[index].status = .paused
        startNext()
    }

    func resume(id: UUID) {
        guard let index = index(of: id),
              transfers[index].status == .paused || transfers[index].status == .queued else { return }
        transfers[index].requeue()
        startNext()
    }

    func cancel(id: UUID) {
        guard let index = index(of: id) else { return }
        let groupID = transfers[index].groupID
        stopRun(of: id)
        stoppedRuns[id] = nil
        transfers.remove(at: index)
        startNext()
        finishGroupIfDone(groupID)
    }

    func cancelGroup(id: UUID) {
        for member in transfers(in: id) {
            stopRun(of: member.id)
            stoppedRuns[member.id] = nil
        }
        transfers.removeAll { $0.groupID == id }
        if let groupIndex = groupIndex(of: id) {
            groups[groupIndex].status = .failed("Cancelled")
            removeStaging(of: groups[groupIndex])
        }
        startNext()
    }

    func retry(id: UUID) {
        guard let index = index(of: id), transfers[index].status == .failed else { return }
        transfers[index].retryCount = 0
        transfers[index].error = nil
        transfers[index].requeue()
        if let groupID = transfers[index].groupID, let groupIndex = groupIndex(of: groupID) {
            groups[groupIndex].status = .transferring
        }
        startNext()
    }

    func retryGroup(id: UUID) {
        guard let groupIndex = groupIndex(of: id) else { return }
        groups[groupIndex].status = .transferring
        for index in transfers.indices where transfers[index].groupID == id && transfers[index].status == .failed {
            transfers[index].retryCount = 0
            transfers[index].error = nil
            transfers[index].requeue()
        }
        startNext()
    }

    func clearCompleted() {
        // Failed ZIP groups still own a staging folder; remove it with the row.
        // Members of a group that is still running stay: removing a failed one would let the
        // group finish (and zip) as if that file had never been part of it.
        let finishedGroups = groups.filter(\.status.isTerminal)
        let runningGroupIDs = Set(groups.filter { !$0.status.isTerminal }.map(\.id))
        transfers.removeAll { $0.isTerminal && !runningGroupIDs.contains($0.groupID ?? UUID()) }
        groups.removeAll(where: \.status.isTerminal)
        finishedGroups.forEach(removeStaging(of:))
    }

    // MARK: - Running a Transfer

    private func start(_ item: TransferItem) {
        let job = TransferJob(
            id: item.id,
            connectionID: item.connectionID,
            container: item.container,
            remotePath: item.remotePath,
            localURL: item.localURL,
            direction: item.direction,
            accessRoot: item.accessRoot
        )
        let runToken = UUID()
        runTokens[job.id] = runToken
        let client = client
        let previousRun = stoppedRuns.removeValue(forKey: job.id)

        spawn(token: runToken) { queue in
            await previousRun?.value
            guard queue.runTokens[job.id] == runToken else { return }
            // Newest-value buffer + a pause after each update = throttled, always-current progress.
            let (progressStream, progressContinuation) = AsyncStream.makeStream(
                of: Double.self,
                bufferingPolicy: .bufferingNewest(1)
            )
            async let reporting: Void = queue.forwardProgress(progressStream, id: job.id, runToken: runToken)

            let outcome: TransferOutcome
            do {
                try await client.run(job) { progressContinuation.yield($0) }
                outcome = .completed
            } catch {
                outcome = .failed(error)
            }
            progressContinuation.finish()
            await reporting

            // Pause and cancel cancel this task; NIO and Soto do not always throw
            // `CancellationError` for that, so the run token is the source of truth.
            guard queue.runTokens[job.id] == runToken, !Task.isCancelled else { return }
            switch outcome {
            case .completed:
                queue.transferCompleted(id: job.id)
            case .failed(let error):
                // This run was not stopped by the queue (checked above), so even a
                // `CancellationError` is a real failure that must free the slot.
                let message = await client.describeError(error, job.connectionID)
                guard queue.runTokens[job.id] == runToken else { return }
                queue.transferFailed(id: job.id, error: message, retryable: client.isRetryable(error))
            }
        }
    }

    private enum TransferOutcome {
        case completed
        case failed(any Error)
    }

    private func forwardProgress(_ stream: AsyncStream<Double>, id: UUID, runToken: UUID) async {
        for await fraction in stream {
            guard runTokens[id] == runToken, let index = index(of: id), transfers[index].status == .active else {
                continue
            }
            let clamped = fraction.isFinite ? min(1, max(0, fraction)) : 0
            transfers[index].progress = clamped
            transfers[index].bytesTransferred = Int64(clamped * Double(transfers[index].totalBytes))
            if progressInterval > .zero {
                try? await sleep(progressInterval)
            }
        }
    }

    private func transferCompleted(id: UUID) {
        runTokens[id] = nil
        guard let index = index(of: id), transfers[index].status == .active else {
            startNext()
            return
        }
        transfers[index].status = .completed
        transfers[index].progress = 1
        transfers[index].bytesTransferred = transfers[index].totalBytes
        let transfer = transfers[index]
        log(transfer, status: .completed, error: nil)
        startNext()
        finishGroupIfDone(transfer.groupID)
    }

    private func transferFailed(id: UUID, error: String, retryable: Bool) {
        runTokens[id] = nil
        guard let index = index(of: id), transfers[index].status == .active else {
            startNext()
            return
        }
        transfers[index].error = error

        if retryable && transfers[index].canRetry {
            transfers[index].retryCount += 1
            let delay = Duration.seconds(1 << transfers[index].retryCount)
            transfers[index].requeue(notBefore: now().addingTimeInterval(delay.timeInterval))
            let sleep = sleep
            spawn(token: UUID()) { queue in
                try? await sleep(delay)
                guard !Task.isCancelled else { return }
                // The timer is authoritative: `notBefore` only keeps other `startNext` calls from
                // starting early, and a wall clock set back must not strand the transfer.
                if let index = queue.index(of: id), queue.transfers[index].status == .queued {
                    queue.transfers[index].notBefore = nil
                }
                queue.startNext()
            }
            startNext()
            return
        }

        transfers[index].status = .failed
        let transfer = transfers[index]
        log(transfer, status: .failed, error: error)
        startNext()
        finishGroupIfDone(transfer.groupID)
    }

    private func stopRun(of id: UUID, resumable: Bool = false) {
        guard let runToken = runTokens.removeValue(forKey: id), let task = tasks[runToken] else { return }
        task.cancel()
        if resumable {
            stoppedRuns[id] = task
        }
    }

    // MARK: - Groups

    /// Once every member of a group is terminal, either mark it done or start the ZIP step.
    private func finishGroupIfDone(_ groupID: UUID?) {
        guard let groupID,
              let groupIndex = groupIndex(of: groupID),
              groups[groupIndex].status == .transferring else { return }

        let members = transfers(in: groupID)
        guard members.allSatisfy(\.isTerminal) else { return }

        let group = groups[groupIndex]

        if members.isEmpty && group.fileCount > 0 {
            groups[groupIndex].status = .failed("Cancelled")
            removeStaging(of: group)
            return
        }

        let failedCount = members.count(where: { $0.status == .failed })
        if failedCount > 0 {
            groups[groupIndex].status = .failed("\(failedCount) of \(group.fileCount) files failed")
            return
        }

        guard let archive = group.archive else {
            groups[groupIndex].status = .completed
            return
        }

        groups[groupIndex].status = .archiving
        let client = client
        spawn(token: UUID()) { queue in
            let failure: String?
            do {
                try await client.archive(archive)
                failure = nil
            } catch {
                failure = error.localizedDescription
            }
            guard let index = queue.groupIndex(of: groupID), queue.groups[index].status == .archiving else { return }
            queue.groups[index].status = failure.map { .failed($0) } ?? .completed
        }
    }

    private func removeStaging(of group: TransferGroup) {
        guard let archive = group.archive else { return }
        let client = client
        spawn(token: UUID()) { _ in
            await client.removeItem(archive.stagingRoot)
        }
    }

    // MARK: - History

    private func log(_ transfer: TransferItem, status: TransferLogStatus, error: String?) {
        let entry = TransferLogEntry(
            fileName: transfer.localURL.lastPathComponent,
            container: transfer.container,
            remotePath: transfer.remotePath,
            direction: transfer.direction,
            totalBytes: transfer.totalBytes,
            status: status,
            error: error
        )
        let client = client
        spawn(token: UUID()) { _ in
            await client.log(entry)
        }
    }

    // MARK: - Task Bookkeeping

    /// Starts a main-actor task that removes itself from `tasks` when it ends.
    private func spawn(token: UUID, _ operation: @escaping @MainActor (TransferQueue) async -> Void) {
        tasks[token] = Task { [weak self] in
            guard let self else { return }
            await operation(self)
            self.tasks[token] = nil
        }
    }

    /// Waits until every task this queue started has finished. Intended for tests; a pending
    /// backoff sleep keeps this waiting until the sleep returns.
    func waitUntilIdle() async {
        while let task = tasks.values.first {
            await task.value
        }
    }

    private func index(of id: UUID) -> Int? {
        transfers.firstIndex { $0.id == id }
    }

    private func groupIndex(of id: UUID) -> Int? {
        groups.firstIndex { $0.id == id }
    }
}

private extension Duration {
    nonisolated var timeInterval: TimeInterval {
        let (seconds, attoseconds) = components
        return TimeInterval(seconds) + TimeInterval(attoseconds) / 1e18
    }
}
