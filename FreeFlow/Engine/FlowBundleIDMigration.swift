import Foundation
import OSLog

/// One-time move from the app's previous bundle identifier to the current one.
///
/// Earlier builds used a different reverse-DNS prefix, so their settings live in another
/// defaults domain and their data in another Application Support folder. On first launch
/// of a build with the new identifier this copies both over, then sets a flag so it never
/// runs again. Must run before anything opens the stores or reads settings.
enum FlowBundleIDMigration {
    /// Reverse-DNS prefix used before the rename. The only place the old prefix is kept.
    static let legacyPrefix = "com.jaydenghiyam."
    static let currentPrefix = "sh.jng."

    private static let doneKey = "FlowBundleIDMigrationV1Done"
    private static let logger = Logger(subsystem: "sh.jng.FreeFlow", category: "BundleIDMigration")

    /// Downloaded models: moved rather than copied so they aren't stored twice.
    private static let movedItems: Set<String> = ["WhisperModels"]

    static func runIfNeeded(defaults: UserDefaults = .standard) {
        guard !defaults.bool(forKey: doneKey) else { return }

        migrateDefaults(defaults: defaults)
        migrateApplicationSupport()

        defaults.set(true, forKey: doneKey)
        logger.notice("Bundle ID migration finished")
    }

    /// Old identifier for the running build (e.g. the `.dev` variant maps to the old `.dev` domain).
    static var legacyBundleIdentifier: String {
        let current = Bundle.main.bundleIdentifier ?? "\(currentPrefix)FreeFlow"
        guard current.hasPrefix(currentPrefix) else { return current }
        return legacyPrefix + current.dropFirst(currentPrefix.count)
    }

    // MARK: - UserDefaults

    private static func migrateDefaults(defaults: UserDefaults) {
        let oldDomain = legacyBundleIdentifier
        guard let newDomain = Bundle.main.bundleIdentifier, newDomain != oldDomain else { return }

        guard
            let keys = CFPreferencesCopyKeyList(
                oldDomain as CFString, kCFPreferencesCurrentUser, kCFPreferencesAnyHost) as? [String],
            !keys.isEmpty,
            let old = CFPreferencesCopyMultiple(
                keys as CFArray, oldDomain as CFString, kCFPreferencesCurrentUser, kCFPreferencesAnyHost)
                as? [String: Any]
        else {
            logger.notice("No settings found under the old identifier")
            return
        }

        // Compare against what's actually stored, not registered defaults.
        let existing = defaults.persistentDomain(forName: newDomain) ?? [:]
        var copied = 0
        var skipped = 0
        for (key, value) in old where key != doneKey {
            if existing[key] != nil {
                skipped += 1
                continue
            }
            defaults.set(value, forKey: key)
            copied += 1
        }
        logger.notice("Copied \(copied) settings from the old identifier (\(skipped) already set)")
    }

    // MARK: - Application Support

    private static func migrateApplicationSupport() {
        let fm = FileManager.default
        guard let base = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else { return }
        let oldDir = base.appendingPathComponent("\(legacyPrefix)FreeFlow", isDirectory: true)
        let newDir = base.appendingPathComponent("\(currentPrefix)FreeFlow", isDirectory: true)

        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: oldDir.path, isDirectory: &isDir), isDir.boolValue else {
            logger.notice("No old Application Support folder to migrate")
            return
        }
        // A new folder that already holds the transcript store has its own data: leave it.
        if fm.fileExists(atPath: newDir.appendingPathComponent("default.store").path) {
            logger.notice("New Application Support folder already has data; not copying")
            return
        }

        do {
            try fm.createDirectory(at: newDir, withIntermediateDirectories: true)
        } catch {
            logger.error("Couldn't create new Application Support folder: \(error.localizedDescription, privacy: .public)")
            return
        }

        // Item by item, so a folder something created early (e.g. an empty Recordings) still gets filled.
        // copyItem clones on APFS, so large recordings don't take extra space or time.
        var copied: [String] = []
        var moved: [String] = []
        let items = (try? fm.contentsOfDirectory(atPath: oldDir.path)) ?? []
        for name in items {
            let src = oldDir.appendingPathComponent(name)
            let dst = newDir.appendingPathComponent(name)
            if movedItems.contains(name) {
                if mergeMove(from: src, to: dst) { moved.append(name) }
            } else {
                if mergeCopy(from: src, to: dst) { copied.append(name) }
            }
        }
        logger.notice(
            "Application Support migrated. Copied: \(copied.joined(separator: ", "), privacy: .public). Moved: \(moved.joined(separator: ", "), privacy: .public)"
        )
    }

    /// Copies src to dst; for directories that already exist at dst, copies only missing children.
    @discardableResult
    private static func mergeCopy(from src: URL, to dst: URL) -> Bool {
        let fm = FileManager.default
        var dstIsDir: ObjCBool = false
        guard fm.fileExists(atPath: dst.path, isDirectory: &dstIsDir) else {
            do {
                try fm.copyItem(at: src, to: dst)
                return true
            } catch {
                logger.error("Copy failed for \(src.lastPathComponent, privacy: .public): \(error.localizedDescription, privacy: .public)")
                return false
            }
        }
        var srcIsDir: ObjCBool = false
        guard dstIsDir.boolValue, fm.fileExists(atPath: src.path, isDirectory: &srcIsDir), srcIsDir.boolValue
        else { return false }
        var any = false
        for child in (try? fm.contentsOfDirectory(atPath: src.path)) ?? [] {
            if mergeCopy(from: src.appendingPathComponent(child), to: dst.appendingPathComponent(child)) {
                any = true
            }
        }
        return any
    }

    /// Moves src to dst; for directories that already exist at dst, moves only missing children.
    private static func mergeMove(from src: URL, to dst: URL) -> Bool {
        let fm = FileManager.default
        var dstIsDir: ObjCBool = false
        guard fm.fileExists(atPath: dst.path, isDirectory: &dstIsDir) else {
            do {
                try fm.moveItem(at: src, to: dst)
                return true
            } catch {
                logger.error("Move failed for \(src.lastPathComponent, privacy: .public): \(error.localizedDescription, privacy: .public)")
                return false
            }
        }
        guard dstIsDir.boolValue else { return false }
        var any = false
        for child in (try? fm.contentsOfDirectory(atPath: src.path)) ?? [] {
            if mergeMove(from: src.appendingPathComponent(child), to: dst.appendingPathComponent(child)) {
                any = true
            }
        }
        return any
    }
}
