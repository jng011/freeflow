import CloudKit
import Foundation
import os

// CloudKit stats sync shared by the iPhone app and the Mac app (the Mac target compiles this exact file).
// Foundation + CloudKit only; each app passes in its local daily totals and stores what comes back.
//
// Private database of container iCloud.com.app.FreeFlow, custom zone "FreeFlowStats", one record per device
// per day: recordType "DailyStats", recordName "<deviceID>_<yyyy-MM-dd>". Fields: date, deviceID,
// deviceName, platform, words, dictations, fixes, seconds, wpmWords, wpmSeconds, wpmDictations, updatedAt.
// No transcript text, ever. A device only writes its own records (save policy .allKeys), so there are no
// conflicts to resolve: the merge is a sum over devices (FFStatsMath.merge).
//
// Both apps use the Production environment (Developer ID Mac apps can only use Production), so the record
// type must be deployed once: see iOS/CloudKit/README.md and FreeFlowStats.ckdb.

/// What a sync attempt ended with.
public enum FFCloudSyncStatus: Equatable, Sendable {
    case synced(Date)
    case disabled
    case noAccount
    case restricted
    case temporarilyUnavailable(String)
    case schemaMissing
    case failed(String)

    /// One short line for Settings / Insights.
    public var label: String {
        switch self {
        case .synced: return "Synced with iCloud"
        case .disabled: return "iCloud sync is off"
        case .noAccount: return "Sign in to iCloud to sync stats"
        case .restricted: return "iCloud is restricted on this device"
        case .temporarilyUnavailable: return "iCloud unavailable, will retry"
        case .schemaMissing: return "iCloud stats not set up yet (schema not deployed)"
        case .failed(let message): return "Sync failed: \(message)"
        }
    }

    public var isSynced: Bool {
        if case .synced = self { return true }
        return false
    }
}

/// This device's side of a sync.
public struct FFCloudLocalSnapshot: Sendable, Equatable {
    public var deviceID: String
    public var deviceName: String
    /// "ios" | "mac"
    public var platform: String
    public var days: [String: FFStatsDay]

    public init(deviceID: String, deviceName: String, platform: String, days: [String: FFStatsDay]) {
        self.deviceID = deviceID
        self.deviceName = deviceName
        self.platform = platform
        self.days = days
    }
}

/// What the engine remembers between syncs (one JSON file per app, not in the App Group).
public struct FFCloudSyncCache: Codable, Sendable, Equatable {
    public var userRecordName: String?
    public var zoneReady = false
    public var tokenData: Data?
    /// Exactly what was last saved for each of this device's days (to upload only what changed).
    public var uploaded: [String: FFStatsDay] = [:]
    public var uploadedName: String?
    /// Every other device's days, as fetched.
    public var remote: [String: FFStatsDevice] = [:]

    public init() {}
}

public actor FFCloudSync {
    public static let containerID = "iCloud.com.app.FreeFlow"
    public static let zoneName = "FreeFlowStats"
    public static let recordType = "DailyStats"
    /// CloudKit accepts at most 400 records per modify call.
    static let batchSize = 300

    private let cacheURL: URL
    private var cache: FFCloudSyncCache
    private static let log = Logger(subsystem: "com.jaydenghiyam.FreeFlow", category: "cloudsync")

    public init(cacheURL: URL) {
        self.cacheURL = cacheURL
        self.cache = Self.loadCache(cacheURL)
    }

    /// Remote devices from the last successful fetch (offline start).
    public func cachedRemote() -> [FFStatsDevice] { Array(cache.remote.values) }

    /// Uploads this device's changed days, then fetches every other device's changes.
    /// Never throws: the status says what happened, `remote` is the best known set of other devices.
    public func sync(_ local: FFCloudLocalSnapshot) async -> (status: FFCloudSyncStatus, remote: [FFStatsDevice]) {
        let container = CKContainer(identifier: Self.containerID)
        do {
            switch try await container.accountStatus() {
            case .available: break
            case .noAccount: return (.noAccount, cachedRemote())
            case .restricted: return (.restricted, cachedRemote())
            case .temporarilyUnavailable: return (.temporarilyUnavailable("account busy"), cachedRemote())
            case .couldNotDetermine: return (.temporarilyUnavailable("account unknown"), cachedRemote())
            @unknown default: return (.temporarilyUnavailable("account unknown"), cachedRemote())
            }
            // A different Apple Account on this device: start over (its zone, token and records are other data).
            let user = try await container.userRecordID().recordName
            if cache.userRecordName != user {
                cache = FFCloudSyncCache()
                cache.userRecordName = user
            }
            let db = container.privateCloudDatabase
            try await syncOnce(db, local: local, retrying: true)
            saveCache()
            Self.log.notice(
                "cloudsync ok platform=\(local.platform, privacy: .public) days=\(local.days.count) uploaded=\(self.cache.uploaded.count) remoteDevices=\(self.cache.remote.count) remoteDays=\(self.cache.remote.values.reduce(0) { $0 + $1.days.count })")
            return (.synced(Date()), cachedRemote())
        } catch {
            saveCache()
            let status = Self.status(for: error)
            Self.log.error(
                "cloudsync failed platform=\(local.platform, privacy: .public) status=\(status.label, privacy: .public) error=\(Self.describe(error), privacy: .public) uploaded=\(self.cache.uploaded.count) remoteDevices=\(self.cache.remote.count)")
            return (status, cachedRemote())
        }
    }

    private func syncOnce(_ db: CKDatabase, local: FFCloudLocalSnapshot, retrying: Bool) async throws {
        let zoneID = CKRecordZone.ID(zoneName: Self.zoneName, ownerName: CKCurrentUserDefaultName)
        do {
            if !cache.zoneReady {
                _ = try await db.modifyRecordZones(saving: [CKRecordZone(zoneID: zoneID)], deleting: [])
                cache.zoneReady = true
            }
            // Fetch even when the upload fails, so this device still shows the others' totals (and the upload
            // error is still reported).
            var uploadError: Error?
            do { try await upload(db, local: local, zoneID: zoneID) } catch { uploadError = error }
            try await fetch(db, zoneID: zoneID, ownDeviceID: local.deviceID)
            if let uploadError { throw uploadError }
        } catch let error as CKError where retrying && Self.isZoneGone(error) {
            // The zone was deleted (iCloud data reset, or "Manage Storage" > delete): recreate, re-upload all.
            cache.zoneReady = false
            cache.tokenData = nil
            cache.uploaded = [:]
            cache.remote = [:]
            try await syncOnce(db, local: local, retrying: false)
        } catch let error as CKError where retrying && error.code == .changeTokenExpired {
            cache.tokenData = nil
            cache.remote = [:]
            try await fetch(db, zoneID: zoneID, ownDeviceID: local.deviceID)
        }
    }

    private func upload(_ db: CKDatabase, local: FFCloudLocalSnapshot, zoneID: CKRecordZone.ID) async throws {
        let renamed = cache.uploadedName != local.deviceName
        let dirty = renamed ? Array(local.days.values) : Self.dirtyDays(local: local.days, uploaded: cache.uploaded)
        guard !dirty.isEmpty else { return }
        let now = Date()
        for start in stride(from: 0, to: dirty.count, by: Self.batchSize) {
            let batch = Array(dirty[start..<min(dirty.count, start + Self.batchSize)])
            let records = batch.map { Self.record(for: $0, device: local, zoneID: zoneID, updatedAt: now) }
            let result = try await db.modifyRecords(saving: records, deleting: [], savePolicy: .allKeys, atomically: false)
            var firstError: Error?
            for day in batch {
                let id = Self.recordID(deviceID: local.deviceID, date: day.date, zoneID: zoneID)
                switch result.saveResults[id] {
                case .success?: cache.uploaded[day.date] = day
                case .failure(let error)?: firstError = firstError ?? error
                case nil: break
                }
            }
            if let firstError { throw firstError }
        }
        cache.uploadedName = local.deviceName
    }

    private func fetch(_ db: CKDatabase, zoneID: CKRecordZone.ID, ownDeviceID: String) async throws {
        var token = cache.tokenData.flatMap(Self.unarchiveToken)
        var more = true
        while more {
            let changes = try await db.recordZoneChanges(inZoneWith: zoneID, since: token)
            var changed: [CKRecord] = []
            for (_, result) in changes.modificationResultsByID {
                if case .success(let modification) = result { changed.append(modification.record) }
            }
            Self.apply(
                changed: changed, deleted: changes.deletions.map(\.recordID), to: &cache.remote,
                ownDeviceID: ownDeviceID)
            token = changes.changeToken
            cache.tokenData = Self.archiveToken(changes.changeToken)
            more = changes.moreComing
        }
    }

    // MARK: Pure helpers (unit tested)

    /// Days whose totals differ from what was last uploaded.
    public static func dirtyDays(local: [String: FFStatsDay], uploaded: [String: FFStatsDay]) -> [FFStatsDay] {
        local.keys.sorted().compactMap { key in
            var day = local[key]!
            day.date = key
            return uploaded[key] == day ? nil : day
        }
    }

    public static func recordName(deviceID: String, date: String) -> String { "\(deviceID)_\(date)" }

    static func recordID(deviceID: String, date: String, zoneID: CKRecordZone.ID) -> CKRecord.ID {
        CKRecord.ID(recordName: recordName(deviceID: deviceID, date: date), zoneID: zoneID)
    }

    /// (deviceID, date) from a record name; nil for names this app didn't write.
    public static func parse(recordName: String) -> (deviceID: String, date: String)? {
        guard let split = recordName.lastIndex(of: "_") else { return nil }
        let device = String(recordName[..<split])
        let date = String(recordName[recordName.index(after: split)...])
        guard !device.isEmpty, date.count == 10 else { return nil }
        return (device, date)
    }

    public static func record(
        for day: FFStatsDay, device: FFCloudLocalSnapshot, zoneID: CKRecordZone.ID, updatedAt: Date = Date()
    ) -> CKRecord {
        let record = CKRecord(
            recordType: recordType, recordID: recordID(deviceID: device.deviceID, date: day.date, zoneID: zoneID))
        record["date"] = day.date as NSString
        record["deviceID"] = device.deviceID as NSString
        record["deviceName"] = device.deviceName as NSString
        record["platform"] = device.platform as NSString
        record["words"] = NSNumber(value: Int64(day.words))
        record["dictations"] = NSNumber(value: Int64(day.dictations))
        record["fixes"] = NSNumber(value: Int64(day.fixes))
        record["seconds"] = NSNumber(value: day.seconds)
        record["wpmWords"] = NSNumber(value: Int64(day.wpmWords))
        record["wpmSeconds"] = NSNumber(value: day.wpmSeconds)
        record["wpmDictations"] = NSNumber(value: Int64(day.wpmDictations))
        record["updatedAt"] = updatedAt as NSDate
        return record
    }

    /// Device + day from a fetched record; nil when it isn't a well formed DailyStats record.
    public static func decode(_ record: CKRecord) -> (device: FFStatsDevice, day: FFStatsDay)? {
        guard record.recordType == recordType else { return nil }
        let parsed = parse(recordName: record.recordID.recordName)
        guard let deviceID = (record["deviceID"] as? String) ?? parsed?.deviceID,
            let date = (record["date"] as? String) ?? parsed?.date
        else { return nil }
        func int(_ key: String) -> Int { (record[key] as? NSNumber)?.intValue ?? 0 }
        func double(_ key: String) -> Double { (record[key] as? NSNumber)?.doubleValue ?? 0 }
        let day = FFStatsDay(
            date: date, words: max(0, int("words")), dictations: max(0, int("dictations")), fixes: max(0, int("fixes")),
            seconds: max(0, double("seconds")), wpmWords: max(0, int("wpmWords")), wpmSeconds: max(0, double("wpmSeconds")),
            wpmDictations: max(0, int("wpmDictations")))
        let device = FFStatsDevice(
            deviceID: deviceID, name: (record["deviceName"] as? String) ?? "Device",
            platform: (record["platform"] as? String) ?? "unknown")
        return (device, day)
    }

    /// Folds fetched changes into the remote device map. This device's own records are ignored (its local
    /// totals are the truth); deletions remove the day.
    public static func apply(
        changed: [CKRecord], deleted: [CKRecord.ID], to remote: inout [String: FFStatsDevice], ownDeviceID: String
    ) {
        for record in changed {
            guard let (device, day) = decode(record), device.deviceID != ownDeviceID else { continue }
            var entry = remote[device.deviceID] ?? device
            entry.name = device.name
            entry.platform = device.platform
            entry.days[day.date] = day
            remote[device.deviceID] = entry
        }
        for id in deleted {
            guard let (deviceID, date) = parse(recordName: id.recordName), deviceID != ownDeviceID else { continue }
            remote[deviceID]?.days[date] = nil
            if remote[deviceID]?.days.isEmpty == true { remote[deviceID] = nil }
        }
    }

    /// "CKError 12 (invalidArguments): <server message>" for the log; partial failures show their first item.
    static func describe(_ error: Error) -> String {
        guard let ck = error as? CKError else { return error.localizedDescription }
        if ck.code == .partialFailure, let first = ck.partialErrorsByItemID?.values.first {
            return "partial: " + describe(first)
        }
        return "CKError \(ck.code.rawValue): \(ck.localizedDescription)"
    }

    static func isZoneGone(_ error: CKError) -> Bool {
        if error.code == .zoneNotFound || error.code == .userDeletedZone { return true }
        if error.code == .partialFailure, let partial = error.partialErrorsByItemID?.values {
            return partial.contains { ($0 as? CKError)?.code == .zoneNotFound || ($0 as? CKError)?.code == .userDeletedZone }
        }
        return false
    }

    public static func status(for error: Error) -> FFCloudSyncStatus {
        guard let ck = error as? CKError else { return .failed(error.localizedDescription) }
        switch ck.code {
        case .notAuthenticated: return .noAccount
        case .networkUnavailable, .networkFailure, .serviceUnavailable, .requestRateLimited, .zoneBusy:
            return .temporarilyUnavailable(ck.localizedDescription)
        case .quotaExceeded: return .failed("iCloud storage is full")
        case .badContainer, .missingEntitlement, .permissionFailure: return .failed("iCloud container not available")
        case .unknownItem, .invalidArguments, .serverRejectedRequest:
            // Production refuses record types that were never deployed.
            return .schemaMissing
        case .partialFailure:
            if let first = ck.partialErrorsByItemID?.values.first { return status(for: first) }
            return .failed(ck.localizedDescription)
        default: return .failed(ck.localizedDescription)
        }
    }

    static func archiveToken(_ token: CKServerChangeToken) -> Data? {
        try? NSKeyedArchiver.archivedData(withRootObject: token, requiringSecureCoding: true)
    }

    static func unarchiveToken(_ data: Data) -> CKServerChangeToken? {
        try? NSKeyedUnarchiver.unarchivedObject(ofClass: CKServerChangeToken.self, from: data)
    }

    // MARK: Cache file

    private static func loadCache(_ url: URL) -> FFCloudSyncCache {
        guard let data = try? Data(contentsOf: url),
            let cache = try? JSONDecoder().decode(FFCloudSyncCache.self, from: data)
        else { return FFCloudSyncCache() }
        return cache
    }

    private func saveCache() {
        guard let data = try? JSONEncoder().encode(cache) else { return }
        try? FileManager.default.createDirectory(
            at: cacheURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: cacheURL, options: .atomic)
    }
}
