import SwiftUI
import UIKit

/// Stats for the app UI from FFStatsStore (all devices, or this iPhone only). Live on the stats Darwin note,
/// so a dictation finished through the keyboard or an iCloud merge shows up without a reload.
@MainActor
final class AppStatsModel: ObservableObject {
    static let shared = AppStatsModel()

    @Published private(set) var all: FFStatsSummary = .zero
    @Published private(set) var local: FFStatsSummary = .zero
    @Published private(set) var devices: [FFStatsDevice] = []
    @Published private(set) var syncStatus: String?
    @Published private(set) var lastSync: Date?

    private var observation: FFDarwinObservation?
    private var foregroundToken: NSObjectProtocol?
    private var loading = false

    private init() {
        reload()
        observation = FFDarwin.observe(FFStatsStore.changedNote) {
            AppStatsModel.shared.reload()
        }
        foregroundToken = NotificationCenter.default.addObserver(
            forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main
        ) { _ in
            MainActor.assumeIsolated { AppStatsModel.shared.reload() }
        }
    }

    /// Reads stats.json off the main thread (coordinated read) and publishes the summaries.
    func reload() {
        guard !loading else { return }
        loading = true
        let store = FFStatsStore.shared
        DispatchQueue.global(qos: .userInitiated).async {
            let file = store.load()
            let now = Date()
            let all = FFStatsStore.summary(of: file, now: now)
            let local = FFStatsMath.summary(days: file.local, now: now)
            let devices = file.remote.values.filter { $0.totalWords > 0 }.sorted { $0.name < $1.name }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    let model = AppStatsModel.shared
                    model.loading = false
                    if model.all != all { model.all = all }
                    if model.local != local { model.local = local }
                    if model.devices != devices { model.devices = devices }
                    if model.syncStatus != file.syncStatus { model.syncStatus = file.syncStatus }
                    let synced = file.lastSyncAt.map { Date(timeIntervalSince1970: $0) }
                    if model.lastSync != synced { model.lastSync = synced }
                }
            }
        }
    }
}

/// Home "Insights": words per minute, day streak, total words, fixes made and time saved, across every device
/// that syncs through iCloud (or this iPhone only).
struct InsightsSection: View {
    @ObservedObject private var stats = AppStatsModel.shared
    @AppStorage("ff.ui.insightsScope") private var scope = Scope.all

    enum Scope: String, CaseIterable, Identifiable {
        case all, iphone
        var id: String { rawValue }
        var title: String { self == .all ? "All devices" : "This iPhone" }
    }

    private var summary: FFStatsSummary { scope == .all ? stats.all : stats.local }

    var body: some View {
        VStack(alignment: .leading, spacing: FlowSpacing.s8) {
            HStack(alignment: .firstTextBaseline) {
                FlowSectionLabel(text: "Insights")
                if !stats.devices.isEmpty {
                    Picker("Scope", selection: $scope) {
                        ForEach(Scope.allCases) { Text($0.title).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    .fixedSize()
                    .controlSize(.small)
                }
            }
            .padding(.leading, FlowSpacing.s4)

            FlowCard(padding: FlowSpacing.s20) {
                VStack(alignment: .leading, spacing: FlowSpacing.s16) {
                    Grid(alignment: .leading, horizontalSpacing: FlowSpacing.s16, verticalSpacing: FlowSpacing.s16) {
                        GridRow {
                            stat(summary.wordsPerMinute > 0 ? "\(Int(summary.wordsPerMinute))" : "--", "words per minute")
                            stat("\(summary.streakDays)", "day streak")
                        }
                        GridRow {
                            stat(AppFormat.compact(summary.totalWords), "total words")
                            stat(AppFormat.compact(summary.fixesMade), "fixes made")
                        }
                        GridRow {
                            stat(Self.timeSaved(summary.timeSavedSeconds), "time saved")
                            stat(AppFormat.compact(summary.todayWords), "words today")
                        }
                    }
                    footer
                }
            }
        }
        .accessibilityElement(children: .contain)
    }

    @ViewBuilder
    private var footer: some View {
        let line = footerText
        if !line.isEmpty {
            HStack(spacing: 6) {
                Image(systemName: stats.devices.isEmpty ? "icloud" : "laptopcomputer.and.iphone")
                    .font(.system(size: 12, weight: .medium))
                Text(line)
                    .flowText(.xs)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .foregroundStyle(FlowColor.foregroundTertiary)
        }
    }

    private var footerText: String {
        if scope == .all, !stats.devices.isEmpty {
            let names = (["This iPhone"] + stats.devices.map(\.name)).joined(separator: ", ")
            return "Across \(names)."
        }
        if let status = stats.syncStatus, status != FFCloudSyncStatus.synced(Date()).label { return status }
        return ""
    }

    /// "42m", "3.4h", "0m".
    static func timeSaved(_ seconds: Double) -> String {
        if seconds < 3600 { return "\(Int((seconds / 60).rounded()))m" }
        let hours = seconds / 3600
        return hours < 100 ? String(format: "%.1fh", hours) : "\(Int(hours.rounded()))h"
    }

    private func stat(_ value: String, _ label: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(value)
                .flowText(.serif28)
                .foregroundStyle(FlowColor.foreground)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
                .monospacedDigit()
            Text(label)
                .flowText(.sm)
                .foregroundStyle(FlowColor.foregroundSecondary)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }
}
