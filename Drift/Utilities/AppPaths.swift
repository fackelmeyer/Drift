//
//  AppPaths.swift
//  Drift
//
//  Created by Jonas Fackelmeyer on 19.12.26.
//

import Foundation

/// Shared locations and identifiers used by the persistence layer and logging.
nonisolated enum AppPaths {
    /// Subsystem for `os.Logger`, so all of Drift's logs can be filtered in Console.app.
    static let logSubsystem = Bundle.main.bundleIdentifier ?? "Drift"

    /// `~/Library/Application Support/Drift` (inside the sandbox container), created on demand.
    static let supportDirectory: URL = {
        let base = (try? FileManager.default.url(
            for: .applicationSupportDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: true
        )) ?? FileManager.default.temporaryDirectory
        let directory = base.appendingPathComponent("Drift", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }()

    static func supportFile(_ name: String) -> URL {
        supportDirectory.appendingPathComponent(name)
    }

    /// A per-purpose scratch folder below the temporary directory (previews, editor, thumbnails).
    static func temporaryDirectory(_ name: String) -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(name, isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }
}
