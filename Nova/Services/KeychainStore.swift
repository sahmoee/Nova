//
//  KeychainStore.swift
//  Nova
//
//  Thin wrapper over the Security framework for storing secrets
//  (Real-Debrid token, SMB passwords). Values are never logged.
//

import Foundation
import Security

enum KeychainError: LocalizedError {
    case unexpectedStatus(OSStatus)
    case dataConversionFailed
    case itemNotFound

    var errorDescription: String? {
        switch self {
        case .unexpectedStatus(let status):
            return "Keychain operation failed (code \(status))."
        case .dataConversionFailed:
            return "Could not convert the value for secure storage."
        case .itemNotFound:
            return "No stored value was found for this account."
        }
    }
}

/// In-process cache of Keychain reads. On macOS the legacy file-based keychain is
/// slow (a single miss can scan the whole login keychain), and Settings reads several
/// secrets from inside SwiftUI view bodies, so uncached reads froze the Mac app's
/// Settings screen. Entries expire after a minute so changes that arrive through iCloud
/// Keychain still show up, and every local write or delete invalidates immediately.
final class KeychainReadCache: @unchecked Sendable {
    static let shared = KeychainReadCache()
    private let lock = NSLock()
    private var entries: [String: (result: Result<String, KeychainError>, at: Date)] = [:]
    private let ttl: TimeInterval
    private let now: () -> Date

    init(ttl: TimeInterval = 60, now: @escaping () -> Date = Date.init) {
        self.ttl = ttl
        self.now = now
    }

    func value(for key: String) -> Result<String, KeychainError>? {
        lock.lock(); defer { lock.unlock() }
        guard let entry = entries[key], now().timeIntervalSince(entry.at) < ttl else { return nil }
        return entry.result
    }

    func store(_ result: Result<String, KeychainError>, for key: String) {
        // Throttle repeated prompts on denied or unavailable interaction. All
        // entries expire, and local writes/deletes invalidate immediately.
        switch result {
        case .success, .failure(.itemNotFound): break
        #if os(macOS)
        case .failure(.unexpectedStatus(let status)) where status == errSecUserCanceled || status == errSecAuthFailed || status == errSecInteractionNotAllowed: break
        #endif
        default: return
        }
        lock.lock(); defer { lock.unlock() }
        entries[key] = (result, now())
    }

    func invalidate(_ key: String) {
        lock.lock(); defer { lock.unlock() }
        entries[key] = nil
    }

    func invalidateAll() {
        lock.lock(); defer { lock.unlock() }
        entries.removeAll()
    }
}

/// A namespaced Keychain helper. All items share a service identifier so
/// they can be enumerated/cleared as a group.
struct KeychainStore {

    static let shared = KeychainStore()
    static let familyAccessAccount = "nova.ai.familyAccess.v1"

    // Nova's Keychain service identifier (single source of truth).
    private let service = NovaIdentifiers.keychainService

    private var sharedGroup: String? {
        guard let group = Bundle.main.object(forInfoDictionaryKey: "NovaSharedKeychainGroup") as? String,
              group.hasSuffix("." + service), !group.contains("$") else { return nil }
        return group
    }

    private var primaryGroup: String? {
        guard let sharedGroup, let bundleID = Bundle.main.bundleIdentifier else { return nil }
        return String(sharedGroup.dropLast(service.count)) + bundleID
    }

    private func portableGroup(for account: String) -> String? {
        account == "novaTracker.token" ? nil : sharedGroup
    }

    private func inSharedGroup(_ query: [String: Any], group: String) -> [String: Any] {
        var query = query
        query[kSecAttrAccessGroup as String] = group
        #if os(macOS)
        query[kSecUseDataProtectionKeychain as String] = true
        #endif
        return query
    }

    private func localQuery(for account: String) -> [String: Any] {
        var query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service, kSecAttrAccount as String: account,
            kSecAttrSynchronizable as String: false]
        #if os(macOS)
        // The file-based Mac keychain does not honor kSecAttrAccessible for
        // non-synchronizable items. Keep existing accounts in their original
        // store and put only the new family grant in Data Protection Keychain.
        if account == Self.familyAccessAccount, let primaryGroup {
            query = inSharedGroup(query, group: primaryGroup)
        } else if account == Self.familyAccessAccount {
            query[kSecUseDataProtectionKeychain as String] = true
        }
        #elseif os(iOS)
        if let primaryGroup { query[kSecAttrAccessGroup as String] = primaryGroup }
        #endif
        return query
    }

    /// Installation-specific credentials are never synchronized.
    func setLocalData(_ data: Data, for account: String) throws {
        let query = localQuery(for: account)
        let attributes: [String: Any] = [kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly]
        let status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            var item = query; attributes.forEach { item[$0.key] = $0.value }
            let added = SecItemAdd(item as CFDictionary, nil)
            guard added == errSecSuccess else { throw KeychainError.unexpectedStatus(added) }
        } else if status != errSecSuccess { throw KeychainError.unexpectedStatus(status) }
    }

    func localData(for account: String) throws -> Data? {
        var query = localQuery(for: account)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else { throw KeychainError.unexpectedStatus(status) }
        guard let data = item as? Data else { throw KeychainError.dataConversionFailed }
        return data
    }

    // MARK: - Save / Update

    func set(_ value: String, for account: String) throws {
        defer { KeychainReadCache.shared.invalidate(service + "|" + account) }
        guard let data = value.data(using: .utf8) else {
            throw KeychainError.dataConversionFailed
        }

        // Prefer a synchronizable item so secrets sync via iCloud Keychain. If that
        // fails (e.g. iCloud Keychain disabled), fall back to a local-only item so
        // the secret is never silently lost — a lost SMB password otherwise looks
        // exactly like a wrong password at connect time.
        let sharedGroup = portableGroup(for: account)
        do {
            try write(data, account: account, synchronizable: true, group: sharedGroup)
            if sharedGroup != nil {
                UserDefaults.standard.set(true, forKey: "nova.keychain.sharedMigrated." + account)
            }
        } catch let KeychainError.unexpectedStatus(status) where sharedGroup == nil || status == errSecMissingEntitlement {
            try write(data, account: account, synchronizable: false)
        }
    }

    private func write(_ data: Data, account: String, synchronizable: Bool, group: String? = nil,
                       onlyIfMissing: Bool = false) throws {
        let syncValue: Any = synchronizable ? (kCFBooleanTrue as Any) : (kCFBooleanFalse as Any)
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecAttrSynchronizable as String: syncValue
        ]

        if let group {
            query = inSharedGroup(query, group: group)
        } else {
            #if os(iOS)
            if let primaryGroup { query[kSecAttrAccessGroup as String] = primaryGroup }
            #endif
        }
        let attributes: [String: Any] = [kSecValueData as String: data]
        let updateStatus = onlyIfMissing ? errSecItemNotFound
            : SecItemUpdate(query as CFDictionary, attributes as CFDictionary)

        if updateStatus == errSecItemNotFound {
            var addQuery = query
            addQuery[kSecValueData as String] = data
            addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
            let addStatus = SecItemAdd(addQuery as CFDictionary, nil)
            if addStatus == errSecDuplicateItem, onlyIfMissing { return }
            guard addStatus == errSecSuccess else {
                throw KeychainError.unexpectedStatus(addStatus)
            }
        } else if updateStatus != errSecSuccess {
            throw KeychainError.unexpectedStatus(updateStatus)
        }
    }

    // MARK: - Read

    /// Called only for an explicit user retry after an interaction failure.
    func retryRead(for account: String) {
        KeychainReadCache.shared.invalidate(service + "|" + account)
    }

    func get(_ account: String) -> String? {
        try? getResult(account).get()
    }

    /// Result-returning read that distinguishes "missing" from "broken" instead of
    /// collapsing both to nil, so callers can log or surface real Keychain failures
    /// (corruption, entitlement issues) rather than silently treating them as unset.
    func getResult(_ account: String) -> Result<String, KeychainError> {
        let cacheKey = service + "|" + account
        if let cached = KeychainReadCache.shared.value(for: cacheKey) { return cached }
        let result = readUncached(account)
        KeychainReadCache.shared.store(result, for: cacheKey)
        return result
    }

    private func readUncached(_ account: String) -> Result<String, KeychainError> {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecAttrSynchronizable as String: kSecAttrSynchronizableAny as Any,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        let sharedGroup = portableGroup(for: account)
        let migratedKey = "nova.keychain.sharedMigrated." + account
        if let sharedGroup {
            let scoped = inSharedGroup(query, group: sharedGroup)
            let result = readValue(scoped)
            switch result {
            case .success:
                UserDefaults.standard.set(true, forKey: migratedKey)
                return result
            case .failure(.itemNotFound):
                if UserDefaults.standard.bool(forKey: migratedKey) { return result }
            case .failure(.unexpectedStatus(let status)) where status == errSecMissingEntitlement:
                break
            case .failure:
                return result
            }
        }
        #if os(iOS)
        if let primaryGroup { query[kSecAttrAccessGroup as String] = primaryGroup }
        #endif
        let legacy = readValue(query)
        if let sharedGroup, case .success(let value) = legacy, let data = value.data(using: .utf8),
           (try? write(data, account: account, synchronizable: true, group: sharedGroup, onlyIfMissing: true)) != nil {
            UserDefaults.standard.set(true, forKey: migratedKey)
            return readValue(inSharedGroup(query, group: sharedGroup))
        }
        return legacy
    }

    private func readValue(_ query: [String: Any]) -> Result<String, KeychainError> {
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        switch status {
        case errSecSuccess:
            guard let data = item as? Data,
                  let value = String(data: data, encoding: .utf8) else {
                return .failure(.dataConversionFailed)
            }
            return .success(value)
        case errSecItemNotFound:
            return .failure(.itemNotFound)
        default:
            return .failure(.unexpectedStatus(status))
        }
    }

    // MARK: - Delete

    func delete(_ account: String) throws {
        defer { KeychainReadCache.shared.invalidate(service + "|" + account) }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecAttrSynchronizable as String: kSecAttrSynchronizableAny as Any
        ]
        try deleteCredential(query)
    }

    /// Removes every secret stored by this app under our service identifier.
    func deleteAll() throws {
        defer { KeychainReadCache.shared.invalidateAll() }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrSynchronizable as String: kSecAttrSynchronizableAny as Any
        ]
        try deleteCredential(query)
    }

    private func deleteCredential(_ query: [String: Any]) throws {
        if let sharedGroup {
            let status = SecItemDelete(inSharedGroup(query, group: sharedGroup) as CFDictionary)
            guard status == errSecSuccess || status == errSecItemNotFound || status == errSecMissingEntitlement else {
                throw KeychainError.unexpectedStatus(status)
            }
        }
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw KeychainError.unexpectedStatus(status)
        }
    }

    // MARK: - Convenience for the Real-Debrid token

    static let realDebridTokenAccount = "realdebrid.token"

    var realDebridToken: String? {
        get { get(Self.realDebridTokenAccount) }
    }

    func setRealDebridToken(_ token: String) throws {
        try set(token, for: Self.realDebridTokenAccount)
    }

    func clearRealDebridToken() throws {
        try delete(Self.realDebridTokenAccount)
    }
}
