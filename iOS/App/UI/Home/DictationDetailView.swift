import SwiftUI
import UIKit

/// Sheet for one history item: the text, the original transcript, and where the time went.
struct DictationDetailView: View {
    let record: FFDictation
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: FlowSpacing.s20) {
                    section("Text") {
                        Text(record.finalText)
                            .flowText(.sm)
                            .foregroundStyle(FlowColor.foreground)
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if !record.rawText.isEmpty, record.rawText != record.finalText {
                        section("Original transcript") {
                            Text(record.rawText)
                                .flowText(.sm)
                                .foregroundStyle(FlowColor.foregroundSecondary)
                                .textSelection(.enabled)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    section("Timing") {
                        if let timing = record.timing {
                            TimingRows(rows: timing.rows)
                        } else {
                            Text("No timings for this dictation (recorded before timings existed).")
                                .flowText(.xs)
                                .foregroundStyle(FlowColor.foregroundTertiary)
                        }
                    }
                }
                .padding(FlowSpacing.s20)
            }
            .background(FlowColor.background.ignoresSafeArea())
            .navigationTitle(AppFormat.time(record.date))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .presentationDetents([.medium, .large])
    }

    private func section<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: FlowSpacing.s8) {
            FlowSectionLabel(text: title)
            FlowCard { content().frame(maxWidth: .infinity, alignment: .leading) }
        }
    }
}

/// Label / value rows (monospaced values).
struct TimingRows: View {
    let rows: [(String, String)]

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                HStack(alignment: .firstTextBaseline) {
                    Text(row.0)
                        .flowText(.xs)
                        .foregroundStyle(FlowColor.foregroundSecondary)
                    Spacer(minLength: FlowSpacing.s12)
                    Text(row.1)
                        .font(.system(size: 13, design: .monospaced))
                        .foregroundStyle(FlowColor.foreground)
                        .multilineTextAlignment(.trailing)
                }
            }
        }
    }
}

/// Hidden Settings > Diagnostics: the last 20 timing lines, Small's compute units and self-test.
struct DiagnosticsView: View {
    @State private var lines: [String] = []
    @State private var units: String = "-"
    @State private var selfTest: String?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: FlowSpacing.s20) {
                    VStack(alignment: .leading, spacing: FlowSpacing.s8) {
                        FlowSectionLabel(text: "Parakeet Small compute units")
                        FlowCard {
                            VStack(alignment: .leading, spacing: 8) {
                                TimingRows(rows: [("Chosen on this iPhone", units)])
                                if let selfTest {
                                    Text(selfTest)
                                        .flowText(.xs)
                                        .foregroundStyle(FlowColor.foregroundTertiary)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                                Button("Test the Neural Engine again") {
                                    FFParakeet.shared.resetSmallComputeUnits()
                                    reload()
                                    AppHaptics.success()
                                }
                                .buttonStyle(FlowButtonStyle(.outline, size: .small))
                                Text("Takes effect the next time Small loads.")
                                    .flowText(.xxs)
                                    .foregroundStyle(FlowColor.foregroundTertiary)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                    VStack(alignment: .leading, spacing: FlowSpacing.s8) {
                        FlowSectionLabel(text: "Last \(lines.count) dictations")
                        FlowCard {
                            VStack(alignment: .leading, spacing: 10) {
                                if lines.isEmpty {
                                    Text("No timings yet.").flowText(.xs).foregroundStyle(FlowColor.foregroundTertiary)
                                }
                                ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                                    Text(line)
                                        .font(.system(size: 11, design: .monospaced))
                                        .foregroundStyle(FlowColor.foreground)
                                        .textSelection(.enabled)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        Button("Copy log") {
                            UIPasteboard.general.string = FFTimingLog.recent(FFTimingLog.maxLines).reversed()
                                .joined(separator: "\n")
                            AppHaptics.success()
                        }
                        .buttonStyle(FlowButtonStyle(.secondary, fullWidth: true))
                    }
                }
                .padding(FlowSpacing.s20)
            }
            .background(FlowColor.background.ignoresSafeArea())
            .navigationTitle("Diagnostics")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
            .onAppear(perform: reload)
            .refreshable { reload() }
        }
    }

    private func reload() {
        lines = FFTimingLog.recent(20)
        let parakeet = FFParakeet.shared
        let stored = FFParakeet.storedSmallUnits?.rawValue ?? "not tested yet"
        if parakeet.loadedModel == .small, let loaded = parakeet.loadedUnits {
            units = "\(stored) (loaded: \(loaded.rawValue))"
        } else {
            units = stored
        }
        selfTest = parakeet.lastSelfTest
    }
}
