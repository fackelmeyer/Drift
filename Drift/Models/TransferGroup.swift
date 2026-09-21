//
//  TransferGroup.swift
//  Drift
//
//  Created by Jonas Fackelmeyer on 21.09.26.
//

import Foundation

/// A single file to download, as produced by `BrowserState.planDownload`.
nonisolated struct DownloadRequest: Sendable, Equatable {
    let remotePath: String
    let localURL: URL
    let totalBytes: Int64
}

/// Everything needed to turn a staged folder into a ZIP once all its files have arrived.
nonisolated struct ArchiveTarget: Sendable, Equatable {
    /// Temporary root that holds `stagingDirectory`; removed after archiving.
    let stagingRoot: URL
    /// The folder that becomes the top-level entry of the archive.
    let stagingDirectory: URL
    /// Final `.zip` location chosen by the user.
    let destination: URL
}

/// A batch of related transfers (multi-selection or folder download) tracked as one unit.
nonisolated struct TransferGroup: Identifiable, Equatable, Sendable {
    enum Status: Equatable, Sendable {
        case transferring
        case archiving
        case completed
        case failed(String)

        var isTerminal: Bool {
            switch self {
            case .completed, .failed: return true
            case .transferring, .archiving: return false
            }
        }
    }

    let id: UUID
    let name: String
    let fileCount: Int
    let totalBytes: Int64
    /// Where the result lands: a folder, or the `.zip` file for archive groups.
    let destination: URL
    let archive: ArchiveTarget?
    var status: Status
    let startedAt: Date

    init(
        id: UUID = UUID(),
        name: String,
        fileCount: Int,
        totalBytes: Int64,
        destination: URL,
        archive: ArchiveTarget? = nil,
        status: Status = .transferring,
        startedAt: Date = .now
    ) {
        self.id = id
        self.name = name
        self.fileCount = fileCount
        self.totalBytes = totalBytes
        self.destination = destination
        self.archive = archive
        self.status = status
        self.startedAt = startedAt
    }

    var isArchive: Bool { archive != nil }
}
