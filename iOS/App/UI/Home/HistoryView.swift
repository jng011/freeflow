import SwiftUI
import UIKit

/// History: every dictation ever made, newest first, grouped by day, with search. Tap opens the details;
/// the copy button (or the context menu) copies the text.
struct HistoryView: View {
    @ObservedObject private var history = AppHistoryModel.shared
    @State private var query = ""
    @State private var detail: FFDictation?
    @State private var toast: String?

    private var filtered: [FFDictation] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return history.records }
        return history.records.filter {
            $0.finalText.localizedStandardContains(q) || $0.rawText.localizedStandardContains(q)
        }
    }

    var body: some View {
        NavigationStack {
            let records = filtered
            ScrollView {
                LazyVStack(alignment: .leading, spacing: FlowSpacing.s24, pinnedViews: []) {
                    summary(count: records.count)
                    if history.records.isEmpty {
                        EmptyHistoryView()
                    } else if records.isEmpty {
                        Text("No dictations match \u{201C}\(query)\u{201D}.")
                            .flowText(.sm)
                            .foregroundStyle(FlowColor.foregroundTertiary)
                            .frame(maxWidth: .infinity, alignment: .center)
                            .padding(.top, FlowSpacing.s24)
                    } else {
                        ForEach(Self.group(records), id: \.day) { group in
                            daySection(group)
                        }
                    }
                }
                .padding(.horizontal, FlowSpacing.s20)
                .padding(.top, FlowSpacing.s12)
                .padding(.bottom, FlowSpacing.s40)
            }
            .scrollIndicators(.hidden)
            .scrollDismissesKeyboard(.immediately)
            .background(FlowColor.background.ignoresSafeArea())
            .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "Search dictations")
            .refreshable { history.reload() }
            .navigationTitle("History")
            .navigationBarTitleDisplayMode(.large)
            .overlay(alignment: .bottom) { toastView }
            .sheet(item: $detail) { record in DictationDetailView(record: record) }
        }
    }

    private func summary(count: Int) -> some View {
        let total = history.records.count
        let text =
            query.isEmpty
            ? "\(total) dictation\(total == 1 ? "" : "s")"
            : "\(count) of \(total) dictation\(total == 1 ? "" : "s")"
        return Text(text)
            .flowText(.sm)
            .foregroundStyle(FlowColor.foregroundSecondary)
    }

    private func daySection(_ group: DayGroup) -> some View {
        VStack(alignment: .leading, spacing: FlowSpacing.s12) {
            FlowSectionLabel(text: AppFormat.dayHeader(group.day))
            LazyVStack(spacing: 0) {
                ForEach(Array(group.records.enumerated()), id: \.element.id) { index, record in
                    if index > 0 {
                        Rectangle().fill(FlowColor.border).frame(height: 1)
                    }
                    HistoryRow(
                        record: record, onCopy: { copy(record) }, onDelete: { delete(record) },
                        onOpen: { detail = record })
                }
            }
            .background(RoundedRectangle(cornerRadius: FlowRadius.lg, style: .continuous).fill(FlowColor.card))
            .overlay(
                RoundedRectangle(cornerRadius: FlowRadius.lg, style: .continuous)
                    .strokeBorder(FlowColor.border, lineWidth: 1)
            )
            .clipShape(RoundedRectangle(cornerRadius: FlowRadius.lg, style: .continuous))
        }
    }

    struct DayGroup {
        let day: Date
        let records: [FFDictation]
    }

    /// Records (newest first) into consecutive day groups.
    static func group(_ records: [FFDictation]) -> [DayGroup] {
        let calendar = Calendar.current
        var result: [DayGroup] = []
        var currentDay: Date?
        var bucket: [FFDictation] = []
        for record in records {
            let day = calendar.startOfDay(for: record.date)
            if day != currentDay, let currentDay, !bucket.isEmpty {
                result.append(DayGroup(day: currentDay, records: bucket))
                bucket = []
            }
            currentDay = day
            bucket.append(record)
        }
        if let currentDay, !bucket.isEmpty { result.append(DayGroup(day: currentDay, records: bucket)) }
        return result
    }

    private func copy(_ record: FFDictation) {
        UIPasteboard.general.string = record.finalText
        AppHaptics.success()
        withAnimation(FlowMotion.respecting(FlowMotion.toastIn)) { toast = "Copied to clipboard" }
        Task {
            try? await Task.sleep(for: .seconds(1.6))
            withAnimation(FlowMotion.respecting(FlowMotion.toastOut)) { toast = nil }
        }
    }

    private func delete(_ record: FFDictation) {
        withAnimation(FlowMotion.respecting(FlowMotion.standard)) { history.delete(record) }
        AppHaptics.tap()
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
