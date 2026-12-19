//
//  SFTPConnection.swift
//  Drift
//
//  Created by Jonas Fackelmeyer on 20.04.26.
//

import Foundation

// MARK: - SFTP Authentication Method

enum SFTPAuthMethod: String, Codable, Sendable, CaseIterable, Identifiable {
    case password = "Password"
    case privateKey = "Private Key"

    var id: String { rawValue }
}

// MARK: - SFTP Connection Model

struct SFTPConnection: Identifiable, Codable, Hashable, Sendable {
    let id: UUID
    var name: String
    var host: String
    var port: Int
    var username: String
    var authMethod: SFTPAuthMethod
    var initialDirectory: String?
    var privateKeyPath: String?
    /// Security-scoped bookmark for `privateKeyPath`. The sandbox only grants access to a
    /// user-picked file for the current launch; the bookmark keeps that access across relaunches.
    var privateKeyBookmark: Data?

    init(
        id: UUID = UUID(),
        name: String = "",
        host: String = "",
        port: Int = 22,
        username: String = "",
        authMethod: SFTPAuthMethod = .password,
        initialDirectory: String? = nil,
        privateKeyPath: String? = nil,
        privateKeyBookmark: Data? = nil
    ) {
        self.id = id
        self.name = name
        self.host = host
        self.port = port
        self.username = username
        self.authMethod = authMethod
        self.initialDirectory = initialDirectory
        self.privateKeyPath = privateKeyPath
        self.privateKeyBookmark = privateKeyBookmark
    }

    /// Reads the private key, resolving the security-scoped bookmark when there is one.
    func readPrivateKey() throws -> Data {
        if let privateKeyBookmark {
            var isStale = false
            let url = try URL(
                resolvingBookmarkData: privateKeyBookmark,
                options: .withSecurityScope,
                relativeTo: nil,
                bookmarkDataIsStale: &isStale
            )
            let didAccess = url.startAccessingSecurityScopedResource()
            defer { if didAccess { url.stopAccessingSecurityScopedResource() } }
            return try Data(contentsOf: url)
        }
        guard let privateKeyPath, !privateKeyPath.isEmpty else {
            throw SFTPServiceError.invalidKey("No private key file selected")
        }
        return try Data(contentsOf: URL(fileURLWithPath: privateKeyPath))
    }
}
