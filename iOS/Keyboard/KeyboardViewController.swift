import UIKit
import os

/// The keyboard's root view: adopts UIInputViewAudioFeedback so `playInputClick()` works.
final class KBInputView: UIInputView, UIInputViewAudioFeedback {
    var enableInputClicksWhenVisible: Bool { true }
}

/// Free Flow keyboard (specs/ios-keyboard-spec.md): a full QWERTY keyboard under a top bar with the
/// menu (left) and the Start capsule / mic circle (right). Dictation hides the keys and shows the
/// waveform stage. Height is constant across states.
///
/// Dictation runs through KBDictation, a thin client of the app's Flow session (the app holds the mic
/// and Parakeet). With no session, Start bounces into the app to start one and the dictation is picked
/// up again when the user swipes back.
final class KeyboardViewController: UIInputViewController, KBKeyboardViewDelegate {
    private let dictation = KBDictation()
    private lazy var typing = KBTyping(host: self)
    private lazy var swipes = KBSwipeController(typing: typing)
    private let grammar = KBGrammar()
    /// The letters page the typing engine reads touches against (rebuilt when the width or the globe changes).
    private var engineLayoutKey: (KBMetrics, Bool)?
    private let accentStrip = KBAccentStripView()
    private var statsPanel: KBStatsPanel?
    private var keyHapticsOn = true
    #if DEBUG
    /// DEBUG only (K4 screenshots): a state forced by typing "ffstate:<name>" into the host field.
    private var debugState: String?
    private var debugLevelTimer: Timer?
    #endif

    private let keyboard = KBKeyboardView()
    private let popup = KBKeyPopupView()
    private let menuButton = KBMenuButton()
    private let cancelButton = KBCircleButton(kind: .cancel)
    private let warningButton = KBCircleButton(kind: .warning)
    private let actionButton = KBActionButton()
    private let dividerA = UIView()
    private let dividerB = UIView()
    /// Divider visibility from the keyboard state, before the suggestion pill hides its neighbours.
    private var baseDividers = (false, false)
    private var suggestionDivider = false
    private let slotLabel = UILabel()
    private let suggestionBar = KBSuggestionBar()
    private let suggestions = KBSuggestionEngine()
    private var suggestionResult = KBSuggestionEngine.Result.empty
    private var suggestionTimer: Timer?
    private var dictionaryLoading = false
    private let unavailableRow = KBUnavailableRow()
    private let waveform = KBWaveformView()
    private let line1 = UILabel()
    private let line2 = UILabel()
    private let stageTap = UIView()
    private let fullAccessCard = KBFullAccessCard()
    private var menu: KBMenuOverlay?

    private var heightConstraint: NSLayoutConstraint?
    private var metrics = KBMetrics(width: 402)

    private var observations: [FFDarwinObservation] = []
    private var sessionTimer: Timer?
    private var loadingTimer: Timer?
    private var hostObservers: [NSObjectProtocol] = []

    private var keyHaptics: UIImpactFeedbackGenerator?
    private var actionHaptics: UIImpactFeedbackGenerator?
    private var errorHaptics: UINotificationFeedbackGenerator?

    private var pressMode: KBActionButton.Mode?
    private var pressStartedDictation = false
    private var pressBegan = Date.distantPast
    private var cardDismissed = false
    private var lastSessionAlive = false
    private var lastAnnouncedPhase: KBDictation.Phase?
    private var slotKind: SlotKind = .none

    private enum SlotKind { case none, inserted, wide, error }

    /// A press this long is hold-to-talk (stop on release); shorter is a tap (keeps listening). 0.30 s caught
    /// ordinary deliberate taps on a real iPhone and stopped them ~0.8 s in, before a word was said.
    static let holdThreshold: TimeInterval = 0.6
    /// Hold-to-talk also needs this much actual listening before a release stops it, unless the press was
    /// very long: the mic takes ~0.5 s to open, so a release before that is a tap, not the end of speech.
    static let holdMinimumListening: TimeInterval = 0.5
    static let holdAlwaysStops: TimeInterval = 1.5

    /// Whether releasing the mic press now ends hold-to-talk.
    private var releaseEndsHold: Bool {
        let held = Date().timeIntervalSince(pressBegan)
        guard held >= Self.holdThreshold else { return false }
        return held >= Self.holdAlwaysStops || dictation.listeningSeconds >= Self.holdMinimumListening
    }
    private let lifecycleLog = Logger(subsystem: FFConstants.logSubsystem, category: "KBLifecycle")
    private lazy var instanceTag = String(UInt(bitPattern: ObjectIdentifier(self).hashValue) & 0xFFFF, radix: 16)

    // MARK: Lifecycle

    /// Launch cost (H7): loadView -> first viewDidAppear, and the typing engine's cold build, in the log and as
    /// signposts (Instruments > os_signpost, subsystem FFConstants.logSubsystem, category KBLaunch).
    private static let launchSignposter = OSSignposter(subsystem: FFConstants.logSubsystem, category: "KBLaunch")
    private var launchStart: CFTimeInterval = 0
    private var launchInterval: OSSignpostIntervalState?

    override func loadView() {
        launchStart = CACurrentMediaTime()
        launchInterval = Self.launchSignposter.beginInterval("keyboard launch")
        let v = KBInputView(
            frame: CGRect(x: 0, y: 0, width: 402, height: KBMetrics.portraitHeight), inputViewStyle: .default)
        v.allowsSelfSizing = false
        view = v
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        lifecycleLog.info("[\(self.instanceTag, privacy: .public)] viewDidLoad")
        FlowFonts.registerAll()
        view.backgroundColor = FlowColor.kbBackground
        let height = view.heightAnchor.constraint(equalToConstant: KBMetrics.portraitHeight)
        height.priority = .init(999)
        height.isActive = true
        heightConstraint = height
        buildViews()

        let typingStart = CACurrentMediaTime()
        Self.launchSignposter.withIntervalSignpost("typing engine") { _ = typing }
        lifecycleLog.info("[\(self.instanceTag, privacy: .public)] typing engine ready in \(Int((CACurrentMediaTime() - typingStart) * 1000)) ms")
        typing.onChange = { [weak self] in self?.updateKeyboard() }
        typing.onEdit = { [weak self] in
            self?.scheduleSuggestions()
            #if DEBUG
            self?.checkDebugState()
            #endif
        }
        typing.onWordFinished = { [weak self] previous, word in self?.learnBigram(previous, word) }
        swipes.onSuggestionsChanged = { [weak self] in self?.scheduleSuggestions() }
        swipes.lettersShown = { [weak self] in
            guard let self else { return false }
            return self.typing.layer == .letters && !self.keyboard.isHidden
        }
        if let trail = swipes.trailView {
            trail.isUserInteractionEnabled = false
            trail.frame = keyboard.bounds
            trail.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            keyboard.addSubview(trail)
        }
        grammar.onSystemResult = { [weak self] in self?.scheduleSuggestions() }
        suggestionBar.onTap = { [weak self] index in self?.suggestionTapped(index) }
        dictation.onPhase = { [weak self] phase in self?.phaseChanged(phase) }
        dictation.onLevel = { [weak self] level in self?.waveform.push(level) }
        dictation.insert = { [weak self] text in self?.insertDictated(text) }
        dictation.openURL = { [weak self] url in self?.openURL(url) }
        dictation.onAvailabilityChanged = { [weak self] in self?.render() }
        // AUDIO: the keyboard's own web mic (hidden 1x1 web view), created only once it can be used.
        dictation.setMicHost(view)

        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (self: KeyboardViewController, _) in
            self.applyAppearance()
        }
        registerForTraitChanges([UITraitVerticalSizeClass.self]) { (self: KeyboardViewController, _) in
            self.view.setNeedsLayout()
        }
        // Returning to the same host may not fire viewWillAppear; take over a bounced segment then too.
        for name in [Notification.Name.NSExtensionHostDidBecomeActive, .NSExtensionHostWillEnterForeground] {
            hostObservers.append(
                NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.hostBecameActive() }
                })
        }
        // iOS keeps the controller alive (no viewWillDisappear) while its host sits in the background: stop the 1 Hz
        // poll then (two TCC lookups a second for nothing); it restarts when the host is back.
        hostObservers.append(
            NotificationCenter.default.addObserver(forName: .NSExtensionHostDidEnterBackground, object: nil, queue: .main) {
                [weak self] _ in
                MainActor.assumeIsolated {
                    self?.sessionTimer?.invalidate()
                    self?.sessionTimer = nil
                }
            })
        render()
    }

    private func hostBecameActive() {
        guard viewIfLoaded?.window != nil else { return }
        if !observations.isEmpty, sessionTimer == nil { startSessionTimer() }
        refreshFullAccess()
        if hasFullAccess { dictation.resume() }
    }

    /// Between viewWillAppear and viewDidAppear (the window may not be set yet).
    private var isAppearing = false

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        lifecycleLog.info("[\(self.instanceTag, privacy: .public)] viewWillAppear")
        isAppearing = true
        defer { isAppearing = false }
        applyAppearance()
        reloadTypingSettings()
        typing.reset()
        refreshFullAccess()
        refreshSession()
        startObserving()
        prepareHaptics()
        // Cues play in their own mixable playback session, never during a capture: see FFSound.ownsChimeSession.
        FFSound.shared.ownsChimeSession = true
        if FFSettings.soundsEnabled, hasFullAccess { FFSound.shared.preload() }
        if hasFullAccess { dictation.resume() }
        loadSuggestionSources()
        render()
        scheduleSuggestions()
    }

    /// `needsInputModeSwitchKey` is only valid once the keyboard is connected to its host (reading it earlier logs
    /// a UIKit warning and may answer wrong). It is read once per appearance, in viewDidAppear, and cached; before
    /// the first appearance there is no globe (the Face ID iPhones this targets show the system globe below the
    /// keyboard; a Home-button iPhone gets it one frame later).
    private var cachedNeedsGlobe = false
    private var showGlobe: Bool { cachedNeedsGlobe }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        lifecycleLog.info("[\(self.instanceTag, privacy: .public)] viewDidAppear \(self.view.bounds.debugDescription, privacy: .public)")
        cachedNeedsGlobe = needsInputModeSwitchKey
        updateKeyboard()
        if let interval = launchInterval {
            Self.launchSignposter.endInterval("keyboard launch", interval)
            launchInterval = nil
            lifecycleLog.info("[\(self.instanceTag, privacy: .public)] first appear \(Int((CACurrentMediaTime() - self.launchStart) * 1000)) ms after loadView")
        }
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        lifecycleLog.info("[\(self.instanceTag, privacy: .public)] viewWillDisappear")
        dictation.keyboardWillDisappear()
        if hasFullAccess { FFSessionIPC.setKeyboardVisible(false) }
        stopObserving()
        keyboard.cancelTracking()
        typing.stopDelete()
        swipes.cancelAll()
        typing.hex.adaptiveTouch?.save()
        typing.hex.journal?.flush()
        closeMenu()
        accentStrip.hide()
        suggestions.nextWords.save()
        suggestionTimer?.invalidate()
        suggestionTimer = nil
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        lifecycleLog.info("[\(self.instanceTag, privacy: .public)] viewDidDisappear")
    }

    deinit {
        let tag = String(UInt(bitPattern: ObjectIdentifier(self).hashValue) & 0xFFFF, radix: 16)
        Logger(subsystem: FFConstants.logSubsystem, category: "KBLifecycle").info("[\(tag, privacy: .public)] deinit")
    }

    override func viewWillLayoutSubviews() {
        super.viewWillLayoutSubviews()
        let landscape = traitCollection.verticalSizeClass == .compact
        let h = landscape ? KBMetrics.landscapeHeight : KBMetrics.portraitHeight
        if heightConstraint?.constant != h { heightConstraint?.constant = h }
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        let insets = view.safeAreaInsets
        let next = KBMetrics(
            width: view.bounds.width, insetLeft: insets.left, insetRight: insets.right,
            landscape: traitCollection.verticalSizeClass == .compact)
        metrics = next
        layoutViews()
        updateKeyboard()
    }

    override func textDidChange(_ textInput: (any UITextInput)?) {
        super.textDidChange(textInput)
        applyAppearance()
        typing.syncWithHost()
        #if DEBUG
        checkDebugState()
        #endif
        typing.evaluateAutoCap(notify: false)
        updateKeyboard()
        scheduleSuggestions()
    }

    override func selectionDidChange(_ textInput: (any UITextInput)?) {
        super.selectionDidChange(textInput)
        typing.syncWithHost()
        typing.evaluateAutoCap(notify: false)
        updateKeyboard()
        scheduleSuggestions()
    }

    // MARK: Build

    private func buildViews() {
        keyboard.delegate = self
        keyboard.globeKey.addTarget(self, action: #selector(handleInputModeList(from:with:)), for: .allTouchEvents)
        view.addSubview(keyboard)

        for d in [dividerA, dividerB] {
            d.backgroundColor = FlowColor.kbDivider
            d.isUserInteractionEnabled = false
            view.addSubview(d)
        }

        suggestionBar.isHidden = true
        view.addSubview(suggestionBar)

        slotLabel.font = FlowFonts.uiFont(.sans, size: 13, weight: 500)
        slotLabel.textAlignment = .center
        slotLabel.adjustsFontSizeToFitWidth = true
        slotLabel.minimumScaleFactor = 0.75
        slotLabel.isUserInteractionEnabled = false
        view.addSubview(slotLabel)

        unavailableRow.action.addTarget(self, action: #selector(unavailableActionTapped), for: .touchUpInside)
        view.addSubview(unavailableRow)

        view.addSubview(waveform)
        for l in [line1, line2] {
            l.font = FlowFonts.uiFont(.sans, size: 16, weight: 500)
            l.textAlignment = .center
            l.adjustsFontSizeToFitWidth = true
            l.minimumScaleFactor = 0.8
            l.isUserInteractionEnabled = false
            view.addSubview(l)
        }
        stageTap.backgroundColor = .clear
        stageTap.addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(stageTapped)))
        stageTap.isAccessibilityElement = true
        stageTap.accessibilityTraits = .updatesFrequently
        stageTap.accessibilityCustomActions = [
            UIAccessibilityCustomAction(name: "Finish and insert") { [weak self] _ in
                self?.finishDictation()
                return true
            }
        ]
        view.addSubview(stageTap)

        menuButton.addTarget(self, action: #selector(menuTapped), for: .touchUpInside)
        view.addSubview(menuButton)
        cancelButton.addTarget(self, action: #selector(cancelTapped), for: .touchUpInside)
        view.addSubview(cancelButton)
        warningButton.addTarget(self, action: #selector(warningTapped), for: .touchUpInside)
        view.addSubview(warningButton)

        actionButton.addTarget(self, action: #selector(actionDown), for: .touchDown)
        actionButton.addTarget(self, action: #selector(actionUpInside), for: .touchUpInside)
        actionButton.addTarget(self, action: #selector(actionUpOutside), for: .touchUpOutside)
        actionButton.addTarget(self, action: #selector(actionCancelled), for: .touchCancel)
        view.addSubview(actionButton)

        fullAccessCard.isHidden = true
        fullAccessCard.openAppButton.addTarget(self, action: #selector(openAppTapped), for: .touchUpInside)
        fullAccessCard.closeButton.addTarget(self, action: #selector(closeCardTapped), for: .touchUpInside)
        view.addSubview(fullAccessCard)

        view.addSubview(popup)
        view.addSubview(accentStrip)
    }

    // MARK: Layout

    private func layoutViews() {
        let m = metrics
        let w = view.bounds.width
        keyboard.frame = CGRect(x: 0, y: m.keysOriginY, width: w, height: max(0, view.bounds.height - m.keysOriginY))

        let c = m.circle
        menuButton.frame = CGRect(x: m.leftSlotCenterX - 23, y: m.slotCenterY - 23, width: 46, height: 46)
        cancelButton.frame = CGRect(x: m.leftSlotCenterX - c / 2, y: m.slotCenterY - c / 2, width: c, height: c)
        actionButton.diameter = c
        let aw = actionButton.preferredWidth
        actionButton.frame = CGRect(x: m.rightSlotMaxX - aw, y: m.slotCenterY - c / 2, width: aw, height: c)
        let warn: CGFloat = 32
        warningButton.frame = CGRect(
            x: actionButton.frame.minX - 12 - warn, y: m.slotCenterY - warn / 2, width: warn, height: warn)

        let (dx1, dx2) = m.dividerXs
        dividerA.frame = CGRect(x: dx1, y: m.slotCenterY - 12, width: 1, height: 24)
        dividerB.frame = CGRect(x: dx2, y: m.slotCenterY - 12, width: 1, height: 24)
        // Suggestion slots: from the left slot's edge to the right circle's edge, split at the dividers.
        let barMinX = m.leftSlotCenterX + m.circle / 2
        let barMaxX = m.rightSlotMaxX - m.circle
        let barH: CGFloat = m.landscape ? 36 : 44
        suggestionBar.frame = CGRect(x: barMinX, y: m.slotCenterY - barH / 2, width: max(0, barMaxX - barMinX), height: barH)
        if actionButton.mode == .start {
            // The Start capsule is wider than the circle: two slots, the middle one ending before it.
            let midMax = max(dx1, min(dx2, actionButton.frame.minX - 8))
            suggestionBar.edges = [0, dx1 - barMinX, midMax - barMinX, midMax - barMinX]
        } else {
            suggestionBar.edges = [0, dx1 - barMinX, dx2 - barMinX, barMaxX - barMinX]
        }
        layoutSlotLabel()

        unavailableRow.frame = m.suggestionArea.inset(by: UIEdgeInsets(top: 0, left: 0, bottom: 0, right: 0))
        // Keep clear of the dimmed right-slot control.
        if unavailableRow.frame.maxX > actionButton.frame.minX - 6 {
            unavailableRow.frame.size.width = max(0, actionButton.frame.minX - 6 - unavailableRow.frame.minX)
        }

        waveform.maxHeight = m.waveMaxHeight
        waveform.frame = CGRect(x: 0, y: m.waveCenterY - m.waveMaxHeight / 2, width: w, height: m.waveMaxHeight)
        layoutLines()
        stageTap.frame = m.stageRect

        let cardBottom = m.rowTop(2) + m.rowHeight
        let backingBottom = cardBottom + m.rowGap / 2
        fullAccessCard.frame = CGRect(x: 0, y: 0, width: w, height: backingBottom)
        fullAccessCard.compact = m.landscape
        fullAccessCard.panelInsets = UIEdgeInsets(
            top: m.landscape ? 4 : 8, left: m.insetLeft + 8, bottom: backingBottom - cardBottom,
            right: max(0, w - m.insetLeft - m.contentWidth) + 8)
        menu?.frame = view.bounds
        statsPanel?.frame = view.bounds
    }

    private func layoutSlotLabel() {
        let m = metrics
        switch slotKind {
        case .inserted:
            let (dx1, dx2) = m.dividerXs
            slotLabel.numberOfLines = 1
            slotLabel.frame = CGRect(x: dx1 + 4, y: m.slotCenterY - 12, width: dx2 - dx1 - 8, height: 24)
        case .wide, .none:
            slotLabel.numberOfLines = 1
            slotLabel.frame = m.suggestionArea
        case .error:
            slotLabel.numberOfLines = 2
            let area = m.suggestionArea
            let maxX = warningButton.frame.minX - 8
            slotLabel.frame = CGRect(x: area.minX, y: area.minY, width: max(0, maxX - area.minX), height: area.height)
        }
    }

    /// Status lines sit on the spec's baselines (207 / 226.5), centred on the view.
    private func layoutLines() {
        let m = metrics
        let w = min(view.bounds.width - 32, 320)
        for (label, baseline) in [(line1, m.line1Baseline), (line2, m.line2Baseline)] {
            let font = label.font ?? FlowFonts.uiFont(.sans, size: 16, weight: 500)
            let h = ceil(font.lineHeight)
            label.frame = CGRect(x: (view.bounds.width - w) / 2, y: baseline - font.ascender, width: w, height: h)
        }
    }

    private func updateKeyboard() {
        let config = KBKeyboardConfig(
            layer: typing.layer, shift: typing.shift, uppercase: typing.uppercase,
            returnLabel: typing.returnLabel, returnEnabled: typing.returnEnabled,
            returnProminent: typing.returnProminent, showGlobe: showGlobe)
        keyboard.update(metrics: metrics, config: config)
        syncEngineLayout()
    }

    /// Hands the typing engine Free Flow's letters page (KBKeyLayout: the Wispr-style keys as drawn), in the
    /// keyboard view's coordinates, so taps, Adaptive touch and swipes read the keys the user sees.
    private func syncEngineLayout() {
        if let key = engineLayoutKey, key.0 == metrics, key.1 == showGlobe { return }
        engineLayoutKey = (metrics, showGlobe)
        let frames = KBKeyLayout.keys(layer: .letters, metrics: metrics, showGlobe: showGlobe).compactMap { key -> FreeFlowKeyFrame? in
            let kind: KeyKind
            switch key.kind {
            case .char(let c): kind = .character(c)
            case .space: kind = .space
            case .shift: kind = .shift
            case .delete: kind = .delete
            case .ret: kind = .returnKey
            case .globe: kind = .globe
            case .layer: kind = .layerSwitch(.numbers)
            }
            return FreeFlowKeyFrame(kind: kind, row: key.row, frame: key.frame)
        }
        let s = metrics.scale
        typing.hex.setLayout(KeyboardLayout(
            freeFlow: frames, width: metrics.width, inset: metrics.insetLeft, side: 6.33 * s, gap: 5.33 * s,
            rowGap: metrics.rowGap, keyHeight: metrics.rowHeight, landscape: metrics.landscape,
            field: KBProxyTextTarget.fieldKind(textDocumentProxy)))
    }

    // MARK: Rendering

    private func phaseChanged(_ phase: KBDictation.Phase) {
        closeMenu()
        if case .error = phase, hasFullAccess {
            errorHaptics?.notificationOccurred(.error)
            errorHaptics?.prepare()
        }
        if case .inserted = phase { typing.evaluateAutoCap() }
        render()
        announce(phase)
    }

    private func render() {
        var phase = dictation.phase
        var access = hasFullAccess
        var alive = access && FFSessionIPC.isSessionAlive
        var inputName = dictation.inputName
        #if DEBUG
        if let forced = debugForcedState() {
            phase = forced.phase
            access = forced.access
            alive = forced.alive
            inputName = "iPhone Microphone"
        }
        #endif
        lastSessionAlive = alive

        var keysShown = true
        var showCancel = false
        let canDictate = alive || (access && dictation.canDictateWithoutApp)
        var right: KBActionButton.Mode = canDictate ? .mic : .start
        var wave: KBWaveformView.Mode = .hidden
        var l1: (String, UIColor)?
        var l2: (String, UIColor)?
        var dividers = canDictate
        var slot: (String, UIColor, SlotKind)?
        var warning = false
        var unavailable: KBFailure?

        switch phase {
        case .idle, .opening:
            break
        case .starting:
            keysShown = false
            right = .micDisabled
            wave = .dots
            l1 = ("Starting…", FlowColor.kbWaveIdle)
        case .listening:
            keysShown = false
            showCancel = true
            right = .confirm
            wave = .live
            l1 = ("Listening", FlowColor.kbLegend)
            if let name = inputName, !name.isEmpty {
                l2 = (name, FlowColor.kbLegend)
            }
        case .transcribing:
            keysShown = false
            showCancel = true
            right = .busy
            wave = .frozen
            l1 = ("Processing", FlowColor.kbWaveBusy)
        case .loadingModel:
            keysShown = false
            showCancel = true
            right = .busy
            wave = .loading
            let lines = loadingLines()
            l1 = (lines.0, FlowColor.kbWaveBusy)
            if let second = lines.1 { l2 = (second, FlowColor.kbWaveIdle) }
        case .inserted(let words):
            slot = (words == 1 ? "Inserted 1 word" : "Inserted \(words) words", FlowColor.uiForegroundTertiary, .inserted)
        case .notice(let message):
            dividers = false
            slot = (message, FlowColor.uiForegroundTertiary, .wide)
        case .error(let failure):
            dividers = false
            if failure.isMicUnavailable {
                unavailable = failure
            } else {
                warning = true
                slot = (failure.message, FlowColor.uiDestructive, .error)
            }
        }
        if !keysShown { dividers = false }

        // Keys.
        if keyboard.isHidden == keysShown {
            keyboard.isHidden = !keysShown
            if !keysShown {
                keyboard.cancelTracking()
                typing.stopDelete()
                popup.hide()
            }
        }

        // Left slot.
        menuButton.isHidden = showCancel
        cancelButton.isHidden = !showCancel

        // Right slot.
        let oldWidth = actionButton.preferredWidth
        actionButton.setMode(right)
        if actionButton.preferredWidth != oldWidth { layoutViews() }
        actionButton.alpha = unavailable != nil ? 0.4 : 1
        actionButton.isUserInteractionEnabled = unavailable == nil
        if right == .busy {
            actionButton.setBusyLabel(phase == .loadingModel ? "Loading speech model" : "Transcribing")
        }

        // Suggestion area.
        dividerA.isHidden = !dividers
        dividerB.isHidden = !dividers
        warningButton.isHidden = !warning
        slotKind = slot?.2 ?? .none
        slotLabel.text = slot?.0
        slotLabel.textColor = slot?.1 ?? FlowColor.uiForegroundTertiary
        slotLabel.isHidden = slot == nil
        layoutSlotLabel()
        // Word suggestions: whenever the keys are shown and no inline message covers the area. With the
        // Start capsule (no session) only the left and middle slots are used; the capsule covers the right.
        let showSuggestions = keysShown && slot == nil && unavailable == nil
        baseDividers = (!dividerA.isHidden, !dividerB.isHidden)
        // With the Start capsule the spec has no dividers; one separates the two suggestions when there are some.
        suggestionDivider = showSuggestions && !canDictate
        applyDividers()
        if suggestionBar.isHidden == showSuggestions {
            suggestionBar.isHidden = !showSuggestions
            if showSuggestions { scheduleSuggestions() }
        }
        if let unavailable {
            unavailableRow.set(
                message: unavailable.message,
                actionTitle: unavailable.kind == .micDenied ? "Open Free Flow" : "Retry")
            unavailableRow.isHidden = false
        } else {
            unavailableRow.isHidden = true
        }

        // Stage.
        waveform.setMode(wave)
        line1.text = l1?.0
        line1.textColor = l1?.1
        line1.isHidden = l1 == nil
        line2.text = l2?.0
        line2.textColor = l2?.1
        line2.isHidden = l2 == nil
        stageTap.isHidden = phase != .listening
        #if DEBUG
        // Test hook: any forced state can be left with a tap on the stage.
        if debugState != nil, !keysShown { stageTap.isHidden = false }
        #endif
        stageTap.accessibilityLabel = l2.map { "Listening, \($0.0)" } ?? "Listening"

        // Loading-model counter ticks while it shows.
        if phase == .loadingModel {
            if loadingTimer == nil {
                loadingTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
                    MainActor.assumeIsolated { self?.updateLoadingLines() }
                }
            }
        } else {
            loadingTimer?.invalidate()
            loadingTimer = nil
        }

        // Full Access card.
        fullAccessCard.isHidden = access || cardDismissed
    }

    private func updateLoadingLines() {
        guard dictation.phase == .loadingModel else { return }
        let lines = loadingLines()
        if line1.text != lines.0 { line1.text = lines.0 }
        line2.text = lines.1
        line2.textColor = FlowColor.kbWaveIdle
        line2.isHidden = lines.1 == nil
    }

    /// "Loading Parakeet…" for 3 s, then "Loading Parakeet… 12s" plus a hint line (spec 5.7).
    private func loadingLines() -> (String, String?) {
        guard let since = FFSessionIPC.modelLoadStartedAt else { return ("Loading Parakeet…", nil) }
        let seconds = max(0, Int(Date().timeIntervalSince(since)))
        if seconds < 3 { return ("Loading Parakeet…", nil) }
        return ("Loading Parakeet… \(seconds)s", "First load can take a minute")
    }

    private func announce(_ phase: KBDictation.Phase) {
        guard UIAccessibility.isVoiceOverRunning, phase != lastAnnouncedPhase else { return }
        lastAnnouncedPhase = phase
        let text: String?
        switch phase {
        case .starting: text = "Starting"
        case .listening: text = "Listening"
        case .transcribing: text = "Processing"
        case .loadingModel: text = "Loading speech model"
        case .inserted(let n): text = n == 1 ? "Inserted 1 word" : "Inserted \(n) words"
        case .notice(let m): text = m
        case .error(let f): text = f.message
        case .idle, .opening: text = nil
        }
        if let text { UIAccessibility.post(notification: .announcement, argument: text) }
    }

    /// Light/dark follows the trait collection the system gives the extension, which already reflects the
    /// host's keyboard appearance and updates live. `textDocumentProxy.keyboardAppearance` is not used: it
    /// can be stale (a reused extension process kept reporting .dark after the system went light), and
    /// overriding the view with it froze the keyboard in the wrong mode until it was shown again.
    private func applyAppearance() {
        if view.overrideUserInterfaceStyle != .unspecified { view.overrideUserInterfaceStyle = .unspecified }
    }

    // MARK: Session / Full Access

    private func refreshFullAccess() {
        let allowed = hasFullAccess
        if allowed { cardDismissed = false }
        var shown = allowed
        #if DEBUG
        if let forced = debugForcedState() { shown = forced.access }
        #endif
        fullAccessCard.isHidden = shown || cardDismissed
        writeKeyboardStatus(fullAccess: allowed)
        dictation.hasFullAccess = allowed
        if allowed, viewIfLoaded?.window != nil || isAppearing { FFSessionIPC.setKeyboardVisible(true) }
        dictation.warmMicIfUseful()
    }

    private var lastStatusWrite: (fullAccess: Bool, at: Date)?

    /// Tells the app the keyboard is installed and whether it has Full Access (App Group defaults).
    /// Without Full Access the group container is read-only, so the write may not land.
    private func writeKeyboardStatus(fullAccess: Bool) {
        if let last = lastStatusWrite, last.fullAccess == fullAccess, Date().timeIntervalSince(last.at) < 60 { return }
        lastStatusWrite = (fullAccess, Date())
        let d = FFGroup.defaults
        d.set(true, forKey: FFConstants.Keys.keyboardSeen)
        d.set(fullAccess, forKey: FFConstants.Keys.keyboardFullAccess)
        d.set(Date().timeIntervalSince1970, forKey: FFConstants.Keys.keyboardLastSeen)
        FFDarwin.post(FFConstants.Note.settingsChanged)
    }

    private func refreshSession() {
        let alive = hasFullAccess && FFSessionIPC.isSessionAlive
        if alive != lastSessionAlive { render() }
        if alive { dictation.warmMicIfUseful() }
    }

    private func startObserving() {
        guard observations.isEmpty else { return }
        let refresh: @MainActor @Sendable () -> Void = { [weak self] in self?.refreshSession() }
        observations = [
            FFDarwin.observe(FFConstants.Note.sessionChanged, handler: refresh),
            FFDarwin.observe(FFConstants.Note.stateChanged, handler: refresh),
            FFDarwin.observe(FFConstants.Note.dictionaryChanged) { [weak self] in self?.reloadDictionary() },
            FFDarwin.observe(FFConstants.Note.settingsChanged) { [weak self] in self?.reloadTypingSettings() },
        ]
        #if DEBUG
        // Screenshot hook: `notifyutil -p com.jaydenghiyam.FreeFlow.debug.state.<name>` (name "off" clears).
        for name in Self.debugStateNames + ["off"] {
            observations.append(
                FFDarwin.observe("com.jaydenghiyam.FreeFlow.debug.state.\(name)") { [weak self] in
                    self?.setDebugState(name == "off" ? nil : name)
                })
        }
        #endif
        startSessionTimer()
    }

    private func startSessionTimer() {
        sessionTimer?.invalidate()
        sessionTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.refreshSession()
                self?.refreshFullAccess()
            }
        }
    }

    private func stopObserving() {
        observations.forEach { $0.cancel() }
        observations.removeAll()
        sessionTimer?.invalidate()
        sessionTimer = nil
        loadingTimer?.invalidate()
        loadingTimer = nil
    }

    private func prepareHaptics() {
        guard hasFullAccess else {
            keyHaptics = nil
            actionHaptics = nil
            errorHaptics = nil
            return
        }
        if keyHaptics == nil { keyHaptics = UIImpactFeedbackGenerator(style: .light, view: view) }
        if actionHaptics == nil { actionHaptics = UIImpactFeedbackGenerator(style: .medium, view: view) }
        if errorHaptics == nil { errorHaptics = UINotificationFeedbackGenerator(view: view) }
        keyHaptics?.prepare()
    }

    // MARK: Right slot (Start / mic / confirm)

    @objc private func actionDown() {
        pressMode = actionButton.mode
        pressStartedDictation = false
        switch actionButton.mode {
        case .mic:
            guard hasFullAccess else { return }
            pressBegan = Date()
            if dictation.canStart {
                pressStartedDictation = true
                actionHaptics?.impactOccurred()
                dictation.start()  // the app plays the start cue once it is recording
            }
        case .confirm:
            waveform.releaseToFloor()
        default:
            break
        }
    }

    @objc private func actionUpInside() { actionUp(inside: true) }
    @objc private func actionUpOutside() { actionUp(inside: false) }

    private func actionUp(inside: Bool) {
        defer { pressMode = nil }
        switch pressMode {
        case .start:
            guard inside else { return }
            guard hasFullAccess else {
                showFullAccessCard()
                return
            }
            actionHaptics?.impactOccurred()
            dictation.start()  // no session: bounces through the app (spec 5.2)
        case .mic:
            if !hasFullAccess {
                showFullAccessCard()
            } else if pressStartedDictation {
                pressStartedDictation = false
                // Held (see `releaseEndsHold`): hold-to-talk ends on release, anywhere. A tap keeps listening.
                if releaseEndsHold { finishDictation() }
            }
        case .confirm:
            if inside { finishDictation() } else { waveform.resumeLive() }
        default:
            break
        }
    }

    @objc private func actionCancelled() {
        defer { pressMode = nil }
        switch pressMode {
        case .mic:
            if pressStartedDictation, releaseEndsHold { finishDictation() }
            pressStartedDictation = false
        case .confirm:
            waveform.resumeLive()
        default:
            break
        }
    }

    private func finishDictation() {
        guard dictation.phase == .listening || dictation.phase == .starting else { return }
        actionHaptics?.impactOccurred(intensity: 0.7)
        waveform.releaseToFloor()
        dictation.stop()  // the app plays the stop cue
    }

    @objc private func stageTapped() {
        #if DEBUG
        if debugState != nil {
            setDebugState(nil)
            return
        }
        #endif
        if dictation.phase == .listening { finishDictation() }
    }

    @objc private func cancelTapped() {
        keyHaptics?.impactOccurred(intensity: 0.5)
        if dictation.phase.isProcessing {
            dictation.cancelProcessing()
        } else {
            dictation.cancel()
        }
    }

    // MARK: Menu / warning / card

    @objc private func menuTapped() {
        if dictation.phase == .starting {
            let items: [KBMenuOverlay.Item] = [.init(title: "Cancel") { [weak self] in self?.dictation.cancel() }]
            let m = metrics
            showMenu(items, anchor: CGPoint(x: m.leftSlotCenterX - 23, y: m.slotCenterY + m.circle / 2 + 5), alignRight: false)
            return
        }
        showStatsPanel()
    }

    /// The menu: stats (S1) plus End session / Open Free Flow / Settings.
    private func showStatsPanel() {
        closeMenu()
        keyboard.cancelTracking()
        typing.stopDelete()
        var actions: [KBStatsPanel.Action] = []
        var alive = hasFullAccess && FFSessionIPC.isSessionAlive
        #if DEBUG
        if let forced = debugForcedState() { alive = forced.alive }
        #endif
        if alive {
            // Ends the session over IPC: no app switch. The app clears the heartbeat; re-check shortly after.
            actions.append(.init(title: "End session", symbol: "stop.circle") { [weak self] in
                _ = FFSessionIPC.sendEnd()
                for delay in [0.3, 1.0, 2.5] {
                    DispatchQueue.main.asyncAfter(deadline: .now() + delay) { self?.refreshSession() }
                }
            })
        }
        actions.append(.init(title: alive ? "Open app" : "Open Free Flow", symbol: "arrow.up.forward.app") { [weak self] in
            self?.openApp()
        })
        actions.append(.init(title: "Settings", symbol: "gearshape") { [weak self] in
            if let url = URL(string: "\(FFConstants.urlScheme)://settings") { self?.openURL(url) }
        })
        // The stats file lives in the App Group container, readable only with Full Access.
        let summary: FFStatsSummary? = hasFullAccess ? FFStatsStore.shared.summary() : nil
        let panel = KBStatsPanel(summary: summary, actions: actions)
        panel.frame = view.bounds
        panel.onDismiss = { [weak self, weak panel] in
            if let self, self.statsPanel === panel { self.statsPanel = nil }
        }
        view.addSubview(panel)
        statsPanel = panel
        UIAccessibility.post(notification: .screenChanged, argument: panel)
    }

    @objc private func warningTapped() {
        guard case .error(let failure) = dictation.phase else { return }
        var items: [KBMenuOverlay.Item] = []
        if failure.kind == .general {
            items.append(.init(title: "Retry") { [weak self] in self?.retry() })
        }
        items.append(.init(title: "Dismiss") { [weak self] in self?.dictation.acknowledge() })
        let f = warningButton.frame
        showMenu(items, anchor: CGPoint(x: f.maxX + 16, y: f.maxY + 8), alignRight: true)
    }

    @objc private func unavailableActionTapped() {
        guard case .error(let failure) = dictation.phase else { return }
        if failure.kind == .micDenied {
            dictation.acknowledge()
            openApp()
        } else {
            retry()
        }
    }

    private func retry() {
        guard hasFullAccess else {
            showFullAccessCard()
            return
        }
        dictation.acknowledge()
        actionHaptics?.impactOccurred()
        dictation.start()
    }

    private func showMenu(_ items: [KBMenuOverlay.Item], anchor: CGPoint, alignRight: Bool) {
        closeMenu()
        keyboard.cancelTracking()
        let overlay = KBMenuOverlay(items: items, anchor: anchor, alignRight: alignRight)
        overlay.frame = view.bounds
        overlay.onDismiss = { [weak self, weak overlay] in
            if let self, self.menu === overlay { self.menu = nil }
        }
        view.addSubview(overlay)
        menu = overlay
        UIAccessibility.post(notification: .screenChanged, argument: overlay)
    }

    private func closeMenu() {
        menu?.dismiss()
        menu = nil
        statsPanel?.dismiss()
        statsPanel = nil
    }

    private func showFullAccessCard() {
        cardDismissed = false
        fullAccessCard.isHidden = hasFullAccess
    }

    @objc private func closeCardTapped() {
        cardDismissed = true
        fullAccessCard.isHidden = true
    }

    @objc private func openAppTapped() { openApp() }

    private func openApp() {
        if let url = URL(string: "\(FFConstants.urlScheme)://") { openURL(url) }
    }

    /// iOS gives keyboards no official openURL; Hex's opener (KBAppOpener), then the extension context.
    private func openURL(_ url: URL) {
        if !KBAppOpener.open(url, from: self) { extensionContext?.open(url, completionHandler: nil) }
    }

    // MARK: Text

    private func insertDictated(_ text: String) {
        var output = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !output.isEmpty else { return }
        if let last = textDocumentProxy.documentContextBeforeInput?.last, !last.isWhitespace,
            let first = output.first, !".,!?;:)]}'’".contains(first)
        {
            output = " " + output
        }
        typing.noteExternalInsertion()  // dictated text is never autocorrected
        textDocumentProxy.insertText(output)
        scheduleSuggestions()
    }

    // MARK: Typing settings

    private func reloadTypingSettings() {
        typing.doubleSpacePeriod = FFKeyboardSettings.doubleSpacePeriod
        typing.autoCapitalize = FFKeyboardSettings.autoCapitalize
        keyHapticsOn = FFKeyboardSettings.keyHaptics
        let engine = typing.hex
        engine.autocorrect.isEnabled = FFKeyboardSettings.autocorrect
        // Hex: Auto-Capitalization off adds no capital you didn't type ("i" stays "i", "mary" stays "mary").
        engine.autocorrect.addsCapitals = FFKeyboardSettings.autoCapitalize
        // Learn how I type and Adaptive touch (Settings > Keyboard), Hex's own switches in the App Group: the
        // journal and the key centres stay on this iPhone. Without Full Access, Adaptive touch learns in memory
        // only, and only once turned on by hand (Hex `AdaptiveTouchSettings.isEnabled(fullAccess:)`).
        let journal = TypingJournal.sharedIfEnabled()
        if engine.journal !== journal { engine.journal = journal }
        let adaptive = AdaptiveTouch.sharedIfEnabled(persistent: hasFullAccess)
        if engine.adaptiveTouch !== adaptive { engine.adaptiveTouch = adaptive }
        swipes.isEnabled = KBTypingSettings.swipeTyping
    }

    /// Next-word learning: only words typed here, in fields that allow suggestions, never secure ones.
    private func learnBigram(_ previous: String, _ word: String) {
        let proxy = textDocumentProxy
        guard KBProxyTextTarget.fieldKind(proxy) == .text, proxy.autocorrectionType != .no,
            proxy.spellCheckingType != .no, proxy.isSecureTextEntry != true, !previous.isEmpty,
            word.count >= 1, word.allSatisfy({ $0.isLetter || $0 == "'" || $0 == "\u{2019}" }),
            !(word.count > 1 && word.allSatisfy { $0.isUppercase })
        else { return }
        suggestions.nextWords.learn(previous: previous, next: word)
    }

    private func keyFeedback(_ intensity: CGFloat = 0.5) {
        UIDevice.current.playInputClick()
        guard keyHapticsOn else { return }
        keyHaptics?.impactOccurred(intensity: intensity)
        keyHaptics?.prepare()
    }

    // MARK: Suggestions

    /// Debounced (40 ms) so fast typing computes once per pause; UITextChecker runs on the main thread
    /// for the current word only (a few ms; the autocorrect preview p50 3.5 ms on the simulator).
    private func scheduleSuggestions() {
        suggestionTimer?.invalidate()
        guard !suggestionBar.isHidden else {
            suggestionTimer = nil
            return
        }
        suggestionTimer = Timer.scheduledTimer(withTimeInterval: 0.04, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.refreshSuggestions() }
        }
    }

    private func refreshSuggestions() {
        suggestionTimer = nil
        guard !suggestionBar.isHidden else { return }
        let proxy = textDocumentProxy
        var result = KBSuggestionEngine.Result.empty
        // Fields that turn autocorrection off (search, codes, usernames), secure fields and URL / email / number
        // fields get no predictions, like the system.
        let allows = KBProxyTextTarget.fieldKind(proxy) == .text && proxy.autocorrectionType != .no
            && proxy.spellCheckingType != .no && proxy.isSecureTextEntry != true
        if allows, proxy.selectedText?.isEmpty ?? true {
            let before = proxy.documentContextBeforeInput ?? ""
            let after = proxy.documentContextAfterInput ?? ""
            let partial = String(KBSuggestionEngine.partialWord(before))
            let revert = typing.revertOriginal
            var fix: KBGrammar.Fix?
            if partial.isEmpty, revert == nil, typing.hex.autocorrect.isEnabled {
                fix = grammar.fix(before: before)
            }
            let capitalizesNext = typing.shift != .off
            result = suggestions.suggestions(
                before: before, after: after, hex: typing.hex.suggestions(capitalizesNext: capitalizesNext),
                typedHere: typing.wordTypedHere, revert: revert, grammar: fix, allCaps: typing.shift == .locked,
                swipePreview: swipes.isSwiping ? (swipes.preview ?? "") : nil,
                swipeAlternatives: typing.swipedWord != nil ? swipes.alternatives : [])
        }
        // The Start capsule covers the right slot.
        if actionButton.mode == .start { result.slots[2] = nil }
        guard result != suggestionResult else { return }
        suggestionResult = result
        suggestionBar.set(result.slots)
        applyDividers()
    }

    /// Like the system bar, a highlighted (pill) suggestion hides the dividers on both sides of it.
    private func applyDividers() {
        let pill = suggestionBar.isHidden ? nil : suggestionResult.slots.firstIndex { $0?.highlighted == true }
        let a = baseDividers.0 || (suggestionDivider && suggestionBar.hasContent)
        dividerA.isHidden = !a || pill == 0 || pill == 1
        dividerB.isHidden = !baseDividers.1 || pill == 1 || pill == 2
    }

    private func suggestionTapped(_ index: Int) {
        guard index < suggestionResult.slots.count, let item = suggestionResult.slots[index] else { return }
        let before = textDocumentProxy.documentContextBeforeInput ?? ""
        // The result can be up to 40 ms stale (debounce) or already used (double tap): only apply it while
        // the text before the cursor is still what it was built for.
        let partial = String(KBSuggestionEngine.partialWord(before))
        switch item.kind {
        case .completion, .autocorrect, .typed:
            guard partial == suggestionResult.typed, !partial.isEmpty else { return refreshSuggestions() }
        case .next:
            guard before == suggestionResult.context else { return refreshSuggestions() }
        case .grammar:
            guard before.hasSuffix(item.wrong) else { return refreshSuggestions() }
        case .revert:
            break
        case .swiped:
            guard !item.text.isEmpty, typing.swipedWord != nil else { return }
        }
        keyFeedback()
        switch item.kind {
        case .completion, .autocorrect: typing.insertSuggestion(item.text, deleting: partial.count)
        case .typed: typing.keepTyped(partial, overFix: item.wrong.isEmpty ? nil : item.wrong)
        case .revert: typing.revertCorrection()
        case .next: typing.insertNextWord(item.text)
        case .grammar: typing.replaceSuffix(item.wrong, with: item.text)
        case .swiped: swipes.replaceSwipedWord(with: item.text)
        }
        // Nothing to tap again until the next refresh.
        suggestionResult = .empty
        suggestionBar.set([nil, nil, nil])
        scheduleSuggestions()
    }

    /// UILexicon (contacts, text replacements) every 10 minutes at most, and the Free Flow Dictionary from
    /// the App Group (read-only), both off the main thread. Both also tell autocorrect which words to leave.
    private func loadSuggestionSources() {
        if suggestions.lexiconLoadedAt.map({ Date().timeIntervalSince($0) > 600 }) ?? true {
            // The completion's thread is undocumented: keep it nonisolated and read the lexicon on main.
            requestSupplementaryLexicon { @Sendable [weak self] lexicon in
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        guard let self else { return }
                        let pairs = lexicon.entries.map { ($0.userInput, $0.documentText) }
                        self.suggestions.setLexicon(pairs)
                        self.typing.hex.autocorrect.loadLexiconEntries(pairs.map { (userInput: $0.0, documentText: $0.1) })
                        self.scheduleSuggestions()
                    }
                }
            }
        }
        reloadDictionary()
    }

    private func reloadDictionary() {
        guard !dictionaryLoading else { return }
        dictionaryLoading = true
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let entries = FFDictionaryStore.shared.load()
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.dictionaryLoading = false
                    self.suggestions.setDictionary(entries)
                    // The Free Flow Dictionary: words autocorrect leaves alone and suggests (Hex vocabulary).
                    self.typing.hex.autocorrect.setVocabulary(self.suggestions.dictionaryWords)
                    self.scheduleSuggestions()
                }
            }
        }
    }

    // MARK: KBKeyboardViewDelegate

    func keyboardKeyDown(_ kind: KBKeyKind) {
        keyFeedback()
        switch kind {
        case .delete: typing.deleteDown()
        case .shift: typing.shiftDown()
        default: break
        }
    }

    func keyboardKeyCommit(_ kind: KBKeyKind, tap: KBTap?) {
        if kind != .space { swipes.forgetSwipedWord() }
        switch kind {
        case .char(let c):
            if let tap, typing.layer == .letters, let letter = c.first, letter.isLetter {
                typing.hex.recordTap(letter: letter, at: tap.point, claimed: tap.claimed || tap.slid)
            }
            typing.insertCharacter(c, tap: tap)
        case .space: typing.space(at: tap?.point)
        case .ret: if typing.returnEnabled { typing.returnKey() }
        case .layer(let target): typing.setLayer(target)
        default: break
        }
    }

    func keyboardKeyUp(_ kind: KBKeyKind) {
        switch kind {
        case .delete: typing.deleteUp()
        case .shift: typing.shiftUp()
        default: break
        }
    }

    func keyboardLetter(at point: CGPoint, stock: String) -> String? {
        guard let letter = stock.first else { return nil }
        return typing.hex.letter(at: point, stock: letter, capsLocked: typing.shift == .locked).map(String.init)
    }

    func keyboardTouchWillBegin() { swipes.touchWillBegin() }

    func keyboardSwipeBegan(id: Int, at point: CGPoint, letter: String) {
        swipes.began(id: id, at: point, letter: letter)
    }

    func keyboardSwipeMoved(id: Int, to point: CGPoint) -> Bool {
        let swiping = swipes.moved(id: id, to: point)
        if swiping { popup.hide() }
        return swiping
    }

    func keyboardSwipeEnded(id: Int, at point: CGPoint?) {
        swipes.ended(id: id, at: point)
    }

    func keyboardShiftSlide() {
        typing.shiftSlide()
    }

    func keyboardPopup(_ text: String?, keyFrame: CGRect) {
        guard let text, !keyboard.isHidden else {
            popup.hide()
            return
        }
        let key = keyFrame.offsetBy(dx: keyboard.frame.minX, dy: keyboard.frame.minY)
        popup.show(text, key: key, container: view.bounds)
        view.bringSubviewToFront(popup)
    }

    func keyboardAccents(_ options: [String]?, selected: Int, frame: CGRect, keyFrame: CGRect) {
        guard let options, !keyboard.isHidden else {
            accentStrip.hide()
            return
        }
        let wasHidden = accentStrip.isHidden
        let dx = keyboard.frame.minX, dy = keyboard.frame.minY
        accentStrip.show(options, selected: selected, frame: frame.offsetBy(dx: dx, dy: dy), key: keyFrame.offsetBy(dx: dx, dy: dy))
        view.bringSubviewToFront(accentStrip)
        if keyHapticsOn { keyHaptics?.impactOccurred(intensity: wasHidden ? 0.7 : 0.35) }
    }

    func keyboardCommitAlternate(_ text: String) {
        typing.insertAlternate(text)
    }

    func keyboardCursorMode(_ active: Bool) {
        if keyHapticsOn { keyHaptics?.impactOccurred(intensity: 0.7) }
        popup.hide()
        if !active { typing.cursorMoveEnded() }
    }

    func keyboardMoveCursor(_ offset: Int) {
        typing.moveCursor(by: offset)
        if keyHapticsOn { keyHaptics?.impactOccurred(intensity: 0.3) }
    }

    // MARK: DEBUG state preview (K4)

    #if DEBUG
    private struct ForcedState {
        var phase: KBDictation.Phase
        var access: Bool
        var alive: Bool
    }

    /// "ffstate:<name>" typed in the host field forces a keyboard state for screenshots: nosession, idle,
    /// starting, listening, processing, loading, inserted, notice, error, unavailable, denied, noaccess, menu.
    private func debugForcedState() -> ForcedState? {
        guard let name = debugState else { return nil }
        switch name {
        case "nosession": return ForcedState(phase: .idle, access: true, alive: false)
        case "idle", "menu": return ForcedState(phase: .idle, access: true, alive: true)
        case "starting": return ForcedState(phase: .starting, access: true, alive: true)
        case "listening": return ForcedState(phase: .listening, access: true, alive: true)
        case "processing": return ForcedState(phase: .transcribing, access: true, alive: true)
        case "loading": return ForcedState(phase: .loadingModel, access: true, alive: true)
        case "inserted": return ForcedState(phase: .inserted(words: 12), access: true, alive: true)
        case "notice": return ForcedState(phase: .notice("Saved to history"), access: true, alive: true)
        case "error":
            return ForcedState(phase: .error(KBFailure("Couldn't start. Tap the mic to try again.")), access: true, alive: true)
        case "unavailable":
            return ForcedState(phase: .error(KBFailure("Another app is using the mic", kind: .micBusy)), access: true, alive: true)
        case "denied":
            return ForcedState(phase: .error(KBFailure("Microphone is off for Free Flow", kind: .micDenied)), access: true, alive: true)
        case "noaccess": return ForcedState(phase: .idle, access: false, alive: false)
        default: return nil
        }
    }

    private func checkDebugState() {
        let before = textDocumentProxy.documentContextBeforeInput ?? ""
        var next: String?
        if let r = before.range(of: "ffstate:", options: [.backwards, .caseInsensitive]) {
            let name = before[r.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if !name.isEmpty, name.allSatisfy({ $0.isLetter }) { next = name }
        }
        guard next != debugState else { return }
        setDebugState(next)
    }

    private static let debugStateNames = [
        "nosession", "idle", "menu", "starting", "listening", "processing", "loading", "inserted", "notice", "error",
        "unavailable", "denied", "noaccess",
    ]

    private func setDebugState(_ next: String?) {
        debugState = next
        debugLevelTimer?.invalidate()
        debugLevelTimer = nil
        if next == "listening" {
            var t = 0.0
            debugLevelTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 30, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated {
                    t += 1.0 / 30
                    self?.waveform.push(Float(0.55 + 0.35 * sin(t * 5.3) * sin(t * 1.7)))
                }
            }
        }
        render()
        if next == "menu" { showStatsPanel() } else { statsPanel?.dismiss() }
    }
    #endif
}
