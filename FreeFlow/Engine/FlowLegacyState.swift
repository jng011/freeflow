import Foundation
import Security

/// Cleans up settings that earlier builds left in this app's defaults. Runs once per
/// launch, before anything reads the settings it moves. Every step is idempotent.
///
/// Earlier builds used a different one-word prefix for a few keys
/// (`<Prefix>LocalModel` and so on). Those keys are found by suffix in this app's own
/// defaults domain, so the old name doesn't need to appear in the code.
enum FlowLegacyState {
    /// Settings that now live under a `Flow` key. The value moves over unless the new
    /// key already has one; the old key is removed either way.
    private static let renamed: [(suffix: String, key: String)] = [
        ("LocalModel", "FlowLocalModel"),  // chosen transcription model
        ("PasteByParagraph", CursorPaster.pasteByParagraphKey),
        ("CleanupAutoEnabled", FlowLegacyKeys.liveCleanup),
    ]

    /// Settings of retired features: transcribing on another machine, access requests,
    /// and a one-off dictionary seeding flag.
    private static let retiredSuffixes = ["AccessRequested", "TranscriptionSource", "DictionarySeeded"]
    private static let retiredKeys = ["FlowServerName", "FlowServerInvited"]

    /// Keychain items that held the remote machine's device key and pass.
    /// Covers both the old and the current bundle-ID prefix.
    private static let retiredKeychainServices = [FlowBundleIDMigration.legacyPrefix, FlowBundleIDMigration.currentPrefix]
        .flatMap { ["\($0)FreeFlow.pass", "\($0)FreeFlow.keys"] }

    static func migrate(defaults: UserDefaults = .standard) {
        for key in retiredKeys {
            defaults.removeObject(forKey: key)
        }
        for service in retiredKeychainServices {
            SecItemDelete(
                [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service] as CFDictionary)
        }

        guard let domain = Bundle.main.bundleIdentifier,
            let stored = defaults.persistentDomain(forName: domain)
        else { return }

        for (oldKey, value) in stored {
            if let newKey = renamed.first(where: { isLegacyKey(oldKey, suffix: $0.suffix) })?.key {
                if stored[newKey] == nil {
                    defaults.set(value, forKey: newKey)
                }
                defaults.removeObject(forKey: oldKey)
            } else if retiredSuffixes.contains(where: { isLegacyKey(oldKey, suffix: $0) }) {
                defaults.removeObject(forKey: oldKey)
            }
        }
    }

    /// True for `<Prefix><suffix>` where the prefix is one capitalized word other than
    /// `Flow` (the current prefix), e.g. an old `…LocalModel` key but not `FlowLocalModel`.
    private static func isLegacyKey(_ key: String, suffix: String) -> Bool {
        guard key.hasSuffix(suffix) else { return false }
        let prefix = key.dropLast(suffix.count)
        guard prefix != "Flow", let first = prefix.first, first.isASCII, first.isUppercase else { return false }
        return prefix.dropFirst().allSatisfy { $0.isASCII && $0.isLowercase }
    }
}
