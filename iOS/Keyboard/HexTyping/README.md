# HexTyping: Hex's keyboard engine in Free Flow

Free Flow's keyboard types through Hex's engine (Hex for iPhone, github.com/anomalyco/hex, MIT, see `LICENSE`
here and Settings > About > Acknowledgements). Pinned at commit `052ae25d9447cf07989c53bf9e3c34b4c981383b`.
Copied, not rewritten: every file below is Hex's, byte for byte unless marked "patched", and every patch is
listed. Free Flow's look (KBKeyboardView, KBSuggestionBar, the Wispr-style design in specs/ios-keyboard-spec.md)
is unchanged; no Hex view comes in.

## What it does in Free Flow
- Autocorrect (`AutocorrectEngine` and its extensions): fix on space, return and closing punctuation; the
  quoted typed word on the left and the fix highlighted in the middle; backspace right after a fix puts the
  typed word back and remembers it; never touches contacts, text replacements, the Free Flow Dictionary, your
  own words, digits, URLs, emails, @/#, ALL CAPS, mid-caps, and fields that turn autocorrection off or take
  URLs, emails, numbers or passwords.
- Suggestions and next words (`AutocorrectEngine.suggestions`, `TypingDecoder`): laid out in Free Flow's three
  slots by `KBSuggestionEngine`; your own learned word pairs (`KBNextWords`) still come first.
- Touch: Hex's letter odds (a touch near a key edge goes to the likelier next letter), Adaptive touch
  (`AdaptiveTouch*`: per-key centres learned from your taps, on this iPhone only, in the App Group file
  `adaptive-touch-v2.bin`), Learn how I type (`TypingJournal*`).
- Swipe typing (`SwipeTyping`, `SwipeDecoder*`), driven by `KBSwipeController` on Free Flow's keys.

## Free Flow glue (not from Hex)
- `../KBHexTypist.swift`: what Hex's `FullKeyboardEngine` does around the engine (insert, letter odds, finish a
  word, revert, suggestions, Adaptive touch / journal plumbing), copied from `HEXShared/FullKeyboard/Engine/*`
  onto Free Flow's text target. Deviations: backspace-revert also teaches the word to `LearnedWordsStore`
  (Free Flow's last-round behaviour); no emoji suggestions; no Hex keyboard state machine (Free Flow's
  `KBTyping` keeps shift, caps lock, layers, double-space period, delete repeat and cursor drag).
- `../KBProxyTextTarget.swift`: `KeyboardTextTarget` over `UITextDocumentProxy`, and the field kind.
- `../KBSwipeController.swift`: `SwipeTypingHost` on Free Flow's keys (what Hex's `FullKeyboardEngine+SwipeTyping`
  does with a swipe's readings).
- `../KBTypingSettings.swift`: Hex's App Group switches (Learn how I type, Adaptive touch and its reset) plus
  Free Flow's Swipe typing switch; shared with the app's Settings.
- `HexTypingSupport.swift`: excerpts of Hex files whose rest is Hex's full keyboard UI (marked "Excerpt" with
  the source path), stand-ins for Hex app types the engine names (`KeyboardBridge` points at Free Flow's App
  Group; `KoreanKeyboardExperiment` off), the `SwipeTypingHost` protocol, and `KeyboardLayout(freeFlow:...)`
  which hands the engine Free Flow's drawn keys.

## Patches to Hex files
- `Decoder/HexWordList.swift`, `Decoder/TypingDecoder.swift`, `Decoder/GermanCapitals.swift`,
  `Swipe/SwipeDecoder+Kinematics.swift`: the app-side fallback looks for model files in
  `FreeFlowKeyboard.appex` instead of `HEXKeyboard.appex`.
- `SwipeTyping.swift`: The engine it drives is `any SwipeTypingHost` (Free Flow's keys, `HexTypingSupport.swift`) instead of Hex's `FullKeyboardEngine`; the members it reads keep their Hex names.
- `SwipeTyping.swift`: Caps lock is read from `engine.swipeCapsLock` (Free Flow's shift state) instead of Hex's `ShiftStateMachine`.
- `SwipeTyping.swift`: `SwipeTrailView` takes its colour from Free Flow (`color`) instead of Hex's `FullKeyboardPalette`; Hex's `color(_:)` palette rule is removed.
- `SwipeTyping+NeuralLM.swift`: Removed `SwipeNeuralBlend.repairCandidates` (feeds Hex's RetroactiveWordRepair, part of its full keyboard engine).
- `KeyboardLanguage.swift`: Removed `dictationLanguage(supported:preferred:region:)` (Apple Speech dictation language, unused; Free Flow never uses Apple speech) so `DictationLanguageSwitch` is not needed.
- `CzechTyping.swift`: Removed the `extension FullKeyboardEngine` (layout typing rules of Hex's full keyboard engine, which Free Flow does not use).
- `SmartPunctuation.swift`: Removed `extension DocumentProxyTextTarget` (Hex's proxy wrapper, not used).
- `SmartPunctuation.swift`: Removed the `extension FullKeyboardEngine` (smart quotes inside Hex's full keyboard engine).

## Not adopted
- NeuralLM (Hex's optional neural language model): its code is here (`*+NeuralLM.swift`) but the model is a
  69.5 MB download that adds about 13 MB resident and a 21 MB load spike to a keyboard extension; without the
  model file the engine runs without it, as Hex does before the download.
- Hex's `RetroactiveWordRepair`, its full keyboard views, palette, strip, menus and layouts other than English
  QWERTY.

## Data files (TypingModel/, unchanged from Hex)
en.hextm, en.names, en.valid, en.spellings, en.hxkg (from `ios/HEXKeyboard/TypingModel/`) and
never-suggest.tsv (from `ios/HEXShared/FullKeyboard/`). Sources and licences (Google Books Ngram CC BY 3.0,
SCOWL/VarCon with the WordNet notice, Leipzig Corpora CC BY 4.0, FUTO swipe and How-We-Swipe MIT, LDNOOBW
CC BY 4.0) are in `App/Resources/Licenses/Hex-TypingData-Notices.txt` and Settings > About.

## Files and their Hex sources
- `Autocorrect/AutocorrectEngine+Accents.swift` <- `ios/HEXShared/FullKeyboard/Autocorrect/AutocorrectEngine+Accents.swift` (unchanged)
- `Autocorrect/AutocorrectEngine+Context.swift` <- `ios/HEXShared/FullKeyboard/Autocorrect/AutocorrectEngine+Context.swift` (unchanged)
- `Autocorrect/AutocorrectEngine+Dictionaries.swift` <- `ios/HEXShared/FullKeyboard/Autocorrect/AutocorrectEngine+Dictionaries.swift` (unchanged)
- `Autocorrect/AutocorrectEngine+Distance.swift` <- `ios/HEXShared/FullKeyboard/Autocorrect/AutocorrectEngine+Distance.swift` (unchanged)
- `Autocorrect/AutocorrectEngine+NeuralLM.swift` <- `ios/HEXShared/FullKeyboard/Autocorrect/AutocorrectEngine+NeuralLM.swift` (unchanged)
- `Autocorrect/AutocorrectEngine+OwnWords.swift` <- `ios/HEXShared/FullKeyboard/Autocorrect/AutocorrectEngine+OwnWords.swift` (unchanged)
- `Autocorrect/AutocorrectEngine+Spellings.swift` <- `ios/HEXShared/FullKeyboard/Autocorrect/AutocorrectEngine+Spellings.swift` (unchanged)
- `Autocorrect/AutocorrectEngine+SureFixes.swift` <- `ios/HEXShared/FullKeyboard/Autocorrect/AutocorrectEngine+SureFixes.swift` (unchanged)
- `Autocorrect/AutocorrectEngine+TokenPolicy.swift` <- `ios/HEXShared/FullKeyboard/Autocorrect/AutocorrectEngine+TokenPolicy.swift` (unchanged)
- `Autocorrect/AutocorrectEngine+Vocabulary.swift` <- `ios/HEXShared/FullKeyboard/Autocorrect/AutocorrectEngine+Vocabulary.swift` (unchanged)
- `Autocorrect/AutocorrectEngine.swift` <- `ios/HEXShared/FullKeyboard/Autocorrect/AutocorrectEngine.swift` (unchanged)
- `Autocorrect/LearnedWordsStore.swift` <- `ios/HEXShared/FullKeyboard/Autocorrect/LearnedWordsStore.swift` (unchanged)
- `Autocorrect/SuggestionWorker.swift` <- `ios/HEXShared/FullKeyboard/Engine/SuggestionWorker.swift` (unchanged)
- `Decoder/CompactValidWords.swift` <- `ios/HEXShared/FullKeyboard/CompactValidWords.swift` (unchanged)
- `Decoder/GermanCapitals.swift` <- `ios/HEXShared/FullKeyboard/GermanCapitals.swift` (patched)
- `Decoder/HexWordList.swift` <- `ios/HEXShared/Spelling/HexWordList.swift` (patched)
- `Decoder/OffensiveWords.swift` <- `ios/HEXShared/FullKeyboard/OffensiveWords.swift` (unchanged)
- `Decoder/TextChecking.swift` <- `ios/HEXShared/FullKeyboard/TextChecking.swift` (unchanged)
- `Decoder/TypingDecoder+NeuralLM.swift` <- `ios/HEXShared/FullKeyboard/TypingDecoder+NeuralLM.swift` (unchanged)
- `Decoder/TypingDecoder+Policy.swift` <- `ios/HEXShared/FullKeyboard/TypingDecoder+Policy.swift` (unchanged)
- `Decoder/TypingDecoder.swift` <- `ios/HEXShared/FullKeyboard/TypingDecoder.swift` (patched)
- `Decoder/TypingLMScoring.swift` <- `ios/HEXShared/FullKeyboard/NeuralLM/TypingLMScoring.swift` (unchanged)
- `Decoder/VocabularySpelling.swift` <- `ios/HEXShared/Spelling/VocabularySpelling.swift` (unchanged)
- `Layout/CzechTyping.swift` <- `ios/HEXShared/FullKeyboard/CzechTyping.swift` (patched)
- `Layout/KeyboardFieldKind.swift` <- `ios/HEXShared/FullKeyboard/KeyboardFieldKind.swift` (unchanged)
- `Layout/KeyboardFlicks.swift` <- `ios/HEXShared/FullKeyboard/KeyboardFlicks.swift` (unchanged)
- `Layout/KeyboardLanguage.swift` <- `ios/HEXShared/FullKeyboard/KeyboardLanguage.swift` (patched)
- `Layout/KeyboardLayout+CommaPeriod.swift` <- `ios/HEXShared/FullKeyboard/KeyboardLayout+CommaPeriod.swift` (unchanged)
- `Layout/KeyboardLayout+NumberRow.swift` <- `ios/HEXShared/FullKeyboard/KeyboardLayout+NumberRow.swift` (unchanged)
- `Layout/KeyboardLayout+Split.swift` <- `ios/HEXShared/FullKeyboard/KeyboardLayout+Split.swift` (unchanged)
- `Layout/KeyboardLayout.swift` <- `ios/HEXShared/FullKeyboard/KeyboardLayout.swift` (unchanged)
- `Layout/KeyboardNumberPad.swift` <- `ios/HEXShared/FullKeyboard/KeyboardNumberPad.swift` (unchanged)
- `Layout/KeyboardPadRows.swift` <- `ios/HEXShared/FullKeyboard/KeyboardPadRows.swift` (unchanged)
- `Layout/ShiftStateMachine.swift` <- `ios/HEXShared/FullKeyboard/ShiftStateMachine.swift` (unchanged)
- `Layout/SmartPunctuation.swift` <- `ios/HEXShared/FullKeyboard/SmartPunctuation.swift` (patched)
- `Learning/CustomVocabularySettings.swift` <- `ios/HEXShared/CustomVocabularySettings.swift` (unchanged)
- `Learning/DictationCorrections.swift` <- `ios/HEXShared/DictationCorrections.swift` (unchanged)
- `Learning/DictationEditInference.swift` <- `ios/HEXShared/DictationEditInference.swift` (unchanged)
- `Learning/LanguageLearning.swift` <- `ios/HEXShared/FullKeyboard/LanguageLearning.swift` (unchanged)
- `Learning/TypingJournal.swift` <- `ios/HEXShared/FullKeyboard/TypingJournal.swift` (unchanged)
- `Learning/TypingJournalLearning.swift` <- `ios/HEXShared/FullKeyboard/TypingJournalLearning.swift` (unchanged)
- `Swipe/SwipeDecoder+Gesture.swift` <- `ios/HEXShared/FullKeyboard/SwipeDecoder+Gesture.swift` (unchanged)
- `Swipe/SwipeDecoder+Kinematics.swift` <- `ios/HEXShared/FullKeyboard/SwipeDecoder+Kinematics.swift` (patched)
- `Swipe/SwipeDecoder.swift` <- `ios/HEXShared/FullKeyboard/SwipeDecoder.swift` (unchanged)
- `Swipe/SwipeTyping+NeuralLM.swift` <- `ios/HEXShared/FullKeyboard/SwipeTyping+NeuralLM.swift` (patched)
- `Swipe/SwipeTyping.swift` <- `ios/HEXShared/FullKeyboard/SwipeTyping.swift` (patched)
- `Touch/AdaptiveTouch.swift` <- `ios/HEXShared/FullKeyboard/AdaptiveTouch.swift` (unchanged)
- `Touch/AdaptiveTouchBias.swift` <- `ios/HEXShared/FullKeyboard/AdaptiveTouchBias.swift` (unchanged)
- `Touch/AdaptiveTouchLabels.swift` <- `ios/HEXShared/FullKeyboard/AdaptiveTouchLabels.swift` (unchanged)
