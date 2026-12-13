import XCTest
@testable import AEDWhisper

/// In-memory `SecretStoring` double. Never touches the real Keychain - that
/// is the whole reason it exists. `writeShouldSucceed` and
/// `writeReadBackOverride` simulate the two ways a real write can go wrong:
/// failing outright, or reporting success while the value handed back on
/// read-back does not match what was sent.
final class FakeSecretStore: SecretStoring {
    private var storage: [String: String] = [:]
    var writeShouldSucceed = true
    var writeReadBackOverride: String?

    func read(_ key: String) -> String? {
        guard let value = storage[key]?.trimmingCharacters(in: .whitespacesAndNewlines),
              !value.isEmpty else {
            return nil
        }
        return value
    }

    @discardableResult
    func write(_ value: String, for key: String) -> Bool {
        guard writeShouldSucceed else { return false }
        storage[key] = writeReadBackOverride ?? value
        return true
    }

    @discardableResult
    func delete(_ key: String) -> Bool {
        storage.removeValue(forKey: key)
        return true
    }
}

final class SecretStoreTests: XCTestCase {

    private let testKey = "secretstore.tests.elevenlabs.apiKey"
    private var defaults: UserDefaults!
    private var suiteName: String!

    override func setUp() {
        super.setUp()
        suiteName = "SecretStoreTests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
    }

    override func tearDown() {
        UserDefaults().removePersistentDomain(forName: suiteName)
        defaults = nil
        suiteName = nil
        super.tearDown()
    }

    // MARK: - 1. Migration moves the key

    func testMigrationMovesTheKeyFromDefaultsToStore() {
        defaults.set("real-key-123", forKey: testKey)
        let store = FakeSecretStore()

        let moved = SecretMigration.migrate(key: testKey, store: store, defaults: defaults)

        XCTAssertTrue(moved)
        XCTAssertEqual(store.read(testKey), "real-key-123")
        XCTAssertNil(defaults.string(forKey: testKey))
    }

    // MARK: - 2. A failing write leaves UserDefaults untouched

    func testFailingWriteLeavesUserDefaultsUntouched() {
        defaults.set("real-key-123", forKey: testKey)
        let store = FakeSecretStore()
        store.writeShouldSucceed = false

        let moved = SecretMigration.migrate(key: testKey, store: store, defaults: defaults)

        XCTAssertFalse(moved)
        XCTAssertNil(store.read(testKey))
        XCTAssertEqual(defaults.string(forKey: testKey), "real-key-123")
    }

    // MARK: - 3. A write that reads back different leaves UserDefaults untouched

    func testWriteThatReadsBackDifferentLeavesUserDefaultsUntouched() {
        defaults.set("real-key-123", forKey: testKey)
        let store = FakeSecretStore()
        store.writeReadBackOverride = "corrupted-value"

        let moved = SecretMigration.migrate(key: testKey, store: store, defaults: defaults)

        XCTAssertFalse(moved)
        XCTAssertEqual(defaults.string(forKey: testKey), "real-key-123")
        // The mismatched value must not be left behind in the store - it
        // would otherwise be preferred over the real key still sitting in
        // UserDefaults, on every read from here on.
        XCTAssertNil(store.read(testKey))
        XCTAssertEqual(store.read(testKey, fallingBackTo: defaults), "real-key-123")
    }

    // MARK: - 4. Reading prefers the store, falls back to UserDefaults

    func testReadingPrefersStoreAndFallsBackToDefaults() {
        let store = FakeSecretStore()

        defaults.set("defaults-value", forKey: testKey)
        XCTAssertEqual(store.read(testKey, fallingBackTo: defaults), "defaults-value")

        store.write("store-value", for: testKey)
        XCTAssertEqual(store.read(testKey, fallingBackTo: defaults), "store-value")
    }

    // MARK: - 5. Migration is idempotent

    func testMigrationIsIdempotent() {
        defaults.set("real-key-123", forKey: testKey)
        let store = FakeSecretStore()

        let firstRun = SecretMigration.migrate(key: testKey, store: store, defaults: defaults)
        let secondRun = SecretMigration.migrate(key: testKey, store: store, defaults: defaults)

        XCTAssertTrue(firstRun)
        XCTAssertFalse(secondRun)
        XCTAssertEqual(store.read(testKey), "real-key-123")
        XCTAssertNil(defaults.string(forKey: testKey))
    }

    // MARK: - 6. Empty or whitespace-only stored value is treated as absent

    func testEmptyOrWhitespaceOnlyValueIsTreatedAsAbsent() {
        let store = FakeSecretStore()

        defaults.set("   ", forKey: testKey)
        XCTAssertNil(store.read(testKey, fallingBackTo: defaults))
        XCTAssertFalse(SecretMigration.migrate(key: testKey, store: store, defaults: defaults))

        defaults.set("", forKey: testKey)
        XCTAssertNil(store.read(testKey, fallingBackTo: defaults))

        store.write("  ", for: testKey)
        XCTAssertNil(store.read(testKey))
    }
}

/// A secret must not wait for its feature to be used before it leaves plain
/// text. Measured 4 September: the ElevenLabs key was still in the plist
/// because the only migration call sat inside the engine that reads it.
extension SecretStoreTests {
    func testEveryKnownSecretKeyMigratesWithoutTouchingItsFeature() {
        let name = "secrets-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        defer { defaults.removePersistentDomain(forName: name) }
        XCTAssertFalse(SecretMigration.knownSecretKeys.isEmpty)
        let store = FakeSecretStore()
        for key in SecretMigration.knownSecretKeys {
            defaults.set("plain-\(key)", forKey: key)
            XCTAssertTrue(SecretMigration.migrate(key: key, store: store, defaults: defaults),
                          "\(key) should move on its own, with no feature involved")
            XCTAssertNil(defaults.string(forKey: key), "\(key) must not stay in UserDefaults")
            XCTAssertEqual(store.read(key), "plain-\(key)")
        }
    }
}
