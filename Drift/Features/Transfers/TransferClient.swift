//
//  TransferClient.swift
//  Drift
//
//  Created by Jonas Fackelmeyer on 19.12.26.
//

import Foundation
import SotoCore

/// Everything a single transfer needs, independent of reducer state.
nonisolated struct TransferJob: Sendable, Equatable {
    let id: UUID
    let connectionID: UUID
    let container: String
    let remotePath: String
    let localURL: URL
    let direction: TransferDirection
    var accessRoot: URL? = nil
}

nonisolated enum TransferError: Error, LocalizedError, Equatable {
    case noConnection

    var errorDescription: String? {
        switch self {
        case .noConnection:
            return "No active connection for this transfer — reconnect and retry"
        }
    }
}

/// Side effects of the transfer engine, injected so `TransferQueue` can be tested
/// without a network, a keychain or the file system.
///
/// The closures are `@concurrent`: the queue calls them from the main actor, and network I/O,
/// file moves and ZIP compression must never block it.
nonisolated struct TransferClient: Sendable {
    /// Performs the transfer, reporting progress as a fraction in `0...1`.
    var run: @concurrent @Sendable (_ job: TransferJob, _ progress: @escaping @Sendable (Double) -> Void) async throws -> Void
    /// Human-readable error text for the job's connection type.
    var describeError: @Sendable (_ error: Error, _ connectionID: UUID) async -> String
    /// Whether retrying could plausibly succeed (network blips yes, "access denied" no).
    var isRetryable: @Sendable (_ error: Error) -> Bool
    /// Zips a staged folder to its destination and removes the staging root.
    var archive: @concurrent @Sendable (_ target: ArchiveTarget) async throws -> Void
    /// Removes a temporary item, ignoring errors.
    var removeItem: @concurrent @Sendable (_ url: URL) async -> Void
    /// Appends a finished transfer to the persistent history.
    var log: @Sendable (_ entry: TransferLogEntry) async -> Void
}

// MARK: - Live

extension TransferClient {
    static let live = TransferClient(
        run: { job, progress in
            guard let service = await ServiceRegistry.shared.service(for: job.connectionID) else {
                throw TransferError.noConnection
            }
            switch job.direction {
            case .upload:
                let isScoped = job.accessRoot?.startAccessingSecurityScopedResource() ?? false
                defer { if isScoped { job.accessRoot?.stopAccessingSecurityScopedResource() } }
                try await service.upload(
                    localURL: job.localURL,
                    container: job.container,
                    remotePath: job.remotePath,
                    progress: progress
                )
            case .download:
                // Download next to nothing the user owns, then move into place: a failed or
                // cancelled transfer must neither leave a partial file nor clobber an existing one.
                let partialURL = AppPaths.temporaryDirectory("DriftDownloads")
                    .appendingPathComponent(job.id.uuidString)
                do {
                    try await service.download(
                        container: job.container,
                        remotePath: job.remotePath,
                        to: partialURL,
                        progress: progress
                    )
                    // `replaceItemAt` would be atomic but may need a scratch folder next to the
                    // destination, which the sandbox only grants for picked folders, not files.
                    let fileManager = FileManager.default
                    if fileManager.fileExists(atPath: job.localURL.path) {
                        try fileManager.removeItem(at: job.localURL)
                    }
                    try fileManager.moveItem(at: partialURL, to: job.localURL)
                } catch {
                    try? FileManager.default.removeItem(at: partialURL)
                    throw error
                }
            }
        },
        describeError: { error, connectionID in
            await ServiceRegistry.shared.describe(error, for: connectionID)
        },
        isRetryable: { error in
            TransferErrorClassifier.isRetryable(error)
        },
        archive: { target in
            defer { try? FileManager.default.removeItem(at: target.stagingRoot) }
            try ZipArchiver.zip(directory: target.stagingDirectory, to: target.destination)
        },
        removeItem: { url in
            try? FileManager.default.removeItem(at: url)
        },
        log: { entry in
            await TransferLogStore.shared.append(entry)
        }
    )
}

// MARK: - Retry Classification

nonisolated enum TransferErrorClassifier {
    /// Errors that will fail the same way on every attempt are not retried.
    static func isRetryable(_ error: Error) -> Bool {
        switch error {
        case is TransferError:
            return false
        case let sftpError as SFTPServiceError:
            return sftpError == .notConnected
        case let cocoaError as CocoaError:
            // Local file problems (missing source, no permission, disk full) do not heal by retrying.
            return !(cocoaError.isFileError)
        case let awsError as AWSErrorType:
            guard let status = awsError.context?.responseCode.code else { return true }
            // 4xx means the request itself is wrong (auth, missing key) — except timeouts and throttling.
            return status >= 500 || status == 408 || status == 429
        default:
            return true
        }
    }
}

private extension CocoaError {
    nonisolated var isFileError: Bool {
        (CocoaError.Code.fileNoSuchFile.rawValue...CocoaError.Code.fileWriteVolumeReadOnly.rawValue)
            .contains(code.rawValue)
    }
}
