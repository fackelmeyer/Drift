//
//  KeychainService.swift
//  Drift
//
//  Created by Jonas Fackelmeyer on 20.04.26.
//

import Foundation
import Security

enum KeychainError: Error, LocalizedError {
    case duplicateItem
    case itemNotFound
    case unexpectedStatus(OSStatus)
    case invalidData

    var errorDescription: String? {
        switch self {
        case .duplicateItem: return "Keychain item already exists"
        case .itemNotFound: return "Keychain item not found"
        case .unexpectedStatus(let status): return "Keychain error: \(status)"
        case .invalidData: return "Invalid keychain data"
        }
    }
}

enum KeychainServiceType: String, Sendable {
    case s3 = "com.drift.s3credentials"
    case sftp = "com.drift.sftpcredentials"
}

/// Secure credential storage.
///
/// Secrets live in the **Data Protection keychain** (`kSecUseDataProtectionKeychain`). Its items are
/// scoped to the app's keychain access group (`<TeamID>.pottbrock.Drift`, declared via the
/// `keychain-access-groups` entitlement), which stays stable across app updates and re-signing as
/// long as the Team ID is unchanged.
///
/// The older *file-based* (login) keychain scopes items to the app's exact code signature, so its
/// items can become unreadable after the app is rebuilt/re-signed — that is why previously saved
/// credentials appeared to vanish after replacing the app.
///
/// The Data Protection keychain is only *authorized* when the app is signed with a provisioning
/// profile (Keychain Sharing capability). With plain personal signing it is unavailable, so we fall
/// back to the login keychain — writing there via delete-then-add so a stale item from an earlier
/// signature can't block re-entering a password. Reads try Data Protection first, then legacy, and
/// promote any legacy hit into Data Protection when that store is available.
enum KeychainService: Sendable {

    // MARK: - Query Builders

    private static func baseQuery(service: String, account: String, dataProtection: Bool) -> [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        if dataProtection {
            query[kSecUseDataProtectionKeychain as String] = true
        }
        return query
    }

    // MARK: - Save

    static func saveSecretKey(_ secret: String, for connectionID: UUID, serviceType: KeychainServiceType = .s3) throws {
        guard let data = secret.data(using: .utf8) else { throw KeychainError.invalidData }
        let service = serviceType.rawValue
        let account = connectionID.uuidString

        // Prefer the Data Protection keychain (stable across re-signs) when it is authorized;
        // otherwise fall back to the login keychain so saving still works with personal signing.
        if upsert(data: data, service: service, account: account, dataProtection: true) == errSecSuccess {
            _ = SecItemDelete(baseQuery(service: service, account: account, dataProtection: false) as CFDictionary)
            return
        }
        let status = upsert(data: data, service: service, account: account, dataProtection: false)
        guard status == errSecSuccess else { throw KeychainError.unexpectedStatus(status) }
    }

    /// Write-or-replace: delete any existing item — including a stale one left by a previous app
    /// signature that we can no longer read or update — then add fresh. Avoids `errSecDuplicateItem`
    /// and ACL-update failures when re-entering a password after a rebuild.
    private static func upsert(data: Data, service: String, account: String, dataProtection: Bool) -> OSStatus {
        _ = SecItemDelete(baseQuery(service: service, account: account, dataProtection: dataProtection) as CFDictionary)
        var query = baseQuery(service: service, account: account, dataProtection: dataProtection)
        query[kSecValueData as String] = data
        query[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        return SecItemAdd(query as CFDictionary, nil)
    }

    // MARK: - Load (with one-time legacy migration)

    static func loadSecretKey(for connectionID: UUID, serviceType: KeychainServiceType = .s3) throws -> String {
        let service = serviceType.rawValue
        let account = connectionID.uuidString

        if let secret = readSecret(service: service, account: account, dataProtection: true) {
            return secret
        }

        // Fall back to the legacy keychain and, if still readable, migrate it into Data Protection
        // so it survives the next rebuild/re-sign.
        if let legacy = readSecret(service: service, account: account, dataProtection: false) {
            // Promote into Data Protection when that store is available, so it survives the next rebuild.
            try? saveSecretKey(legacy, for: connectionID, serviceType: serviceType)
            return legacy
        }

        throw KeychainError.itemNotFound
    }

    private static func readSecret(service: String, account: String, dataProtection: Bool) -> String? {
        var query = baseQuery(service: service, account: account, dataProtection: dataProtection)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne

        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess,
              let data = result as? Data,
              let secret = String(data: data, encoding: .utf8) else {
            return nil
        }
        return secret
    }

    // MARK: - Delete

    static func deleteSecretKey(for connectionID: UUID, serviceType: KeychainServiceType = .s3) throws {
        let service = serviceType.rawValue
        let account = connectionID.uuidString

        let dpStatus = SecItemDelete(baseQuery(service: service, account: account, dataProtection: true) as CFDictionary)
        let legacyStatus = SecItemDelete(baseQuery(service: service, account: account, dataProtection: false) as CFDictionary)

        let ok: (OSStatus) -> Bool = { $0 == errSecSuccess || $0 == errSecItemNotFound }
        guard ok(dpStatus) && ok(legacyStatus) else {
            throw KeychainError.unexpectedStatus(dpStatus == errSecSuccess ? legacyStatus : dpStatus)
        }
    }

    // MARK: - Existence

    static func hasSecretKey(for connectionID: UUID, serviceType: KeychainServiceType = .s3) -> Bool {
        let service = serviceType.rawValue
        let account = connectionID.uuidString

        for dataProtection in [true, false] {
            var query = baseQuery(service: service, account: account, dataProtection: dataProtection)
            query[kSecMatchLimit as String] = kSecMatchLimitOne
            if SecItemCopyMatching(query as CFDictionary, nil) == errSecSuccess { return true }
        }
        return false
    }
}
