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

enum KeychainService: Sendable {

    // MARK: - Save Secret Access Key

    static func saveSecretKey(_ secret: String, for connectionID: UUID, serviceType: KeychainServiceType = .s3) throws {
        let service = serviceType.rawValue
        guard let data = secret.data(using: .utf8) else {
            throw KeychainError.invalidData
        }

        // Try Data Protection keychain first, fall back to legacy if it fails (-34018 etc.)
        let dpStatus = saveToKeychain(data: data, service: service, account: connectionID.uuidString, useDataProtection: true)
        if dpStatus == errSecSuccess { return }

        // Fallback to legacy keychain
        let legacyStatus = saveToKeychain(data: data, service: service, account: connectionID.uuidString, useDataProtection: false)
        guard legacyStatus == errSecSuccess else {
            throw KeychainError.unexpectedStatus(legacyStatus)
        }
    }

    private static func saveToKeychain(data: Data, service: String, account: String, useDataProtection: Bool) -> OSStatus {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecValueData as String: data
        ]
        if useDataProtection {
            query[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
            query[kSecUseDataProtectionKeychain as String] = true
        }

        let status = SecItemAdd(query as CFDictionary, nil)

        if status == errSecDuplicateItem {
            var updateQuery: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: service,
                kSecAttrAccount as String: account
            ]
            if useDataProtection {
                updateQuery[kSecUseDataProtectionKeychain as String] = true
            }
            let attributes: [String: Any] = [kSecValueData as String: data]
            return SecItemUpdate(updateQuery as CFDictionary, attributes as CFDictionary)
        }

        return status
    }

    // MARK: - Load Secret Access Key

    static func loadSecretKey(for connectionID: UUID, serviceType: KeychainServiceType = .s3) throws -> String {
        let service = serviceType.rawValue
        // Try data protection keychain first
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: connectionID.uuidString,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
            kSecUseDataProtectionKeychain as String: true
        ]

        var result: AnyObject?
        var status = SecItemCopyMatching(query as CFDictionary, &result)

        if status == errSecItemNotFound {
            // Fall back to legacy keychain for migration from pre-data-protection saves
            let legacyQuery: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: service,
                kSecAttrAccount as String: connectionID.uuidString,
                kSecReturnData as String: true,
                kSecMatchLimit as String: kSecMatchLimitOne
            ]
            status = SecItemCopyMatching(legacyQuery as CFDictionary, &result)
        }

        guard status == errSecSuccess else {
            if status == errSecItemNotFound {
                throw KeychainError.itemNotFound
            }
            throw KeychainError.unexpectedStatus(status)
        }

        guard let data = result as? Data,
              let secret = String(data: data, encoding: .utf8) else {
            throw KeychainError.invalidData
        }

        return secret
    }

    // MARK: - Delete Secret Access Key

    static func deleteSecretKey(for connectionID: UUID, serviceType: KeychainServiceType = .s3) throws {
        let service = serviceType.rawValue
        // Delete from data protection keychain
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: connectionID.uuidString,
            kSecUseDataProtectionKeychain as String: true
        ]
        let status = SecItemDelete(query as CFDictionary)

        // Also clean up legacy keychain entry if it exists
        let legacyQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: connectionID.uuidString
        ]
        let legacyStatus = SecItemDelete(legacyQuery as CFDictionary)

        // Both deletions must succeed (or find nothing); otherwise a secret may be left behind.
        // Unsigned builds cannot use the data protection keychain at all, so nothing can be stored there.
        let dataProtectionOK = [errSecSuccess, errSecItemNotFound, errSecMissingEntitlement].contains(status)
        guard dataProtectionOK else { throw KeychainError.unexpectedStatus(status) }
        guard legacyStatus == errSecSuccess || legacyStatus == errSecItemNotFound else {
            throw KeychainError.unexpectedStatus(legacyStatus)
        }
    }

    // MARK: - Check if Secret Exists

    static func hasSecretKey(for connectionID: UUID, serviceType: KeychainServiceType = .s3) -> Bool {
        let service = serviceType.rawValue
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: connectionID.uuidString,
            kSecMatchLimit as String: kSecMatchLimitOne,
            kSecUseDataProtectionKeychain as String: true
        ]

        var status = SecItemCopyMatching(query as CFDictionary, nil)
        if status == errSecItemNotFound {
            // Check legacy keychain too
            let legacyQuery: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: service,
                kSecAttrAccount as String: connectionID.uuidString,
                kSecMatchLimit as String: kSecMatchLimitOne
            ]
            status = SecItemCopyMatching(legacyQuery as CFDictionary, nil)
        }
        return status == errSecSuccess
    }
}
