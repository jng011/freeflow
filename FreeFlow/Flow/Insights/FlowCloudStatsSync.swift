import AppKit
import Combine
import Foundation
import Security
import os

/// iCloud stats sync on the Mac: uploads this Mac's daily totals (built from the stats log, which already holds
/// every dictation backfilled from history) and fetches the iPhone's, through the shared FFCloudSync engine
/// (iOS/App/Sync/FFCloudSync.swift). Stats only, never transcripts. Container iCloud.com.app.FreeFlow,
/// private database, Production environment (the only one a Developer ID app can use).
@MainActor
final class FlowCloudStatsSync: ObservableObject {
    static let shared = FlowCloudStatsSync()
    static let enabledKey = "FlowCloudStatsSyncEnabled"
    static let deviceIDKey = "FlowCloudStatsDeviceID"

    @Published private(set) var status: FFCloudSyncStatus?
    @Published private(set) var lastSync: Date?
    @Published private(set) var isSyncing = false
    /// Other devices (iPhones, other Macs) from the last fetch.
    @Published private(set) var remote: [FFStatsDevice] = []
    /// This Mac + every other device.
    @Published private(set) var merged: FFStatsSummary = .zero
    @Published var enabled: Bool {
        didSet {
            guard enabled != oldValue else { return }
            UserDefaults.standard.set(enabled, forKey: Self.enabledKey)
            if enabled {
                syncNow()
            } else {
                status = .disabled
                remote = []
                recomputeMerged()
            }
        }
    }

    /// False when this build isn't signed with the iCloud container (e.g. an unsigned Debug run): CloudKit
    /// would raise an exception, so sync stays off.
    let isAvailable: Bool

    private let engine: FFCloudSync
    private var started = false
    private var cancellables = Set<AnyCancellable>()
    private var timer: Timer?
    private var pending = false
    private var lastSyncedLocal: [String: FFStatsDay]?
    private let logger = Logger(subsystem: "com.jaydenghiyam.FreeFlow", category: "FlowCloudStatsSync")

    private init() {
        enabled = UserDefaults.standard.object(forKey: Self.enabledKey) as? Bool ?? true
        isAvailable = Self.hasCloudKitEntitlement
        engine = FFCloudSync(cacheURL: FlowPaths.file("cloud-stats-sync.json"))
    }

    /// Call once after FlowStatsStore.start (so the first sync sees the backfilled log).
    func start() {
        guard !started else { return }
        started = true
        guard isAvailable else {
            logger.notice("CloudKit entitlement missing: stats sync off for this build")
            return
        }
        let engine = self.engine
        Task { @MainActor in
            let cached = await engine.cachedRemote()
            if remote.isEmpty { remote = cached.filter { $0.totalWords > 0 } }
            recomputeMerged()
        }
        // Every recompute of the Mac's stats (a new dictation, the first load, a backfill).
        FlowStatsStore.shared.$summary
            .filter { !$0.isLoading }
            .debounce(for: .seconds(5), scheduler: DispatchQueue.main)
            .sink { _ in
                MainActor.assumeIsolated { FlowCloudStatsSync.shared.localStatsChanged() }
            }
            .store(in: &cancellables)
        NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)
            .sink { _ in
                MainActor.assumeIsolated {
                    let sync = FlowCloudStatsSync.shared
                    if (sync.lastSync?.timeIntervalSinceNow ?? -.infinity) < -300 { sync.syncNow() }
                }
            }
            .store(in: &cancellables)
        timer = Timer.scheduledTimer(withTimeInterval: 15 * 60, repeats: true) { _ in
            DispatchQueue.main.async {
                MainActor.assumeIsolated { FlowCloudStatsSync.shared.syncNow() }
            }
        }
    }

    private func localStatsChanged() {
        recomputeMerged()
        if localDays() != lastSyncedLocal { syncNow() }
    }

    func syncNow() {
        guard isAvailable else { return }
        guard enabled else {
            status = .disabled
            return
        }
        guard !isSyncing else {
            pending = true
            return
        }
        isSyncing = true
        let snapshot = FFCloudLocalSnapshot(
            deviceID: Self.deviceID, deviceName: Host.current().localizedName ?? "Mac", platform: "mac",
            days: localDays())
        let engine = self.engine
        Task { @MainActor in
            let result = await engine.sync(snapshot)
            status = result.status
            remote = result.remote.filter { $0.totalWords > 0 }.sorted { $0.name < $1.name }
            if result.status.isSynced {
                lastSync = Date()
                lastSyncedLocal = snapshot.days
            } else {
                logger.notice("stats sync: \(result.status.label, privacy: .public)")
            }
            recomputeMerged()
            isSyncing = false
            if pending {
                pending = false
                syncNow()
            }
        }
    }

    private func localDays() -> [String: FFStatsDay] {
        FlowCloudStatsDays.days(from: FlowStatsStore.shared.allRecords())
    }

    private func recomputeMerged() {
        let others = enabled ? remote : []
        merged = FFStatsMath.summary(
            days: FFStatsMath.merge([localDays()] + others.map(\.days)), deviceCount: 1 + others.count)
    }

    // MARK: Helpers

    /// Stable id of this Mac in the synced records.
    static var deviceID: String {
        if let id = UserDefaults.standard.string(forKey: deviceIDKey) { return id }
        let id = UUID().uuidString
        UserDefaults.standard.set(id, forKey: deviceIDKey)
        return id
    }

    /// The running binary is signed with the iCloud container (Developer ID builds embed the profile).
    nonisolated static var hasCloudKitEntitlement: Bool {
        guard let task = SecTaskCreateFromSelf(nil) else { return false }
        let value = SecTaskCopyValueForEntitlement(
            task, "com.apple.developer.icloud-container-identifiers" as CFString, nil)
        guard let ids = value as? [String] else { return false }
        return ids.contains(FFCloudSync.containerID)
    }
}
