// SPDX-License-Identifier: MIT

import Foundation
import Security

public struct ConnectionSettingsState: Equatable, Sendable {
    public let memosURL: String
    public let isURLManaged: Bool
    public let isTokenManaged: Bool
    /// True when an access token exists, from the environment or the Keychain. The token itself is never read.
    public let hasSavedToken: Bool

    public init(paths: StoragePaths, environment: [String: String]) {
        memosURL = paths.readConfiguredMemosURLString(environment: environment) ?? ""
        isURLManaged = Self.hasValue(StoragePaths.memosURLEnvironmentKey, in: environment)
        isTokenManaged = Self.hasValue(StoragePaths.memosTokenEnvironmentKey, in: environment)
        hasSavedToken = KeychainTokenStore.hasToken(environment: environment)
    }

    private static func hasValue(_ key: String, in environment: [String: String]) -> Bool {
        !(environment[key]?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
    }
}

public enum KeychainTokenStore {
    public static let defaultService = "com.codingrewind.memos"
    public static let qaService = "com.codingrewind.memos.qa"
    public static let disableKeychainFallbackEnvironmentKey = "CODING_REWIND_DISABLE_KEYCHAIN_FALLBACK"

    public static func serviceName(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> String {
        if environment[StoragePaths.qaEnvironmentKey] == "1" {
            return qaService
        }
        if let custom = environment["CODING_REWIND_KEYCHAIN_SERVICE"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !custom.isEmpty {
            return custom
        }
        return defaultService
    }

    public static func resolveToken(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> String? {
        lookup(environment: environment).token
    }

    package enum Lookup: Sendable {
        case resolved(String)
        case confirmedMissing
        case unavailable

        package var token: String? {
            if case .resolved(let token) = self { return token }
            return nil
        }
    }

    package static func lookup(environment: [String: String]) -> Lookup {
        if let envToken = environment[StoragePaths.memosTokenEnvironmentKey]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !envToken.isEmpty {
            return .resolved(envToken)
        }
        if environment[disableKeychainFallbackEnvironmentKey] == "1" {
            return .unavailable
        }
        let service = serviceName(environment: environment)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return .confirmedMissing }
        guard status == errSecSuccess,
              let data = result as? Data,
              let token = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !token.isEmpty else {
            return .unavailable
        }
        return .resolved(token)
    }

    /// Checks that a token exists without reading its data, so the system never asks for Keychain access.
    public static func hasToken(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Bool {
        if let envToken = environment[StoragePaths.memosTokenEnvironmentKey]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !envToken.isEmpty {
            return true
        }
        if environment[disableKeychainFallbackEnvironmentKey] == "1" {
            return false
        }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: serviceName(environment: environment),
            kSecReturnAttributes as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        return SecItemCopyMatching(query as CFDictionary, nil) == errSecSuccess
    }

    public static func bumpCredentialGeneration(at url: URL) throws {
        try AtomicFile.writeUTF8(UUID().uuidString + "\n", to: url, permissions: 0o600)
    }

    public static func readCredentialGeneration(at url: URL) -> String? {
        guard let data = try? SidecarFile.read(at: url, maxBytes: 256), !data.isEmpty else {
            return nil
        }
        let trimmed = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func bumpCredentialGenerationIfScoped(environment: [String: String]) {
        let explicitDataDir = environment[StoragePaths.dataDirEnvironmentKey]?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let isQA = environment[StoragePaths.qaEnvironmentKey] == "1"
        let customService = environment["CODING_REWIND_KEYCHAIN_SERVICE"]?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        // Never touch the default personal Application Support directory from QA/custom-service calls without CODING_REWIND_DATA_DIR.
        if explicitDataDir.isEmpty && (isQA || !customService.isEmpty) {
            return
        }
        if let paths = try? StoragePaths.resolve(environment: environment) {
            try? bumpCredentialGeneration(at: paths.credentialGenerationFileURL)
        }
    }

    public static func saveToken(
        _ rawToken: String,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) throws {
        let service = serviceName(environment: environment)
        let trimmed = rawToken.trimmingCharacters(in: .whitespacesAndNewlines)
        let baseQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service
        ]
        if trimmed.isEmpty {
            let status = SecItemDelete(baseQuery as CFDictionary)
            if status != errSecSuccess && status != errSecItemNotFound {
                throw RewindError.keychainError(status)
            }
            bumpCredentialGenerationIfScoped(environment: environment)
            return
        }
        let tokenData = Data(trimmed.utf8)
        let updateStatus = SecItemUpdate(
            baseQuery as CFDictionary,
            [kSecValueData as String: tokenData] as CFDictionary
        )
        if updateStatus == errSecItemNotFound {
            var addQuery = baseQuery
            addQuery[kSecAttrAccount as String] = "memos"
            addQuery[kSecValueData as String] = tokenData
            let addStatus = SecItemAdd(addQuery as CFDictionary, nil)
            guard addStatus == errSecSuccess else {
                throw RewindError.keychainError(addStatus)
            }
        } else if updateStatus != errSecSuccess {
            throw RewindError.keychainError(updateStatus)
        }
        bumpCredentialGenerationIfScoped(environment: environment)
    }

    public static func deleteToken(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) throws {
        try saveToken("", environment: environment)
    }
}
