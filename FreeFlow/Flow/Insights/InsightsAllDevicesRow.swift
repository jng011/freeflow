import SwiftUI

/// "All devices" tile on Insights > Your usage: this Mac plus every iPhone that syncs stats through iCloud
/// (FlowCloudStatsSync). Daily totals only; the tiles below stay this Mac's own numbers.
struct InsightsAllDevicesRow: View {
    @ObservedObject private var sync = FlowCloudStatsSync.shared

    var body: some View {
        if sync.isAvailable {
            VStack(alignment: .leading, spacing: 12) {
                HStack(alignment: .center, spacing: 8) {
                    InsightsIcon("cloud", fallback: "icloud", size: 16, color: FlowColor.foregroundTertiary)
                    Text("All devices")
                        .flowText(.label)
                        .foregroundStyle(FlowColor.foregroundTertiary)
                    Text(devicesLine)
                        .flowText(.xs)
                        .foregroundStyle(FlowColor.foregroundTertiary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Spacer(minLength: 8)
                    if sync.isSyncing {
                        ProgressView().controlSize(.small)
                    }
                    Toggle("Sync stats with iCloud", isOn: $sync.enabled)
                        .toggleStyle(.switch)
                        .controlSize(.mini)
                        .flowText(.xs)
                        .foregroundStyle(FlowColor.foregroundTertiary)
                        .help("Daily totals only (words, streak, speed). Transcripts never leave this Mac.")
                }
                if sync.enabled {
                    HStack(alignment: .top, spacing: 24) {
                        stat(sync.merged.wordsPerMinute > 0 ? InsightsFormat.number(Int(sync.merged.wordsPerMinute)) : "0",
                             "Words per minute")
                        stat(InsightsFormat.number(sync.merged.streakDays), "Day streak")
                        stat(InsightsFormat.number(sync.merged.totalWords), "Total words dictated")
                        stat(InsightsFormat.number(sync.merged.fixesMade), "Fixes made")
                        stat(FFStatsMath.durationLabel(sync.merged.timeSavedSeconds), "Time saved")
                    }
                    if let status = sync.status, !status.isSynced {
                        Text(status.label)
                            .flowText(.xs)
                            .foregroundStyle(FlowColor.foregroundTertiary)
                    }
                }
            }
            .insightsTile()
        }
    }

    private var devicesLine: String {
        guard sync.enabled else { return "iCloud sync is off" }
        if sync.remote.isEmpty { return "This Mac" + (sync.lastSync == nil ? "" : " (no other devices yet)") }
        return (["This Mac"] + sync.remote.map(\.name)).joined(separator: ", ")
    }

    private func stat(_ value: String, _ label: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(value)
                .flowText(.h3)
                .foregroundStyle(FlowColor.foreground)
                .monospacedDigit()
                .lineLimit(1)
            Text(label)
                .flowText(.xs)
                .foregroundStyle(FlowColor.foregroundTertiary)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
        }
    }
}
