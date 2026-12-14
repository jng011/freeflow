import CloudKit
import Foundation
import MachO
import UIKit

/// iCloud stats sync for the iPhone app: when to sync, and where the results go (stats.json `remote`, which the
/// keyboard's stats panel and Insights read). Never touches transcripts.
///
/// Syncs at launch, when the app becomes active (at most every 5 min), a few seconds after this iPhone's
/// totals change, and every 15 min while the app is alive (it stays alive in the background during a
/// Flow session).
/// After a failure it backs off (1, 5, 15 min); with no iCloud account or the schema not deployed it waits for
/// an account change or the 15-min timer.
@MainActor
final class FFCloudSyncController: ObservableObject {
    static let shared = FFCloudSyncController()

    @Published private(set) var status: FFCloudSyncStatus?
    @Published private(set) var lastSync: Date?
    @Published private(set) var isSyncing = false
    @Published var enabled: Bool {
        didSet {
            guard enabled != oldValue else { return }
            FFStatsSettings.syncEnabled = enabled
            if enabled {
                syncNow(force: true)
            } else {
                status = .disabled
                let store = FFStatsStore.shared
                DispatchQueue.global(qos: .utility).async {
                    store.setRemote([], status: FFCloudSyncStatus.disabled.label, syncedAt: nil)
                }
            }
        }
    }

    private let engine: FFCloudSync
    private var started = false
    private var statsObservation: FFDarwinObservation?
    private var tokens: [NSObjectProtocol] = []
    private var timer: Timer?
    private var debounce: Task<Void, Never>?
    private var pending = false
    /// This iPhone's days as of the last sync attempt, successful or not (to skip syncs the remote merge itself
    /// triggered, and to not retry a failed sync just because the store posted a change).
    private var lastAttemptedLocal: [String: FFStatsDay]?
    /// Failed attempts in a row (backoff 1, 5, 15 min); 0 after a success.
    private var failures = 0
    /// No automatic retry before this (account changes and the 15-min timer still sync).
    private var retryAfter: Date?
    private var backoffTask: Task<Void, Never>?

    private init() {
        enabled = FFStatsSettings.syncEnabled
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        engine = FFCloudSync(cacheURL: support.appendingPathComponent("cloud-stats-sync.json"))
    }

    /// Call once at app launch.
    func start() {
        guard !started else { return }
        started = true
        let store = FFStatsStore.shared
        DispatchQueue.global(qos: .utility).async {
            store.backfillIfNeeded()
            DispatchQueue.main.async {
                MainActor.assumeIsolated { FFCloudSyncController.shared.syncNow() }
            }
        }
        statsObservation = FFDarwin.observe(FFStatsStore.changedNote) {
            FFCloudSyncController.shared.localStatsMayHaveChanged()
        }
        tokens.append(
            NotificationCenter.default.addObserver(
                forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main
            ) { _ in
                MainActor.assumeIsolated {
                    let controller = FFCloudSyncController.shared
                    if (controller.lastSync?.timeIntervalSinceNow ?? -.infinity) < -300 { controller.syncNow() }
                }
            })
        tokens.append(
            NotificationCenter.default.addObserver(forName: .CKAccountChanged, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { FFCloudSyncController.shared.syncNow(force: true) }
            })
        timer = Timer.scheduledTimer(withTimeInterval: 15 * 60, repeats: true) { _ in
            DispatchQueue.main.async {
                MainActor.assumeIsolated { FFCloudSyncController.shared.syncNow(force: true) }
            }
        }
    }

    private func localStatsMayHaveChanged() {
        debounce?.cancel()
        debounce = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 5_000_000_000)
            guard !Task.isCancelled else { return }
            let local = FFStatsStore.shared.load().local
            if local != lastAttemptedLocal { syncNow() }
        }
    }

    /// After a failure: 1, 5, then 15 min. No account / schema not deployed: no automatic retry until the
    /// account changes or the 15-min timer fires.
    private func scheduleRetry(after status: FFCloudSyncStatus) {
        backoffTask?.cancel()
        backoffTask = nil
        if status.isSynced {
            failures = 0
            retryAfter = nil
            return
        }
        failures += 1
        switch status {
        case .noAccount, .restricted, .schemaMissing, .disabled:
            retryAfter = .distantFuture
            return
        default:
            break
        }
        let delays: [TimeInterval] = [60, 5 * 60, 15 * 60]
        let delay = delays[min(failures, delays.count) - 1]
        retryAfter = Date().addingTimeInterval(delay)
        backoffTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard !Task.isCancelled else { return }
            FFCloudSyncController.shared.syncNow(force: true)
        }
    }

    /// `force`: ignore the failure backoff (launch-time callers, the user, account changes, the 15-min timer).
    func syncNow(force: Bool = false) {
        guard enabled else {
            status = .disabled
            return
        }
        if !force, let retryAfter, Date() < retryAfter { return }
        // CKContainer(identifier:) traps when the binary lacks the iCloud entitlement (unsigned simulator builds).
        guard Self.hasCloudKitEntitlement else {
            status = .failed("this build isn't signed for iCloud")
            return
        }
        guard !isSyncing else {
            pending = true
            return
        }
        isSyncing = true
        let store = FFStatsStore.shared
        let file = store.load()
        let snapshot = FFCloudLocalSnapshot(
            deviceID: file.deviceID, deviceName: Self.deviceName, platform: "ios", days: file.local)
        let engine = self.engine
        lastAttemptedLocal = file.local
        Task.detached(priority: .utility) {
            let result = await engine.sync(snapshot)
            let syncedAt: Date? = result.status.isSynced ? Date() : nil
            store.setRemote(result.remote, status: result.status.label, syncedAt: syncedAt)
            await MainActor.run {
                let controller = FFCloudSyncController.shared
                controller.status = result.status
                if let syncedAt { controller.lastSync = syncedAt }
                controller.scheduleRetry(after: result.status)
                controller.isSyncing = false
                if controller.pending {
                    controller.pending = false
                    controller.syncNow()
                }
            }
        }
    }

    /// Signed device builds always carry the entitlement; simulator builds carry it only when signed (ad-hoc
    /// signing writes it to the executable's __TEXT,__entitlements section; CODE_SIGNING_ALLOWED=NO doesn't).
    static let hasCloudKitEntitlement: Bool = {
        #if targetEnvironment(simulator)
        guard let header = _dyld_get_image_header(0) else { return false }
        var size: UInt = 0
        let raw = header.withMemoryRebound(to: mach_header_64.self, capacity: 1) {
            getsectiondata($0, "__TEXT", "__entitlements", &size)
        }
        guard let raw, size > 0 else { return false }
        let text = String(decoding: UnsafeBufferPointer(start: raw, count: Int(size)), as: UTF8.self)
        return text.contains(FFCloudSync.containerID)
        #else
        return true
        #endif
    }()

    /// A personalised device name like "Alex's iPhone" is no longer readable (iOS 16+ returns "iPhone"); the model name is what the Mac shows.
    static var deviceName: String { UIDevice.current.name }
}
