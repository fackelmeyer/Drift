//
//  ZipArchiver.swift
//  Drift
//
//  Created by Jonas Fackelmeyer on 21.09.26.
//

import Foundation

/// Creates ZIP archives using only Foundation, which works inside the App Sandbox.
/// `NSFileCoordinator` with `.forUploading` hands back a temporary ZIP of a directory;
/// that ZIP is only valid inside the accessor block, so it is moved to the destination there.
/// Archives larger than 4 GB are written as ZIP64 (verified with a 5 GiB file and `zipinfo`).
nonisolated enum ZipArchiver {
    struct ArchiveError: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    static func zip(directory: URL, to destination: URL) throws {
        var coordinationError: NSError?
        var copyError: Error?

        let coordinator = NSFileCoordinator()
        coordinator.coordinate(readingItemAt: directory, options: .forUploading, error: &coordinationError) { zipURL in
            do {
                let fm = FileManager.default
                if fm.fileExists(atPath: destination.path) {
                    try fm.removeItem(at: destination)
                }
                // Move rather than copy: a multi-gigabyte archive must not need twice the disk
                // space. Only the chosen file is writable in the sandbox, so no sibling staging file.
                do {
                    try fm.moveItem(at: zipURL, to: destination)
                } catch {
                    try fm.copyItem(at: zipURL, to: destination)
                }
            } catch {
                copyError = error
            }
        }

        if let coordinationError {
            throw ArchiveError(message: "Could not create ZIP: \(coordinationError.localizedDescription)")
        }
        if let copyError {
            throw ArchiveError(message: "Could not save ZIP: \(copyError.localizedDescription)")
        }
    }
}
