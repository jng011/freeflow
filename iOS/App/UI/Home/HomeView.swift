import SwiftUI
import UIKit

/// Home: greeting, session hero card, stats and the recent dictation feed.
struct HomeView: View {
    @ObservedObject private var session = SessionBridge.shared
    @ObservedObject private var history = AppHistoryModel.shared
    @ObservedObject private var keyboard = KeyboardStatusModel.shared
    @State private var visibleCount = 40
    @State private var toast: String?
    @State private var detail: FFDictation?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: FlowSpacing.s24) {
                header
                if keyboard.status != .ready {
                    KeyboardStatusBanner(keyboard: keyboard)
                }
                ModelsBanner()
                SessionCard(session: session)
                InsightsSection()
                feed
            }
            .padding(.horizontal, FlowSpacing.s20)
            .padding(.top, FlowSpacing.s12)
            .padding(.bottom, FlowSpacing.s40)
        }
        .scrollIndicators(.hidden)
        .background(FlowColor.background.ignoresSafeArea())
        .refreshable { history.reload(); keyboard.reload(); AppStatsModel.shared.reload(); FFCloudSyncController.shared.syncNow(force: true) }
        .onAppear { keyboard.reload() }
        .overlay(alignment: .bottom) { toastView }
        .sheet(item: $detail) { record in DictationDetailView(record: record) }
    }

    // MARK: Header

    private var header: some View {
        HStack(alignment: .center) {
            HStack(spacing: 6) {
                FlowLogoMark(height: 20)
                FlowWordmark()
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Free Flow")
            Spacer()
        }
        .modifier(GreetingBelow(text: greeting))
    }

    private var greeting: String {
        history.stats.totalWords >= 2000 ? "Welcome back" : "Get back into the flow"
    }

    // MARK: Feed

    @ViewBuilder
    private var feed: some View {
        if history.records.isEmpty {
            EmptyHistoryView()
        } else {
            let shown = Array(history.records.prefix(visibleCount))
            let groups = Self.group(shown)
            VStack(alignment: .leading, spacing: FlowSpacing.s24) {
                ForEach(groups, id: \.title) { group in
                    VStack(alignment: .leading, spacing: FlowSpacing.s12) {
                        FlowSectionLabel(text: group.title)
                        VStack(spacing: 0) {
                            ForEach(Array(group.records.enumerated()), id: \.element.id) { index, record in
                                if index > 0 {
                                    Rectangle().fill(FlowColor.border).frame(height: 1)
                                }
                                HistoryRow(
                                    record: record, onCopy: { copy(record) }, onDelete: { delete(record) },
                                    onOpen: { detail = record })
                            }
                        }
                        .background(
                            RoundedRectangle(cornerRadius: FlowRadius.lg, style: .continuous).fill(FlowColor.card)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: FlowRadius.lg, style: .continuous)
                                .strokeBorder(FlowColor.border, lineWidth: 1)
                        )
                        .clipShape(RoundedRectangle(cornerRadius: FlowRadius.lg, style: .continuous))
                    }
                }
                if history.records.count > visibleCount {
                    Button("Show more") { visibleCount += 40 }
                        .buttonStyle(FlowButtonStyle(.secondary, fullWidth: true))
                }
            }
        }
    }

    private struct DayGroup {
        let title: String
        let records: [FFDictation]
    }

    private static func group(_ records: [FFDictation]) -> [DayGroup] {
        let calendar = Calendar.current
        var result: [DayGroup] = []
        var currentDay: Date?
        var bucket: [FFDictation] = []
        for record in records {
            let day = calendar.startOfDay(for: record.date)
            if day != currentDay, !bucket.isEmpty, let currentDay {
                result.append(DayGroup(title: AppFormat.dayHeader(currentDay), records: bucket))
                bucket = []
            }
            currentDay = day
            bucket.append(record)
        }
        if let currentDay, !bucket.isEmpty {
            result.append(DayGroup(title: AppFormat.dayHeader(currentDay), records: bucket))
        }
        return result
    }

    // MARK: Actions

    private func copy(_ record: FFDictation) {
        UIPasteboard.general.string = record.finalText
        AppHaptics.success()
        showToast("Copied to clipboard")
    }

    private func delete(_ record: FFDictation) {
        withAnimation(FlowMotion.respecting(FlowMotion.standard)) {
            history.delete(record)
        }
        AppHaptics.tap()
    }

    private func showToast(_ text: String) {
        withAnimation(FlowMotion.respecting(FlowMotion.toastIn)) { toast = text }
        Task {
            try? await Task.sleep(for: .seconds(1.6))
            withAnimation(FlowMotion.respecting(FlowMotion.toastOut)) {
                if toast == text { toast = nil }
            }
        }
    }

    @ViewBuilder
    private var toastView: some View {
        if let toast {
            Text(toast)
                .flowText(.smEmph)
                .foregroundStyle(FlowColor.primaryForeground)
                .padding(.horizontal, 16)
                .frame(height: 40)
                .background(Capsule().fill(FlowColor.primary))
                .flowShadow(.lg)
                .padding(.bottom, FlowSpacing.s16)
                .transition(.move(edge: .bottom).combined(with: .opacity))
        }
    }
}

/// Puts the sans greeting under the wordmark.
private struct GreetingBelow: ViewModifier {
    let text: String
    func body(content: Content) -> some View {
        VStack(alignment: .leading, spacing: FlowSpacing.s16) {
            content
            Text(text)
                .flowText(.h2)
                .foregroundStyle(FlowColor.foreground)
        }
    }
}

/// Mac aside stats, laid out 2x2 for the phone: serif numbers with sans labels.
struct StatsCard: View {
    let stats: FFStats

    var body: some View {
        FlowCard(padding: FlowSpacing.s20) {
            Grid(alignment: .leading, horizontalSpacing: FlowSpacing.s16, verticalSpacing: FlowSpacing.s16) {
                GridRow {
                    stat(AppFormat.compact(stats.totalWords), "total words")
                    stat(stats.averageWPM > 0 ? "\(stats.averageWPM)" : "--", "wpm")
                }
                GridRow {
                    stat("\(stats.dayStreak)", "day streak")
                    stat(AppFormat.compact(stats.todayWords), "words today")
                }
            }
        }
    }

    private func stat(_ value: String, _ label: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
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

/// One feed row: time, text, copy button; long-press for copy/delete.
struct HistoryRow: View {
    let record: FFDictation
    let onCopy: () -> Void
    let onDelete: () -> Void
    /// Tap: details (text, original transcript, timings).
    var onOpen: () -> Void = {}

    @State private var confirmDelete = false

    var body: some View {
        HStack(alignment: .top, spacing: FlowSpacing.s12) {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    Text(AppFormat.time(record.date))
                        .flowText(.time)
                        .foregroundStyle(FlowColor.foregroundTertiary)
                    if record.engine == .apple {
                        Text("on-device speech")
                            .flowText(.xxs)
                            .foregroundStyle(FlowColor.foregroundTertiary)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Capsule().strokeBorder(FlowColor.chipBorder, lineWidth: 1))
                    }
                }
                if record.finalText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    Text("Audio is silent.")
                        .flowText(.sm)
                        .foregroundStyle(FlowColor.foregroundTertiary)
                } else {
                    Text(record.finalText)
                        .flowText(.sm)
                        .foregroundStyle(FlowColor.foreground)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
            .onTapGesture(perform: onOpen)
            .accessibilityAddTraits(.isButton)
            .accessibilityHint("Shows details and timings")

            Button(action: onCopy) {
                Image(systemName: "doc.on.doc")
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(FlowColor.foregroundSecondary)
                    .frame(width: 36, height: 36)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Copy")
        }
        .padding(.vertical, 14)
        .padding(.leading, FlowSpacing.s16)
        .padding(.trailing, FlowSpacing.s8)
        .background(FlowColor.card)
        .contentShape(.contextMenuPreview, RoundedRectangle(cornerRadius: FlowRadius.md, style: .continuous))
        .contextMenu {
            Button { onCopy() } label: { Label("Copy", systemImage: "doc.on.doc") }
            if record.rawText != record.finalText, !record.rawText.isEmpty {
                Button {
                    UIPasteboard.general.string = record.rawText
                    AppHaptics.success()
                } label: { Label("Copy original", systemImage: "text.quote") }
            }
            Button(role: .destructive) { confirmDelete = true } label: { Label("Delete", systemImage: "trash") }
        }
        .confirmationDialog(
            "Delete this transcript?", isPresented: $confirmDelete, titleVisibility: .visible
        ) {
            Button("Yes, delete it", role: .destructive, action: onDelete)
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Once deleted it cannot be recovered.")
        }
    }
}

struct EmptyHistoryView: View {
    var body: some View {
        VStack(spacing: FlowSpacing.s12) {
            FlowLogoMark(height: 28, color: FlowColor.foregroundTertiary)
            Text("No dictations yet")
                .flowText(.mdEmph)
                .foregroundStyle(FlowColor.foreground)
            Text("Switch to the Free Flow keyboard in any app and tap the mic. Your dictations show up here.")
                .flowText(.sm)
                .foregroundStyle(FlowColor.foregroundTertiary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.vertical, FlowSpacing.s40)
        .padding(.horizontal, FlowSpacing.s24)
        .frame(maxWidth: .infinity)
        .background(
            RoundedRectangle(cornerRadius: FlowRadius.lg, style: .continuous)
                .strokeBorder(FlowColor.border, style: StrokeStyle(lineWidth: 1, dash: [4, 4]))
        )
    }
}

/// Shown on Home until the keyboard reports it is added with Full Access.
struct KeyboardStatusBanner: View {
    @ObservedObject var keyboard: KeyboardStatusModel

    var body: some View {
        FlowCard {
            HStack(alignment: .top, spacing: FlowSpacing.s12) {
                Image(systemName: "keyboard")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(FlowColor.warning)
                    .frame(width: 28, height: 28)
                VStack(alignment: .leading, spacing: 4) {
                    Text(keyboard.title).flowText(.mdEmph).foregroundStyle(FlowColor.foreground)
                    Text(keyboard.detail)
                        .flowText(.xs)
                        .foregroundStyle(FlowColor.foregroundTertiary)
                        .fixedSize(horizontal: false, vertical: true)
                    Button("Open Settings") {
                        if let url = URL(string: UIApplication.openSettingsURLString) {
                            UIApplication.shared.open(url)
                        }
                    }
                    .buttonStyle(FlowButtonStyle(.outline, size: .small))
                    .padding(.top, 4)
                }
                Spacer(minLength: 0)
            }
        }
        .accessibilityElement(children: .contain)
    }
}
