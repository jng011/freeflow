#if DEBUG
import Foundation

/// Deterministic cleanup test set (DEBUG only): pre-pass, backtrack, numbers and the cut-off split. Run by
/// `FFLlamaSelfTest` in the app (launch argument `-FF_CLEANUP_SELFTEST 1`) and by the Mac harness.
/// Each case: raw Parakeet text -> what is inserted with cleanup Off (`FFCleanupPipeline.deterministic`).
enum FFCleanupCases {
    static let deterministic: [(raw: String, expected: String)] = [
        // Fillers (C2: "ah" too) and comma-set "you know".
        ("Um, so I was thinking, uh, we could, you know, move the standup to ten AM if that works.",
         "So I was thinking we could move the standup to 10 AM if that works."),
        ("Ah, I see what you mean. Ah, that's fine.", "I see what you mean. That's fine."),
        ("I went to the store, um.", "I went to the store."),
        ("I I think we we should, uh, ship it on on Thursday.", "I I think we we should ship it on on Thursday."),
        ("what is the capital of australia", "What is the capital of australia"),
        // Numbers with cleanup Off (C2), and the words that must stay words.
        ("We processed twenty thousand records in thirty-five files.", "We processed 20,000 records in 35 files."),
        ("Let's talk on Friday at three hundred and thirty.", "Let's talk on Friday at 3:30."),
        ("Dinner is at seven thirty.", "Dinner is at 7:30."),
        ("It costs forty two dollars and fifty cents plus a three percent fee.", "It costs $42.50 plus a 3% fee."),
        ("One of them is broken and a couple are fine.", "One of them is broken and a couple are fine."),
        ("No one knows which one to pick, I have two options.", "No one knows which one to pick, I have two options."),
        ("I've told you a hundred times.", "I've told you a hundred times."),
        ("It launched in twenty twenty six with twenty one people.", "It launched in 2026 with 21 people."),
        ("The meeting is on the sixteenth at two PM.", "The meeting is on the 16th at 2 PM."),
        ("Set a timer for ten minutes.", "Set a timer for 10 minutes."),
        // Scratch that (C2): only the corrected part goes; an earlier short sentence stays.
        ("Hi Sam. The meeting is at five. Scratch that, six.", "Hi Sam. The meeting is at 6."),
        ("Thanks. Book the flight for Monday, scratch that, Tuesday.", "Thanks. Book the flight for Tuesday."),
        ("Sounds good. Let's meet at the cafe, scratch that, the library.", "Sounds good. Let's meet at the library."),
        ("Okay. Send the report to Mark on Monday, scratch that, send it to Lisa on Tuesday.",
         "Okay. Send it to Lisa on Tuesday."),
        ("Got it. We need four chairs, scratch that.", "Got it."),
        ("I'll pick up the kids at four. Dinner is at seven thirty. Scratch that.", "I'll pick up the kids at 4."),
        ("Let's order pizza tonight. Scratch that. Let's get sushi instead.", "Let's get sushi instead."),
        ("Can you grab milk and eggs? Oh, never mind. Just grab bread.", "Just grab bread."),
        ("Never mind the cost, the new laptop is worth it.", "Never mind the cost, the new laptop is worth it."),
        ("Call Lisa about the report, scratch that, Tom.", "Call Tom about the report."),
        // Cut-off last fragment stays as spoken (no period added).
        ("Sounds good. Let's meet Friday at three in the", "Sounds good. Let's meet Friday at 3 in the"),
    ]

    /// Cut-off split: text -> expected (head, fragment), or nil when the text ends normally.
    static let cutOff: [(text: String, expected: (String, String)?)] = [
        ("Sounds good. Let's meet Friday at three in the.", ("Sounds good.", "Let's meet Friday at three in the")),
        ("Friday at three in the", ("", "Friday at three in the")),
        ("Can you send me the", ("", "Can you send me the")),
        ("I need milk, eggs and", ("", "I need milk, eggs and")),
        ("What are you looking at?", nil),
        ("I'll log in.", nil),
        ("Turn it on.", nil),
        ("That's what it's for.", nil),
    ]

    /// Failures, empty when all pass.
    static func run() -> [String] {
        var failures: [String] = []
        for c in deterministic {
            let got = FFCleanupPipeline.deterministic(c.raw)
            if got != c.expected { failures.append("deterministic: \(c.raw)\n   got: \(got)\n  want: \(c.expected)") }
        }
        for c in cutOff {
            let got = FFCleanupCutOff.split(c.text)
            let ok: Bool
            switch (got, c.expected) {
            case (nil, nil): ok = true
            case let (g?, e?): ok = g.head == e.0 && g.fragment == e.1
            default: ok = false
            }
            if !ok { failures.append("cut-off: \(c.text) -> \(String(describing: got))") }
        }
        return failures
    }

    static var count: Int { deterministic.count + cutOff.count }

    /// S1-mini end-to-end cases (model output is not exact, so these check properties, not strings).
    static let model: [(raw: String, mustEndWith: String?, mustContain: [String], mustNotContain: [String])] = [
        // C2: the cut-off fragment must survive, not become "Friday."
        ("Okay, sounds good. Let's meet on Friday at three in the", "in the", ["Friday", "3"], []),
        ("Um, can you send me the, uh, notes from the", "from the", ["notes"], ["um", "uh"]),
        // Numbers become digits through S1 + normaliser.
        ("We had about twelve hundred signups last week, which is up twenty five percent.", nil, ["1,200", "25%"], []),
        ("The total came to forty two dollars and fifty cents plus a three percent fee.", nil, ["$42.50", "fee"], []),
        // Scratch that handled before the model.
        ("Hi Sam. The meeting is at five. Scratch that, six.", nil, ["Hi Sam", "6"], ["five", "Scratch", "scratch"]),
        // Filler only: empty is fine.
        ("Um, uh, ah.", nil, [], ["Um", "uh"]),
        ("Ah, so the build is green now and we can ship it tomorrow morning.", nil, ["build", "tomorrow"], ["Ah,"]),
    ]
}
#endif
