import SwiftUI
import UIKit

/// History + stats for the app UI. Reloads on the historyChanged Darwin note so cold-path
/// dictations written by the keyboard show up live.
@MainActor
final class AppHistoryModel: ObservableObject {
    static let shared = AppHistoryModel()

    @Published private(set) var records: [FFDictation] = []
    @Published private(set) var stats: FFStats = .zero

    private var observation: FFDarwinObservation?
    private var foregroundToken: NSObjectProtocol?

    private init() {
        reload()
        observation = FFDarwin.observe(FFConstants.Note.historyChanged) { [weak self] in
            self?.reload()
        }
        foregroundToken = NotificationCenter.default.addObserver(
            forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.reload() }
        }
    }

    private var loadGeneration = 0

    /// Reads the whole history off the main thread (it is never capped, so it can be a few MB).
    func reload() {
        loadGeneration += 1
        let generation = loadGeneration
        Task.detached(priority: .userInitiated) {
            let loaded = FFHistoryStore.shared.load()
            let stats = FFHistoryStore.stats(for: loaded)
            await MainActor.run {
                let model = AppHistoryModel.shared
                guard generation == model.loadGeneration else { return }
                model.records = loaded
                model.stats = stats
            }
        }
    }

    func delete(_ record: FFDictation) {
        loadGeneration += 1
        records.removeAll { $0.id == record.id }
        stats = FFHistoryStore.stats(for: records)
        FFHistoryStore.shared.delete(id: record.id)
    }

    func clear() {
        loadGeneration += 1
        records = []
        stats = .zero
        FFHistoryStore.shared.clear()
        // "Clear history" also resets this iPhone's stats (Settings says so); other devices keep theirs.
        DispatchQueue.global(qos: .utility).async { FFStatsStore.shared.resetLocal() }
    }
}

/// Dictionary entries for the app UI, live on dictionaryChanged.
@MainActor
final class AppDictionaryModel: ObservableObject {
    static let shared = AppDictionaryModel()

    @Published private(set) var entries: [FFDictionaryEntry] = []
    private var observation: FFDarwinObservation?

    private init() {
        reload()
        observation = FFDarwin.observe(FFConstants.Note.dictionaryChanged) { [weak self] in
            self?.reload()
        }
    }

    func reload() { entries = FFDictionaryStore.shared.load() }

    func save(phrase: String, replacement: String?, editing: FFDictionaryEntry?) {
        let trimmed = phrase.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let rep = replacement?.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanRep = (rep?.isEmpty ?? true) ? nil : rep
        if var entry = editing {
            entry.phrase = trimmed
            entry.replacement = cleanRep
            FFDictionaryStore.shared.update(entry)
        } else {
            FFDictionaryStore.shared.add(phrase: trimmed, replacement: cleanRep)
        }
        reload()
    }

    func delete(_ entry: FFDictionaryEntry) {
        entries.removeAll { $0.id == entry.id }
        FFDictionaryStore.shared.delete(id: entry.id)
    }
}

/// Settings mirror so SwiftUI can bind to the group-defaults values.
@MainActor
final class AppSettingsModel: ObservableObject {
    static let shared = AppSettingsModel()

    @Published var sessionMinutes: Int { didSet { if FFSettings.sessionMinutes != sessionMinutes { FFSettings.sessionMinutes = sessionMinutes } } }
    @Published var cleanupEnabled: Bool { didSet { if FFSettings.cleanupEnabled != cleanupEnabled { FFSettings.cleanupEnabled = cleanupEnabled } } }
    @Published var soundsEnabled: Bool { didSet { if FFSettings.soundsEnabled != soundsEnabled { FFSettings.soundsEnabled = soundsEnabled } } }
    @Published var onboardingDone: Bool { didSet { if FFSettings.onboardingDone != onboardingDone { FFSettings.onboardingDone = onboardingDone } } }

    private var observation: FFDarwinObservation?

    private init() {
        sessionMinutes = FFSettings.sessionMinutes
        cleanupEnabled = FFSettings.cleanupEnabled
        soundsEnabled = FFSettings.soundsEnabled
        onboardingDone = FFSettings.onboardingDone
        // The keyboard (or another writer) may change settings; pick them up live.
        observation = FFDarwin.observe(FFConstants.Note.settingsChanged) { [weak self] in
            self?.reload()
        }
    }

    /// Re-reads the group defaults. Assigning only on change keeps didSet from echoing a write.
    func reload() {
        if sessionMinutes != FFSettings.sessionMinutes { sessionMinutes = FFSettings.sessionMinutes }
        if cleanupEnabled != FFSettings.cleanupEnabled { cleanupEnabled = FFSettings.cleanupEnabled }
        if soundsEnabled != FFSettings.soundsEnabled { soundsEnabled = FFSettings.soundsEnabled }
        if onboardingDone != FFSettings.onboardingDone { onboardingDone = FFSettings.onboardingDone }
    }
}

/// Keyboard setup status from the flags the keyboard writes to the App Group each time it appears
/// (FFConstants.Keys.keyboardSeen / keyboardFullAccess). A keyboard without Full Access can't write the
/// group, so "never seen" also covers "added but Full Access off".
@MainActor
final class KeyboardStatusModel: ObservableObject {
    static let shared = KeyboardStatusModel()

    enum Status: Equatable {
        case notSetUp  // never seen with Full Access (not added, or added without Full Access)
        case noFullAccess  // seen before, Full Access since turned off
        case ready
    }

    @Published private(set) var status: Status = .notSetUp
    @Published private(set) var lastSeen: Date?

    private var tokens: [NSObjectProtocol] = []

    private init() {
        reload()
        tokens.append(
            NotificationCenter.default.addObserver(
                forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main
            ) { _ in
                MainActor.assumeIsolated { KeyboardStatusModel.shared.reload() }
            })
    }

    func reload() {
        let d = FFGroup.defaults
        let seen = d.bool(forKey: FFConstants.Keys.keyboardSeen)
        let full = d.bool(forKey: FFConstants.Keys.keyboardFullAccess)
        let next: Status = !seen ? .notSetUp : (full ? .ready : .noFullAccess)
        if next != status { status = next }
        let t = d.double(forKey: FFConstants.Keys.keyboardLastSeen)
        let seenAt = t > 0 ? Date(timeIntervalSince1970: t) : nil
        if seenAt != lastSeen { lastSeen = seenAt }
    }

    var title: String {
        switch status {
        case .ready: return "Keyboard ready"
        case .noFullAccess: return "Full Access is off"
        case .notSetUp: return "Keyboard not set up"
        }
    }

    var detail: String {
        switch status {
        case .ready: return "Free Flow keyboard is added with Full Access."
        case .noFullAccess: return "Turn on Allow Full Access in Settings > Free Flow > Keyboards so the keyboard can reach the Free Flow app."
        case .notSetUp: return "Add Free Flow in Settings > Free Flow > Keyboards and turn on Allow Full Access, then open it once in any app."
        }
    }
}

/// Light haptic helpers.
@MainActor
enum AppHaptics {
    static func start() { UIImpactFeedbackGenerator(style: .medium).impactOccurred() }
    static func stop() { UIImpactFeedbackGenerator(style: .light).impactOccurred() }
    static func success() { UINotificationFeedbackGenerator().notificationOccurred(.success) }
    static func warning() { UINotificationFeedbackGenerator().notificationOccurred(.warning) }
    static func tap() { UISelectionFeedbackGenerator().selectionChanged() }
}

enum AppFormat {
    /// Under 1,000 plain; then one decimal with K or M ("375.5K"), like the Mac aside.
    static func compact(_ value: Int) -> String {
        switch abs(value) {
        case ..<1000: return "\(value)"
        case ..<1_000_000: return String(format: "%.1fK", Double(value) / 1000)
        default: return String(format: "%.1fM", Double(value) / 1_000_000)
        }
    }

    static func time(_ date: Date) -> String {
        let f = DateFormatter()
        f.dateFormat = "h:mma"
        f.amSymbol = "am"
        f.pmSymbol = "pm"
        return f.string(from: date)
    }

    /// "TODAY", "YESTERDAY" or "OCTOBER 6, 2026" section headers.
    static func dayHeader(_ date: Date, calendar: Calendar = .current) -> String {
        if calendar.isDateInToday(date) { return "Today" }
        if calendar.isDateInYesterday(date) { return "Yesterday" }
        let f = DateFormatter()
        f.dateFormat = "MMMM d, yyyy"
        return f.string(from: date)
    }

    static var appVersion: String {
        let info = Bundle.main.infoDictionary
        let v = info?["CFBundleShortVersionString"] as? String ?? "1.0"
        let b = info?["CFBundleVersion"] as? String ?? "1"
        return "\(v) (\(b))"
    }
}

/// Uppercase tracked section label ("TODAY"), Mac label style.
struct FlowSectionLabel: View {
    let text: String
    var body: some View {
        Text(text)
            .flowText(.label)
            .foregroundStyle(FlowColor.foregroundTertiary)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// Serif page title with an optional italic tail: "Your *dictionary*".
struct FlowPageTitle: View {
    let lead: String
    var italic: String? = nil
    var size: CGFloat = 36

    var body: some View {
        Group {
            if let italic {
                Text("\(Text(lead).font(FlowFont.serif(size)))\(Text(italic).font(FlowFont.serif(size, italic: true)))")
            } else {
                Text(lead).font(FlowFont.serif(size))
            }
        }
        .tracking(-size * 0.03)
        .foregroundStyle(FlowColor.foreground)
        .frame(maxWidth: .infinity, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
    }
}
