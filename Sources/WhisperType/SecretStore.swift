import Foundation
import Security

/// A single string, read and written by name, backed by the Keychain.
///
/// What this protects: a value stored here is not sitting in the app's
/// `UserDefaults` plist under `~/Library/Preferences`, so another account on
/// this Mac cannot read it off disk, and a plain file-level or Time Machine
/// backup does not carry it in the clear the way that plist does.
///
/// What this does NOT protect: it does nothing against this app itself,
/// against another process running as this user that has been granted
/// access to the item, or against someone sitting at an unlocked session.
/// The Keychain is a locked drawer in the same room the app already lives
/// in, not a different building.
protocol SecretStoring {
    /// Nil if nothing is stored under `key`, or if what is stored is empty or
    /// whitespace-only - an empty string is never handed back as a secret.
    func read(_ key: String) -> String?
    @discardableResult
    func write(_ value: String, for key: String) -> Bool
    @discardableResult
    func delete(_ key: String) -> Bool
}

extension SecretStoring {
    /// Writes, then reads the same key back and compares. A write call that
    /// reports success is not proof the value is actually retrievable - this
    /// is the check migration relies on before it removes the old copy
    /// anywhere else.
    func verifiedWrite(_ value: String, for key: String) -> Bool {
        guard write(value, for: key) else { return false }
        return read(key) == value
    }

    /// Prefers this store; falls back to `defaults` only when this store has
    /// nothing under `key`. Covers an install that has not migrated yet, or
    /// one where the Keychain was unavailable when it tried.
    func read(_ key: String, fallingBackTo defaults: UserDefaults) -> String? {
        if let value = read(key) { return value }
        let fallback = defaults.string(forKey: key)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard let fallback, !fallback.isEmpty else { return nil }
        return fallback
    }
}

/// Keychain-backed `SecretStoring`. Every key lives as one generic-password
/// item under one service name, so they group together in Keychain Access
/// instead of scattering across unrelated service strings.
struct KeychainSecretStore: SecretStoring {
    let service: String

    init(service: String = "tinyVoice.secrets") {
        self.service = service
    }

    func read(_ key: String) -> String? {
        var query = baseQuery(for: key)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne

        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess,
              let data = result as? Data,
              let string = String(data: data, encoding: .utf8) else {
            return nil
        }
        let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    @discardableResult
    func write(_ value: String, for key: String) -> Bool {
        guard let data = value.data(using: .utf8) else { return false }
        // SecItemAdd fails on a duplicate item, so replace by deleting first.
        // There is a narrow window here where the item does not exist; that
        // is acceptable for a value that is otherwise only ever read by this
        // same app on this same machine.
        delete(key)
        var attributes = baseQuery(for: key)
        attributes[kSecValueData as String] = data
        attributes[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        let status = SecItemAdd(attributes as CFDictionary, nil)
        return status == errSecSuccess
    }

    @discardableResult
    func delete(_ key: String) -> Bool {
        let status = SecItemDelete(baseQuery(for: key) as CFDictionary)
        return status == errSecSuccess || status == errSecItemNotFound
    }

    private func baseQuery(for key: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key
        ]
    }
}

/// Moves a plaintext secret out of `UserDefaults` and into a `SecretStoring`,
/// without a window in which the key is nowhere at all.
///
/// The order is the whole point: write to the store, read it back and
/// confirm it matches, and only then clear the `UserDefaults` copy. A
/// migration that deletes the old copy before or without confirming the new
/// one is how a working credential turns into a blank field the next time
/// someone looks - the write half of that failure looks identical to
/// success until the read does not come back.
///
/// If the store already holds the key, or `UserDefaults` has nothing under
/// it, this does nothing - safe to call on every launch.
enum SecretMigration {
    /// Every secret the app has ever written to UserDefaults. A key is
    /// added here when it is introduced and never removed, because an old
    /// install can still be carrying it in plain text years later.
    static let knownSecretKeys = ["elevenlabs.apiKey"]

    /// The attribute belongs here, on the function whose result the one real
    /// caller ignores (`WhisperEngine.elevenLabsAPIKey`), not on the constant
    /// above - Swift rejects it there and the whole tree stopped compiling.
    @discardableResult
    static func migrate(
        key: String,
        store: SecretStoring,
        defaults: UserDefaults
    ) -> Bool {
        guard store.read(key) == nil else { return false }
        guard let existing = defaults.string(forKey: key)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
            !existing.isEmpty else {
            return false
        }

        guard store.verifiedWrite(existing, for: key) else {
            // Write failed, or the read-back did not match what was sent.
            // Clear whatever landed in the store - reading prefers the store
            // over UserDefaults, so an unverified value left behind would be
            // trusted over the real key that is still sitting safely in
            // UserDefaults. Nothing to clear is a harmless no-op.
            store.delete(key)
            return false
        }

        defaults.removeObject(forKey: key)
        return true
    }
}
