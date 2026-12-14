import UIKit

// Free Flow support for the Hex typing engine: verbatim excerpts of Hex files whose other contents
// (views, the full keyboard engine) Free Flow does not use, plus the few stand-ins listed in README.md.

// MARK: - Excerpt: HEXShared/FullKeyboard/Engine/FullKeyboardEngine+Revert.swift (extension AutocorrectEngine)
extension AutocorrectEngine {
    /// The latest autocorrection, which the strip offers to revert while the cursor is right
    /// after it, as Apple's keyboard offers its bubble (black box, iOS 27.2): delete takes only
    /// the space or mark after it, and the cursor may come back to it later.
    struct AppliedCorrection: Equatable {
        /// One word the revert puts back as typed (`from`), and what autocorrect made it.
        struct Change: Equatable {
            let from: String
            let to: String
            /// The language the fix was made in, for what the keys learn from reverting it.
            var language: KeyboardLanguage? = nil
            /// True when `from -> to` was a context-dependent `t-1` repair (session-suppressed only).
            var isRetroactiveRevision = false
        }

        /// What you typed ("teh", "well see", "ofthe").
        let original: String
        /// What autocorrect put in its place, without the space or mark after it.
        let corrected: String
        /// The words in `original` that autocorrect changed; the revert keeps each as typed.
        let changes: [Change]
        /// The text before the cursor right after `corrected`.
        let anchor: String

        /// How much of the text before the cursor must read as `anchor`: hosts give a window of
        /// it, which may start elsewhere once the text is long.
        static let anchorTail = 64

        var prefixAnchor: String {
            anchor.hasSuffix(corrected) ? String(anchor.dropLast(corrected.count)) : ""
        }

        /// Whether the cursor is right after `corrected`, with the same text before it.
        func isAtEnd(of before: String?) -> Bool {
            guard let before, before.hasSuffix(corrected) else { return false }
            guard anchor.count >= Self.anchorTail, before.count >= Self.anchorTail else { return before == anchor }
            return before.suffix(Self.anchorTail) == anchor.suffix(Self.anchorTail)
        }

        /// The text in `before` that follows `prefixAnchor`, comparing up to `anchorTail`
        /// characters so long fields with sliding host windows still match; nil elsewhere.
        func suffixAfterPrefix(in before: String) -> Substring? {
            let prefix = prefixAnchor
            if prefix.count < Self.anchorTail {
                guard before.hasPrefix(prefix) else { return nil }
                return before.dropFirst(prefix.count)
            }
            let tail = prefix.suffix(Self.anchorTail)
            guard let range = before.range(of: tail, options: .backwards) else { return nil }
            return before[range.upperBound...]
        }
    }
}

// MARK: - Excerpt: HEXShared/FullKeyboard/Engine/FullKeyboardEngine+HostText.swift (KeyboardTextTarget)

/// The text field the keys type into. `UITextDocumentProxy` in the keyboard; a fake in tests.
@MainActor
protocol KeyboardTextTarget: AnyObject {
    var documentContextBeforeInput: String? { get }
    var documentContextAfterInput: String? { get }
    var hasText: Bool { get }
    var autocapitalizationType: UITextAutocapitalizationType? { get }
    var autocorrectionType: UITextAutocorrectionType? { get }
    var keyboardType: UIKeyboardType? { get }
    var returnKeyType: UIReturnKeyType? { get }
    var enablesReturnKeyAutomatically: Bool? { get }
    var keyboardAppearance: UIKeyboardAppearance? { get }
    var textContentType: UITextContentType? { get }
    var isSecureTextEntry: Bool? { get }
    var smartQuotesType: UITextSmartQuotesType? { get }
    var smartDashesType: UITextSmartDashesType? { get }
    var selectedText: String? { get }
    /// `UITextDocumentProxy.documentIdentifier`: the field, where UIKit names it.
    var documentIdentifier: UUID? { get }
    func insertText(_ text: String)
    func deleteBackward()
    func adjustTextPosition(byCharacterOffset offset: Int)
}

extension KeyboardTextTarget {
    var autocorrectionType: UITextAutocorrectionType? { .default }
    var enablesReturnKeyAutomatically: Bool? { false }
    var textContentType: UITextContentType? { nil }
    var isSecureTextEntry: Bool? { nil }
    var selectedText: String? { nil }
    var documentIdentifier: UUID? { nil }
    func adjustTextPosition(byCharacterOffset offset: Int) {}
}

// MARK: - Excerpt: HEXShared/FullKeyboard/KeyboardStripView.swift (extension KeyboardMetrics)
nonisolated extension KeyboardMetrics {
    /// The suggestion strip is Apple's predictive bar from the top of its suggestion pill down.
    /// Apple's bar is 44 pt from its panel's edge, the pill around a suggested word starts 6 pt
    /// down, and row 1's keycaps start about 8 pt under the bar (51.7 pt down, iPhone 17 Pro,
    /// iOS 27.2). So the strip is 38 pt, then the same 8 pt gap, and row 1 starts 46 pt down.
    /// iOS 26 and later draw about 17 pt of their own panel above a third-party keyboard in some
    /// presentations and nothing in others (Hex, Gboard and SwiftKey alike on an iPhone 17 Pro,
    /// iOS 27.2: Notes has it, a Safari form's first focus doesn't), and a keyboard can't tell
    /// which, so the strip carries its own room above the words. It was 27 pt, the part of
    /// Apple's bar below that band: without the band the words sat 9 pt under the keyboard's top
    /// edge and a chip touched it. Everything the strip shows (suggestions, Undo dictation, the
    /// Full Access hint, the recording bar, the emoji panel's top row) lives in those 38 pt,
    /// centred on the words' line (`stripTextCenter`).
    static let stripBarHeight: CGFloat = 38
    static let stripGap: CGFloat = 8
    /// On the iPhone Duo iOS sets the keyboard in a platter with its own band above, and the
    /// strip is Apple's whole 44 pt bar, right on the keys.
    static let insetStripHeight: CGFloat = 44
    /// The Duo folded and upright: iOS's band there is 8.7 pt and Apple's keycaps start 48.7 pt
    /// below the panel's edge (iOS 27.2), so the strip is 32 pt with the iPhone's 8 pt gap.
    static let coverStripHeight: CGFloat = 32

    /// How far below the strip's top its pills (the Hex key, the recording bar) start: they
    /// centre on the words' line, 6 pt down in the phone's portrait strip, in the Duo's 44 pt
    /// bar 4 pt.
    var stripInset: CGFloat { stripTextCenter - stripPillHeight / 2 }
    /// Apple's pill starts 6 pt below its panel's edge (iOS 27.2, iPhone 17 Pro); Hex's pills
    /// start as far below the keyboard's own top edge, which is the panel's edge whenever iOS
    /// draws nothing above the keyboard.
    static let barPillTop: CGFloat = 6
    /// The pills' height. In the phone's portrait strip, even above and below the words' line
    /// from `barPillTop` down (28 pt), inside the strip. Elsewhere it's the strip less half a
    /// point above and below, at most 36 pt.
    var stripPillHeight: CGFloat {
        if appleBar { return min(Self.appleBubbleHeight, 2 * min(stripTextCenter, stripHeight - stripTextCenter)) }
        guard stripHeight == Self.stripBarHeight else { return min(stripHeight - 1, 36) }
        return 2 * min(stripTextCenter - Self.barPillTop, stripHeight - stripTextCenter)
    }

    /// Where the strip's words, dividers, chips and Hex mark centre. Apple's words sit midway
    /// between the panel's edge and row 1's keycaps (25.3 pt down, keycaps at 52 pt, iPhone 17
    /// Pro, iOS 27.2), so in the phone's portrait strip they're 26 pt above row 1, 20 pt below
    /// the keyboard's top edge. Elsewhere the strip is Apple's bar and they centre in it.
    static let barTextAboveKeys: CGFloat = 26
    var stripTextCenter: CGFloat {
        if appleBar { return stripHeight - Self.appleBarTextAboveBottom }
        return stripHeight == Self.stripBarHeight ? stripHeight + stripBottom - Self.barTextAboveKeys : stripHeight / 2
    }
    /// A suggestion's chip (an autocorrection, a pressed word, a revert) and the dividers: in
    /// the phone's portrait strip a small chip around the word, 18 pt, even above and below the
    /// words' line (not Apple's slot-wide 38 pt pill). Elsewhere the pill height.
    static let barChipHeight: CGFloat = 18
    var stripChipHeight: CGFloat {
        !appleBar && stripHeight == Self.stripBarHeight ? Self.barChipHeight : stripPillHeight
    }

    /// Apple's prediction bar, measured beside Hex on iOS 26.5 and 27.2 (iPhone 17 Pro, Air, 17 Pro
    /// Max and SE, upright and turned, light and dark, black box): 44 pt from the keyboard's top
    /// edge on every iPhone, row 1's keycaps 8 pt under it upright and 6 pt turned. Its words, its
    /// dividers and the bubble behind a pending autocorrection all centre 25 pt down (19 pt above
    /// the bar's bottom); the bubble fills its cell from 6 pt down to the bar's bottom, a 38 pt
    /// capsule, and the dividers are 1 × 24 pt, hidden beside the bubble.
    static let appleBarHeight: CGFloat = 44
    static let appleBarTurnedGap: CGFloat = 6
    static let appleBarTextAboveBottom: CGFloat = 19
    static let appleBubbleHeight: CGFloat = 38
    /// Apple's bar leads with a 59 pt cell for its writing tools icon, then a divider, then three
    /// equal cells (iPhone 17 Pro Max, iOS 27.2.1, a TestFlight tester's screenshot; the simulator
    /// shows no icon). Hex's key takes that cell at its own end of the bar.
    static let appleIconCellWidth: CGFloat = 59
    /// Hex's key in Apple's 59 pt cell: a 48 × 34 pt capsule with a 4 pt buffer beside the words.
    static let barHexKeyWidth: CGFloat = 48
    static let barHexKeyHeight: CGFloat = 34
    static let stripHexDeadBuffer: CGFloat = 4
    /// Apple's bar was measured on iOS 26 and 27 (`KeyboardLanguage.systemMajorVersion`); iOS 18
    /// is unmeasured (no simulator runtime) and keeps the 38 pt strip it always had.
    static var appleBarIsMeasured: Bool { KeyboardLanguage.systemMajorVersion >= 26 }

    /// These metrics with Apple's prediction bar for a strip: 44 pt, then 8 pt to row 1 upright or
    /// 6 pt turned. Upright the keyboard grows 6 pt upward (rows stay put) and its top edge is
    /// Apple's; turned it was already Apple's height (42 + 8 pt), and only the strip changes.
    func withAppleBar(turned: Bool) -> KeyboardMetrics {
        var m = rebuilt(stripHeight: Self.appleBarHeight, stripBottom: turned ? Self.appleBarTurnedGap : Self.stripGap)
        m.appleBar = true
        return m
    }
    /// The tallest band of the strip that is even above and below the words' line, from the
    /// strip's top: what fills the strip (the Full Access hint, the emoji panel's top row, the
    /// emoji search field) centres in it, so it sits on the line too. The whole strip where the
    /// words centre in it.
    var stripLineBand: (top: CGFloat, height: CGFloat) {
        let half = min(stripTextCenter, stripHeight - stripTextCenter)
        return (stripTextCenter - half, 2 * half)
    }
}

// MARK: - Stand-ins (Free Flow)

/// Stand-in for Hex's `KeyboardBridge` (HEXShared/KeyboardBridge.swift): only the App Group the typing
/// engine stores its learning in, which in Free Flow is Free Flow's group.
@MainActor
struct KeyboardBridge {
    nonisolated static let appGroup = "group.com.jaydenghiyam.FreeFlow"
    nonisolated(unsafe) static let sharedDefaults: UserDefaults? = UserDefaults(suiteName: appGroup)

    nonisolated static func defaults(suiteName: String) -> UserDefaults? {
        suiteName == appGroup ? sharedDefaults : UserDefaults(suiteName: suiteName)
    }
}

/// Stand-in for Hex's Labs switch (HEXShared/FullKeyboard/FullKeyboardSettings.swift): Free Flow has no
/// Korean keyboard.
enum KoreanKeyboardExperiment {
    static var isEnabled: Bool { false }
}

// MARK: - Swipe typing's host (Free Flow)

/// A touch as Hex's `SwipeTyping` reads it (the parts of `FullKeyboardEngine.ActiveTouch` it uses).
struct SwipeHostTouch {
    var committed = false
    var key: KeyboardKey
    var flick: Int? = nil
}

/// What Hex's `SwipeTyping` reads from the keys it runs on. Hex's `FullKeyboardEngine` provides these;
/// in Free Flow the keyboard view's swipe controller does (`KBSwipeController`). Names are Hex's.
@MainActor
protocol SwipeTypingHost: AnyObject {
    var layout: KeyboardLayout { get }
    var autocorrect: AutocorrectEngine { get }
    var allowsSwipes: Bool { get }
    var touches: [Int: SwipeHostTouch] { get }
    var isMidTappedWord: Bool { get }
    var activeAccentMenu: Int? { get }
    var swipeKeys: TypingDecoder.Keys { get }
    var swipeLeftContext: String { get }
    var swipePreviousWord: String? { get }
    var swipeStartsSentence: Bool { get }
    var swipeCapsLock: Bool { get }
    var isUppercase: Bool { get }
    var typingLog: AnyObject? { get }
    func swipeNeuralSnapshot(leftContext: String) -> TypingLMSnapshot?
    func swipeReadsAsName(_ word: String) -> Bool
    func beginSwipe(touchID id: Int)
    func showSwipePreview(_ words: [String])
    func commitRescuedSwipeTap(id: Int, at point: CGPoint)
    func endSwipe(
        typing words: [String], points: Int, decodeTime: TimeInterval?, topScore: Double?, margin: Double?,
        scoredCandidates: [SwipeDecoder.Candidate], leftContext: String?, neuralDiagnostic: SwipeNeuralBlend.Diagnostic?
    )
}

extension SwipeTypingHost {
    func endSwipe(typing words: [String], points: Int, decodeTime: TimeInterval?) {
        endSwipe(typing: words, points: points, decodeTime: decodeTime, topScore: nil, margin: nil,
                 scoredCandidates: [], leftContext: nil, neuralDiagnostic: nil)
    }
    func endSwipe(
        typing words: [String], points: Int, decodeTime: TimeInterval?, topScore: Double?, margin: Double?,
        scoredCandidates: [SwipeDecoder.Candidate], leftContext: String?
    ) {
        endSwipe(typing: words, points: points, decodeTime: decodeTime, topScore: topScore, margin: margin,
                 scoredCandidates: scoredCandidates, leftContext: leftContext, neuralDiagnostic: nil)
    }
}

// MARK: - Free Flow: its letters page as Hex's engine reads it (stand-in, not from Hex)

/// One of Free Flow's keys as `KBKeyLayout` draws it, for `KeyboardLayout(freeFlow:)`.
nonisolated struct FreeFlowKeyFrame: Equatable, Sendable {
    var kind: KeyKind
    var row: Int
    var frame: CGRect
}

nonisolated extension KeyboardLayout {
    /// Free Flow's own keys (`KBKeyLayout`, Wispr-style geometry) for Hex's decoder, letter odds,
    /// Adaptive touch and swipe. Hit frames tile the key area as Free Flow's hit test reads it
    /// (`KBKeyboardView.keyIndex`): a row's band runs to the middle of the gap below it (the
    /// top row from above the keys, the bottom row to below them), and a key's to the middle of
    /// the gap beside it, the end keys to the edge.
    init(
        freeFlow keys: [FreeFlowKeyFrame], width: CGFloat, inset: CGFloat, side: CGFloat, gap: CGFloat,
        rowGap: CGFloat, keyHeight: CGFloat, landscape: Bool, field: KeyboardFieldKind
    ) {
        self.width = width
        self.orientation = landscape ? .landscape : .portrait
        self.layer = .letters
        self.field = field
        self.showsGlobe = false
        self.showsEmoji = false
        self.horizontalInset = max(0, inset)
        self.language = .english
        self.letters = KeyboardLanguage.english.offered(nil)
        self.posture = .phone
        self.joinsUnfoldedKeyboard = false
        self.dvorakPunctuation = false
        self.commaPeriodKeys = false
        self.noCommaKey = false
        self.hexPlacement = .stripTrailing
        self.metrics = KeyboardMetrics(
            side: side, gap: gap, rowGap: rowGap, keyHeight: keyHeight, stripTop: 0, stripHeight: 0, stripBottom: 0,
            keysTop: 0, keysBottom: 0, cornerRadius: KeyboardMetrics.keyCornerRadius
        )
        self.split = nil
        self.padLetterWidth = nil
        let rows = Set(keys.map(\.row)).sorted()
        var built: [KeyboardKey] = []
        for (r, row) in rows.enumerated() {
            let inRow = keys.filter { $0.row == row }.sorted { $0.frame.minX < $1.frame.minX }
            guard let any = inRow.first else { continue }
            let top: CGFloat = r == 0 ? -200 : any.frame.minY - rowGap / 2
            let bottom: CGFloat = r == rows.count - 1 ? any.frame.maxY + 200 : any.frame.maxY + rowGap / 2
            for (i, key) in inRow.enumerated() {
                let left = i == 0 ? -200 : (inRow[i - 1].frame.maxX + key.frame.minX) / 2
                let right = i == inRow.count - 1 ? width + 200 : (key.frame.maxX + inRow[i + 1].frame.minX) / 2
                let label: String = if case .character(let c) = key.kind { c } else { "" }
                built.append(KeyboardKey(
                    kind: key.kind, row: row, frame: key.frame,
                    hitFrame: CGRect(x: left, y: top, width: right - left, height: bottom - top),
                    gapHitFrame: nil, label: label, shifted: nil, flick: nil))
            }
        }
        self.keys = built
    }
}
