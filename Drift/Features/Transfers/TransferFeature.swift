//
//  TransferFeature.swift
//  Drift
//
//  Created by Jonas Fackelmeyer on 20.04.26.
//

import Foundation
import ComposableArchitecture

nonisolated struct TransferFeature: Reducer, Sendable {

    @ObservableState
    struct State: Equatable, Sendable {
        var transfers: IdentifiedArrayOf<TransferItem> = []
        var groups: IdentifiedArrayOf<TransferGroup> = []
        var maxConcurrent: Int = 4
        var showTransferPanel: Bool = false

        var activeCount: Int {
            transfers.filter { $0.status == .active }.count
        }

        var hasActiveTransfers: Bool {
            activeCount > 0
        }

        var completedCount: Int {
            transfers.filter { $0.status == .completed }.count
        }

        var queuedCount: Int {
            transfers.filter { $0.status == .queued }.count
        }

        /// Transfers that are not part of any group — shown as individual rows.
        var ungroupedTransfers: [TransferItem] {
            transfers.filter { $0.groupID == nil }
        }

        func transfers(in groupID: UUID) -> [TransferItem] {
            transfers.filter { $0.groupID == groupID }
        }
    }

    enum Action: Sendable {
        case queueUpload(connectionID: UUID, localURL: URL, container: String, remotePath: String, totalBytes: Int64)
        case queueDownload(connectionID: UUID, container: String, remotePath: String, destination: URL, totalBytes: Int64)
        case queueDownloadBatch(connectionID: UUID, container: String, group: TransferGroup, requests: [DownloadRequest])
        case startNext
        case pause(id: UUID)
        case resume(id: UUID)
        case cancel(id: UUID)
        case cancelGroup(id: UUID)
        case retry(id: UUID)
        case retryGroup(id: UUID)
        case clearCompleted
        case toggleTransferPanel
        case updateMaxConcurrent(Int)
        case transferProgressUpdated(id: UUID, progress: Double, bytesTransferred: Int64)
        case transferCompleted(id: UUID)
        case transferFailed(id: UUID, error: String)
        case transferStarted(id: UUID)
        case groupArchiveFinished(id: UUID, error: String?)
    }

    nonisolated func reduce(into state: inout State, action: Action) -> Effect<Action> {
        switch action {
        case let .queueUpload(connectionID, localURL, container, remotePath, totalBytes):
            let item = TransferItem(
                connectionID: connectionID,
                localURL: localURL,
                container: container,
                remotePath: remotePath,
                direction: .upload,
                totalBytes: totalBytes
            )
            state.transfers.append(item)
            state.showTransferPanel = true
            return .send(.startNext)

        case let .queueDownload(connectionID, container, remotePath, destination, totalBytes):
            let item = TransferItem(
                connectionID: connectionID,
                localURL: destination,
                container: container,
                remotePath: remotePath,
                direction: .download,
                totalBytes: totalBytes
            )
            state.transfers.append(item)
            state.showTransferPanel = true
            return .send(.startNext)

        case let .queueDownloadBatch(connectionID, container, group, requests):
            state.groups.append(group)
            for request in requests {
                state.transfers.append(TransferItem(
                    connectionID: connectionID,
                    localURL: request.localURL,
                    container: container,
                    remotePath: request.remotePath,
                    direction: .download,
                    totalBytes: request.totalBytes,
                    groupID: group.id
                ))
            }
            state.showTransferPanel = true
            if requests.isEmpty {
                // Nothing to transfer (e.g. empty folder) — finish the group right away.
                return finishGroupIfDone(&state, groupID: group.id)
            }
            return .send(.startNext)

        case .startNext:
            // Fill every free slot, not just one — batches of hundreds of files rely on this.
            var started: [UUID] = []
            while state.activeCount < state.maxConcurrent,
                  let nextIndex = state.transfers.firstIndex(where: { $0.status == .queued }) {
                state.transfers[nextIndex].status = .active
                started.append(state.transfers[nextIndex].id)
            }
            guard !started.isEmpty else { return .none }
            return .merge(started.map { .send(.transferStarted(id: $0)) })

        case let .pause(id):
            if let index = state.transfers.index(id: id) {
                state.transfers[index].status = .paused
                state.transfers[index].progress = 0
                state.transfers[index].bytesTransferred = 0
            }
            return .cancel(id: id)

        case let .resume(id):
            if let index = state.transfers.index(id: id) {
                state.transfers[index].status = .queued
            }
            return .send(.startNext)

        case let .cancel(id):
            let groupID = state.transfers[id: id]?.groupID
            state.transfers.remove(id: id)
            return .merge(
                .cancel(id: id),
                .send(.startNext),
                finishGroupIfDone(&state, groupID: groupID)
            )

        case let .cancelGroup(id):
            let members = state.transfers(in: id)
            state.transfers.removeAll { $0.groupID == id }
            if let index = state.groups.index(id: id) {
                state.groups[index].status = .failed("Cancelled")
            }
            return .merge(
                .merge(members.map { .cancel(id: $0.id) }),
                cleanupStaging(for: state.groups[id: id]),
                .send(.startNext)
            )

        case let .retry(id):
            if let index = state.transfers.index(id: id) {
                state.transfers[index].retryCount = 0
                state.transfers[index].status = .queued
                state.transfers[index].error = nil
                state.transfers[index].progress = 0
                state.transfers[index].bytesTransferred = 0
            }
            return .send(.startNext)

        case let .retryGroup(id):
            guard let groupIndex = state.groups.index(id: id) else { return .none }
            state.groups[groupIndex].status = .transferring
            for index in state.transfers.indices where state.transfers[index].groupID == id && state.transfers[index].status == .failed {
                state.transfers[index].retryCount = 0
                state.transfers[index].status = .queued
                state.transfers[index].error = nil
                state.transfers[index].progress = 0
                state.transfers[index].bytesTransferred = 0
            }
            return .send(.startNext)

        case .clearCompleted:
            state.transfers.removeAll { $0.isTerminal }
            state.groups.removeAll { $0.status.isTerminal }
            return .none

        case .toggleTransferPanel:
            state.showTransferPanel.toggle()
            return .none

        case let .updateMaxConcurrent(value):
            state.maxConcurrent = value
            return .send(.startNext)

        case let .transferProgressUpdated(id, progress, bytesTransferred):
            if let index = state.transfers.index(id: id) {
                state.transfers[index].progress = progress
                state.transfers[index].bytesTransferred = bytesTransferred
            }
            return .none

        case let .transferCompleted(id):
            guard let index = state.transfers.index(id: id) else { return .send(.startNext) }
            let transfer = state.transfers[index]
            state.transfers[index].status = .completed
            state.transfers[index].progress = 1.0
            let entry = TransferLogEntry(
                fileName: transfer.localURL.lastPathComponent,
                container: transfer.container,
                remotePath: transfer.remotePath,
                direction: transfer.direction,
                totalBytes: transfer.totalBytes,
                status: .completed
            )
            return .merge(
                .send(.startNext),
                .run { _ in await TransferLogStore.shared.append(entry) },
                finishGroupIfDone(&state, groupID: transfer.groupID)
            )

        case let .transferFailed(id, error):
            guard let index = state.transfers.index(id: id) else { return .send(.startNext) }
            state.transfers[index].error = error

            // Auto-retry with exponential backoff
            if state.transfers[index].canRetry {
                state.transfers[index].retryCount += 1
                state.transfers[index].status = .queued
                state.transfers[index].progress = 0
                state.transfers[index].bytesTransferred = 0
                let delay = pow(2.0, Double(state.transfers[index].retryCount))
                return .run { send in
                    try await Task.sleep(for: .seconds(delay))
                    await send(.startNext)
                }
            }

            // Permanently failed — log it
            let transfer = state.transfers[index]
            state.transfers[index].status = .failed
            let entry = TransferLogEntry(
                fileName: transfer.localURL.lastPathComponent,
                container: transfer.container,
                remotePath: transfer.remotePath,
                direction: transfer.direction,
                totalBytes: transfer.totalBytes,
                status: .failed,
                error: error
            )
            return .merge(
                .send(.startNext),
                .run { _ in await TransferLogStore.shared.append(entry) },
                finishGroupIfDone(&state, groupID: transfer.groupID)
            )

        case let .groupArchiveFinished(id, error):
            guard let index = state.groups.index(id: id) else { return .none }
            if let error {
                state.groups[index].status = .failed(error)
            } else {
                state.groups[index].status = .completed
            }
            return .none

        case let .transferStarted(id):
            guard let transfer = state.transfers[id: id] else { return .none }
            let connectionID = transfer.connectionID
            let container = transfer.container
            let remotePath = transfer.remotePath
            let localURL = transfer.localURL
            let direction = transfer.direction
            let transferID = transfer.id
            let totalBytes = transfer.totalBytes

            return .run { send in
                guard let service = await ServiceRegistry.shared.service(for: connectionID) else {
                    await send(.transferFailed(id: transferID, error: "No active connection for transfer"))
                    return
                }

                do {
                    switch direction {
                    case .upload:
                        try await service.upload(localURL: localURL, container: container, remotePath: remotePath) { progressValue in
                            let bytes = Int64(progressValue * Double(totalBytes))
                            Task {
                                await send(.transferProgressUpdated(id: transferID, progress: progressValue, bytesTransferred: bytes))
                            }
                        }
                        await send(.transferCompleted(id: transferID))
                    case .download:
                        try await service.download(container: container, remotePath: remotePath, to: localURL) { progressValue in
                            let bytes = Int64(progressValue * Double(totalBytes))
                            Task {
                                await send(.transferProgressUpdated(id: transferID, progress: progressValue, bytesTransferred: bytes))
                            }
                        }
                        await send(.transferCompleted(id: transferID))
                    }
                } catch is CancellationError {
                    // Intentional pause/cancel — do nothing
                } catch {
                    let errorDesc: String
                    if let connType = await ServiceRegistry.shared.connectionType(for: connectionID), connType == .sftp {
                        errorDesc = SFTPService.describeError(error)
                    } else {
                        errorDesc = S3ServiceError.describe(error)
                    }
                    await send(.transferFailed(id: transferID, error: errorDesc))
                }
            }
            .cancellable(id: transferID)
        }
    }

    // MARK: - Group Completion

    /// Once every member of a group is terminal, either mark it done or kick off the ZIP step.
    private func finishGroupIfDone(_ state: inout State, groupID: UUID?) -> Effect<Action> {
        guard let groupID,
              let groupIndex = state.groups.index(id: groupID),
              state.groups[groupIndex].status == .transferring else { return .none }

        let members = state.transfers(in: groupID)
        guard members.allSatisfy(\.isTerminal) else { return .none }

        let group = state.groups[groupIndex]

        if members.isEmpty && group.fileCount > 0 {
            state.groups[groupIndex].status = .failed("Cancelled")
            return cleanupStaging(for: group)
        }

        let failedCount = members.filter { $0.status == .failed }.count
        if failedCount > 0 {
            state.groups[groupIndex].status = .failed("\(failedCount) of \(group.fileCount) files failed")
            return .none
        }

        guard let archive = group.archive else {
            state.groups[groupIndex].status = .completed
            return .none
        }

        state.groups[groupIndex].status = .archiving
        return .run { send in
            do {
                try ZipArchiver.zip(directory: archive.stagingDirectory, to: archive.destination)
                try? FileManager.default.removeItem(at: archive.stagingRoot)
                await send(.groupArchiveFinished(id: groupID, error: nil))
            } catch {
                try? FileManager.default.removeItem(at: archive.stagingRoot)
                await send(.groupArchiveFinished(id: groupID, error: error.localizedDescription))
            }
        }
    }

    private func cleanupStaging(for group: TransferGroup?) -> Effect<Action> {
        guard let archive = group?.archive else { return .none }
        return .run { _ in
            try? FileManager.default.removeItem(at: archive.stagingRoot)
        }
    }
}
