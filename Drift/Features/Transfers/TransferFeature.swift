import Foundation
import ComposableArchitecture

nonisolated struct TransferFeature: Reducer, Sendable {

    @ObservableState
    struct State: Equatable, Sendable {
        var transfers: IdentifiedArrayOf<TransferItem> = []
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
    }

    enum Action: Sendable {
        case queueUpload(connectionID: UUID, localURL: URL, bucket: String, key: String, totalBytes: Int64)
        case queueDownload(connectionID: UUID, bucket: String, key: String, destination: URL, totalBytes: Int64)
        case startNext
        case pause(id: UUID)
        case resume(id: UUID)
        case cancel(id: UUID)
        case retry(id: UUID)
        case clearCompleted
        case toggleTransferPanel
        case updateMaxConcurrent(Int)
        case transferProgressUpdated(id: UUID, progress: Double, bytesTransferred: Int64)
        case transferCompleted(id: UUID)
        case transferFailed(id: UUID, error: String)
        case transferStarted(id: UUID)
    }

    nonisolated func reduce(into state: inout State, action: Action) -> Effect<Action> {
        switch action {
        case let .queueUpload(connectionID, localURL, bucket, key, totalBytes):
            let item = TransferItem(
                connectionID: connectionID,
                localURL: localURL,
                bucket: bucket,
                remoteKey: key,
                direction: .upload,
                totalBytes: totalBytes
            )
            state.transfers.append(item)
            state.showTransferPanel = true
            return .send(.startNext)

        case let .queueDownload(connectionID, bucket, key, destination, totalBytes):
            let item = TransferItem(
                connectionID: connectionID,
                localURL: destination,
                bucket: bucket,
                remoteKey: key,
                direction: .download,
                totalBytes: totalBytes
            )
            state.transfers.append(item)
            state.showTransferPanel = true
            return .send(.startNext)

        case .startNext:
            guard state.activeCount < state.maxConcurrent else { return .none }
            guard let nextIndex = state.transfers.firstIndex(where: { $0.status == .queued }) else {
                return .none
            }
            state.transfers[nextIndex].status = .active
            return .send(.transferStarted(id: state.transfers[nextIndex].id))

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
            state.transfers.remove(id: id)
            return .merge(.cancel(id: id), .send(.startNext))

        case let .retry(id):
            if let index = state.transfers.index(id: id) {
                state.transfers[index].retryCount = 0
                state.transfers[index].status = .queued
                state.transfers[index].error = nil
                state.transfers[index].progress = 0
                state.transfers[index].bytesTransferred = 0
            }
            return .send(.startNext)

        case .clearCompleted:
            state.transfers.removeAll { $0.isTerminal }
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
                bucket: transfer.bucket,
                remoteKey: transfer.remoteKey,
                direction: transfer.direction,
                totalBytes: transfer.totalBytes,
                status: .completed
            )
            return .merge(
                .send(.startNext),
                .run { _ in await TransferLogStore.shared.append(entry) }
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
                bucket: transfer.bucket,
                remoteKey: transfer.remoteKey,
                direction: transfer.direction,
                totalBytes: transfer.totalBytes,
                status: .failed,
                error: error
            )
            return .merge(
                .send(.startNext),
                .run { _ in await TransferLogStore.shared.append(entry) }
            )

        case let .transferStarted(id):
            guard let transfer = state.transfers[id: id] else { return .none }
            let connectionID = transfer.connectionID
            let bucket = transfer.bucket
            let key = transfer.remoteKey
            let localURL = transfer.localURL
            let direction = transfer.direction
            let transferID = transfer.id
            let totalBytes = transfer.totalBytes

            return .run { send in
                guard let service = await S3ServiceRegistry.shared.service(for: connectionID) else {
                    await send(.transferFailed(id: transferID, error: "No active connection for transfer"))
                    return
                }

                do {
                    switch direction {
                    case .upload:
                        try await service.upload(localURL: localURL, bucket: bucket, key: key) { progressValue in
                            let bytes = Int64(progressValue * Double(totalBytes))
                            Task {
                                await send(.transferProgressUpdated(id: transferID, progress: progressValue, bytesTransferred: bytes))
                            }
                        }
                        await send(.transferCompleted(id: transferID))
                    case .download:
                        try await service.download(bucket: bucket, key: key, to: localURL) { progressValue in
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
                    await send(.transferFailed(id: transferID, error: S3ServiceError.describe(error)))
                }
            }
            .cancellable(id: transferID)
        }
    }
}
