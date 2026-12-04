import Foundation
import AppKit
import CoreGraphics
import Carbon.HIToolbox

/// Glue for the dictation state machine: idle -> recording -> processing -> idle.
///
/// Every async continuation is guarded by a generation counter (`cycle`): stale
/// completions from a previous dictation cycle must never mutate the current one.
@MainActor
final class AppController {
    enum State { case idle, recording, processing }

    private(set) var state: State = .idle
    /// Last Secure Input state seen at a key-down (logged on change only).
    private var lastSecureInput = false
    var onStateChange: ((State) -> Void)?
    var lastTranscript: String = ""
    /// Live-mutable: the menu updates polish mode without a relaunch.
    var config: Config {
        didSet {
            overlay.anchor = config.overlayPosition
            overlay.scheme = config.appearance
            chat?.updateConfig(config)
            meetingNotes?.updateConfig(config)
            clipboardWatcher.enabled = config.clipboardHistory
            hotkey?.lastWindowSwitch = config.lastWindowSwitch
            hotkey?.finderEnterOpens = config.finderEnterOpens
            hotkey?.keyHomeEnd = config.keyHomeEnd
            hotkey?.finderBackspaceUp = config.finderBackspaceUp
            hotkey?.finderDeleteTrash = config.finderDeleteTrash
            hotkey?.taskManagerShortcut = config.taskManagerShortcut
            hotkey?.setConnectionLeaders(Self.leaderMap(config.connections))
            windowSwitcher.dark = config.appearance.isDark
            grabAndMove.update(enabled: config.grabAndMove, modifiers: config.grabMoveModifiers.flags)
            macroPad.learnedLimit = config.macroPadLearnedFavorites
            macroPad.update(enabled: config.macroPad, profiles: config.macroPadProfiles,
                            dark: config.appearance.isDark)
            hotkey?.powerRingEnabled = config.powerRing
            hotkey?.chordsEnabled = config.chords.enabled
            hotkey?.macroPadSummonEnabled = config.macroPad && config.macroPadThreeFingerTap
            hotkey?.bareSummonFingers = config.bareSummonFingers
            trackpadTap.setTapCounts(config.tapCounts)
            trackpadTap.update(enabled: config.macroPad && config.macroPadThreeFingerTap)
            if !config.agentPadCodex { claudeRegistry.setExternal(kind: "codex", []) }
            if !config.agentPadCursor { claudeRegistry.setExternal(kind: "cursor", []) }
            if !config.agentPadGrok { claudeRegistry.setExternal(kind: "grok", []) }
            applyNotchConfig()
            CaptureVisibility.set(config.showInCaptures)
        }
    }

    let store: Store
    private let audio: AudioCapture
    private let polisher: Polisher
    private let overlay = OverlayPanel()
    private let gridOverlay = GridOverlay()
    private let snapAssist = SnapAssist()
    private let pasteDrawer = PasteDrawer()
    private let quickCapture = QuickCapture()
    private let findMouse = FindMouse()
    private let colorPalette = ColorFormatPalette()
    private let ducker = AudioDucker()
    private let windowPalette = WindowPalette()
    private let clipboardPalette = ClipboardPalette()
    private let windowSwitcher = WindowSwitcher()
    private let readAloud = ReadAloud()
    private let grabAndMove = GrabAndMove()
    private let macroPad = MacroPad()
    private let macroRing = MacroRing()
    /// Session-only by design: quitting empties the shelf (see Shelf.swift).
    let shelfStore = ShelfStore()
    lazy var shelf = ShelfPad(store: shelfStore)
    private let trackpadTap = TrackpadTapDetector()
    private let cheatSheet = HotkeyCheatSheet()
    private let chordMode = ChordMode()
    private let powerRing = PowerRing()
    private let whiteboard = Whiteboard()
    private let recorder = ScreenRecorder()
    private let agentPad = AgentPad()
    private let notchStrip = NotchStrip()
    /// NSMenu does not retain item targets; without this the handler is gone
    /// before the user picks anything.
    private var notchMenuTarget: NotchMenuTarget?
    private let claudeRegistry = ClaudeSessionRegistry()
    private let hookServer = ClaudeHookServer()
    private lazy var clipboardWatcher = ClipboardHistory(store: store, enabled: config.clipboardHistory)
    private var hotkey: HotkeyMonitor?
    private var chat: ChatWindowController?
    /// Meeting Notes window (hold + O). Created on first use; closing hides it
    /// and a running recording keeps going.
    private var meetingNotes: MeetingNotesController?

    private var cycle = 0
    /// File "cut" is Copy now + Move-on-next-paste (macOS has no real file cut).
    private var fileCutPending = false
    /// Window-organizer cycle state: repeated same-direction taps shrink the window.
    private var winLastMove: WindowManager.Move?
    private var winStep = 0
    private static let winFractions: [CGFloat] = [0.5, 1.0 / 3.0, 2.0 / 3.0]
    /// Chained-snap state within one leader hold: the horizontal and vertical
    /// constraints applied so far, so ← then ↑ lands the top-left corner
    /// (Moom-style chaining) instead of the second press replacing the first.
    private var chainH: (edge: WindowManager.Edge, f: CGFloat, label: String)?
    private var chainV: (edge: WindowManager.Edge, f: CGFloat, label: String)?
    /// After an edge snap, the empty region to offer Snap Assist for (on release).
    private var snapAssistRegion: CGRect?
    private var snapAssistExcludeWID: CGWindowID?
    private var utterance: (any TranscriptionEngine)?
    private var startTask: Task<Void, Error>?
    private var context: ContextSnapshot?
    private var recordingStarted: Date?
    /// Diagnostic: loudest level seen this utterance (waveform swaps at 0.22).
    private var utterancePeak: Float = 0
    private var maxUtteranceTimer: Timer?
    /// True when this dictation cycle should fill the open Quick Capture panel
    /// instead of pasting into another app.
    private var dictatingIntoCapture = false
    /// True when this cycle should drop the transcript into the open notch Ask
    /// field. The notch is non-activating, so the frontmost app is NOT us — the
    /// only reliable signal is the strip's own state, checked before the
    /// app-based routing below.
    private var dictatingIntoNotchAsk = false
    /// A Power Tools text box (Meeting Notes, Agenda, Ask…) — insert directly.
    private weak var dictatingIntoOwnText: NSTextView?

    init(config: Config, store: Store) {
        self.config = config
        self.store = store
        self.audio = AudioCapture(preRollSeconds: config.preRollSeconds)
        self.polisher = Polisher(store: store)
    }

    private var engineType: any TranscriptionEngine.Type { resolveEngineType(config.asrEngine) }

    func start() async throws {
        overlay.anchor = config.overlayPosition
        overlay.scheme = config.appearance
        guard await AudioCapture.requestMicPermission() else {
            throw NSError(domain: "GRCWhisper", code: 10,
                          userInfo: [NSLocalizedDescriptionKey: "Microphone permission denied"])
        }
        // Parakeet's vocab boosting reads the dictionary per utterance, so
        // Settings ▸ Dictionary edits apply to the very next dictation.
        ParakeetEngine.vocabTermsProvider = { [store] in store.dictionary() }
        try await engineType.ensureAssets(locale: Locale(identifier: config.localeIdentifier))
        try audio.start()
        audio.onLevels = { [weak self] levels in
            let peak = levels.max() ?? 0
            Task { @MainActor in
                guard let self else { return }
                if peak > self.utterancePeak { self.utterancePeak = peak }
                self.overlay.setLevels(levels)
            }
        }

        recorder.onSaved = { [weak self] url, seconds in
            guard let self else { return }
            // Same contract as hold + S: the result is on the clipboard. A file
            // URL, so ⌘V attaches the movie in Slack, Mail or Teams and pastes
            // a copy in the Finder.
            let pb = NSPasteboard.general
            pb.clearContents()
            pb.writeObjects([url as NSURL])
            NSWorkspace.shared.activateFileViewerSelecting([url])
            self.overlay.showSuccess("Recording saved · \(ScreenRecorder.clock(seconds)) · \(url.deletingLastPathComponent().lastPathComponent)")
        }
        recorder.onFailed = { [weak self] message in self?.overlay.showError(message) }
        recorder.onRecovered = { [weak self] url in
            NSWorkspace.shared.activateFileViewerSelecting([url])
            self?.overlay.showSuccess("Recovered last session's recording · \(url.deletingLastPathComponent().lastPathComponent)")
        }

        let monitor = HotkeyMonitor(hotkey: config.hotkey)
        monitor.lastWindowSwitch = config.lastWindowSwitch
        monitor.setConnectionLeaders(Self.leaderMap(config.connections))
        monitor.handler = { [weak self] event in
            guard let self else { return }
            switch event {
            case .down: self.keyDown()
            case .up(let cmd): self.keyUp(ai: cmd == .ai)
            case .cancel: self.cancel()
            case .ocr:
                self.interruptDictation()
                self.captureScreenText()
            case .readAloud:
                self.interruptDictation()
                self.readScreenText()
            case .screenshot:
                self.interruptDictation()
                self.captureScreenshot(search: false)
            case .search:
                self.interruptDictation()
                self.captureScreenshot(search: true)
            case .fileCopy:
                self.interruptDictation()
                self.fileClipboard(.copy)
            case .fileCut:
                self.interruptDictation()
                self.fileClipboard(.cut)
            case .filePaste:
                self.interruptDictation()
                self.fileClipboard(.paste)
            case .window(let move):
                // While the leader is held the tap swallows arrows/Return, so the
                // palette (if open) gets them forwarded here instead of snapping.
                if self.windowPalette.isVisible { self.windowPalette.leaderKey(move) }
                else { self.handleWindow(move) }
            case .windowEnd:
                self.overlay.hideUnlessToast()
                self.maybeSnapAssist()
            case .grid:
                // "3" is the grid chord — but with the palette open it's the
                // palette's Right ½ digit, not a second overlay.
                if self.windowPalette.isVisible { self.windowPalette.applyDigit("3") }
                else { self.openGrid() }
            case .windowPalette:
                self.openWindowPalette()
            case .advancedPaste:
                self.openAdvancedPaste()
            case .advancedPasteDirect(let letter):
                self.advancedPasteDirect(letter)
            case .pasteDrawerKey(let code, let chars):
                self.pasteDrawer.handleKey(code, chars: chars)
            case .quickCapture(let connId):
                self.openQuickCapture(connectionId: connId)
            case .clipboardHistory:
                self.openClipboardHistory()
            case .clipboardDrawerKey(let code):
                self.clipboardPalette.handleKey(code)
            case .cycleWindow(let back):
                self.windowSwitcher.cycle(back: back)
            case .cycleEnd:
                self.windowSwitcher.endCycle()
            case .cycleCancel:
                self.windowSwitcher.cancelCycle()
            case .cycleArrow(let dx, let dy):
                self.windowSwitcher.cycleArrow(dx: dx, dy: dy)
            case .finderOpen:
                // ⌘O = Finder's own Open — works for files and folders alike.
                Inserter.postKey(CGKeyCode(31 /* kVK_ANSI_O */), flags: .maskCommand)
            case .synthKey(let key, let flags):
                Inserter.postKey(key, flags: flags)
            case .activityMonitor:
                NSWorkspace.shared.open(URL(fileURLWithPath: "/System/Applications/Utilities/Activity Monitor.app"))
            case .findMouse:
                self.interruptDictation()
                self.findMouse.flash()
            case .colorPicker:
                self.interruptDictation()
                self.pickColor()
            case .newDoc:
                self.interruptDictation()
                self.openNewDocMenu()
            case .macroPad:
                self.toggleMacroPad()
            case .macroPadDigit(let idx):
                if self.macroRing.isVisible { self.macroRing.fireDigit(idx) }
                else { self.fireMacroPadDigit(idx) }
            case .macroPadSummon(let fingers):
                // Four fingers bring the board, three bring the ring — the
                // same fire-once gesture in two shapes.
                let front = NSWorkspace.shared.frontmostApplication?.localizedName ?? "?"
                if self.config.macroRing, fingers == self.config.macroRingFingers,
                   fingers != self.config.macroPadSummonFingers,
                   fingers != self.config.bareSummonFingers {
                    log("macropad: \(fingers)-finger summon → ring (front app: \(front))")
                    self.summonMacroRing()
                } else {
                    log("macropad: \(fingers)-finger summon → board (front app: \(front), pad \(self.macroPad.isVisible ? (self.macroPad.isSummoned ? "already summoned" : "docked") : "closed"))")
                    self.summonMacroPad()
                }
            case .macroPadSummonClose:
                if self.macroRing.isVisible { self.macroRing.dismiss() }
                else { self.macroPad.endSummon() }
            case .agentPad:
                self.toggleAgentPad()
            case .cheatSheet:
                self.toggleCheatSheet()
            case .cheatSheetClose:
                self.cheatSheet.dismiss()
            case .powerRingClose:
                self.powerRing.dismiss()
            case .powerRing:
                self.togglePowerRing()
            case .whiteboard:
                self.interruptDictation()
                self.openWhiteboard()
            case .whiteboardClose:
                self.whiteboard.handleEscape()
            case .shelf:
                self.toggleShelf()
            case .shelfClose:
                self.shelf.dismiss()
            case .meetingNotes:
                self.interruptDictation()
                self.toggleMeetingRecording()
            case .screenRecord:
                self.interruptDictation()
                self.toggleScreenRecording()
            case .screenRecordClose:
                self.recorder.stop()   // during a pick this just closes the picker
            case .screenRecordWhole:
                self.recorder.pickWholeDisplay()
            case .chordStart:
                self.startChordMode()
            case .chordUpdate(let code):
                self.chordMode.update(code)
            case .chordFire(let code):
                self.overlay.hideUnlessToast()
                self.chordMode.finish(code) { [weak self] entry, app, ribbonTab in
                    self?.runChord(entry, in: app, ribbonOriginal: ribbonTab)
                }
            case .chordCancel:
                self.chordMode.close()
            }
        }
        guard monitor.start() else {
            throw NSError(domain: "GRCWhisper", code: 11, userInfo: [
                NSLocalizedDescriptionKey: "Couldn't install the global hotkey — grant Accessibility permission and relaunch"])
        }
        hotkey = monitor
        // Keep the tap's Finder-frontmost flag current (read on the tap thread
        // for the ⏎-opens interception; never query NSWorkspace from the tap).
        monitor.finderEnterOpens = config.finderEnterOpens
        monitor.keyHomeEnd = config.keyHomeEnd
        monitor.finderBackspaceUp = config.finderBackspaceUp
        monitor.finderDeleteTrash = config.finderDeleteTrash
        monitor.taskManagerShortcut = config.taskManagerShortcut
        monitor.powerRingEnabled = config.powerRing
        monitor.chordsEnabled = config.chords.enabled
        monitor.macroPadSummonEnabled = config.macroPad && config.macroPadThreeFingerTap
        monitor.finderFrontmost = NSWorkspace.shared.frontmostApplication?.bundleIdentifier == "com.apple.finder"
        recorder.recoverOrphan()   // a recorder the last instance left running
        // The tap only intercepts leader-digits while the pad is shown, and
        // only for digits that map to a real button of the current profile.
        macroPad.onStateChanged = { [weak self] visible, buttonCount in
            self?.hotkey?.macroPadVisible = visible
            self?.hotkey?.macroPadButtonCount = buttonCount
        }
        // The tap mirrors sheet/ring visibility so a plain Esc can close them.
        cheatSheet.onVisibility = { [weak self] visible in
            self?.hotkey?.cheatSheetVisible = visible
        }
        powerRing.onVisibility = { [weak self] visible in
            self?.hotkey?.powerRingVisible = visible
        }
        whiteboard.onVisibility = { [weak self] visible in
            self?.hotkey?.whiteboardVisible = visible
        }
        recorder.onPickerVisibility = { [weak self] visible in
            self?.hotkey?.regionPickerVisible = visible
        }
        // The shelf is persistent, so this feeds the LEADER-HELD Esc only.
        shelf.onVisibility = { [weak self] visible in
            self?.hotkey?.shelfVisible = visible
        }
        // Files dragged at the camera housing land on the shelf, and the shelf
        // comes out to show where they went — a drop with no visible result
        // reads as a drop that failed.
        TimerCenter.shared.onFinish = { [weak self] ran in
            guard let self else { return }
            let mins = Int((ran / 60).rounded())
            self.overlay.showSuccess(mins > 0 ? "Timer done — \(mins) min" : "Timer done")
            NSSound(named: "Glass")?.play()
        }
        notchStrip.onDrop = { [weak self] pb in
            guard let self, self.config.shelf else { return 0 }
            let added = self.shelfStore.ingest(pb)
            if added > 0, !self.shelf.isVisible {
                let screen = NSScreen.screens.first {
                    NSMouseInRect(NSEvent.mouseLocation, $0.frame, false)
                } ?? NSScreen.main
                if let screen {
                    self.shelf.store.cap = self.config.shelfMaxItems
                    self.shelf.present(dark: self.config.appearance.isDark, screen: screen)
                }
            }
            if added > 0 {
                self.overlay.showSuccess(added == 1 ? "Shelved" : "Shelved \(added) items")
            }
            return added
        }
        shelfStore.onReject = { [weak self] message in
            self?.overlay.showError(message)
        }
        // The clipboard drawer never takes key, so the tap routes its keys.
        clipboardPalette.onVisibility = { [weak self] visible in
            self?.hotkey?.clipboardDrawerVisible = visible
        }
        pasteDrawer.onVisibility = { [weak self] visible in
            self?.hotkey?.pasteDrawerVisible = visible
        }
        macroPad.onSummonChanged = { [weak self] summoned in
            self?.hotkey?.macroPadSummoned = summoned
        }
        macroPad.store = store   // sender → folder memory, for suggestions
        macroPad.learnedLimit = config.macroPadLearnedFavorites
        macroPad.onSearchEditingChanged = { [weak self] editing in
            self?.hotkey?.macroPadSearchEditing = editing
        }
        // The finger tap lands on the multitouch thread; the monitor's entry
        // point is built for that (reads `held`, dispatches to main itself) —
        // no actor hop, so the monitor is captured directly.
        trackpadTap.setTapCounts(config.tapCounts)
        monitor.bareSummonFingers = config.bareSummonFingers
        trackpadTap.onTap = { tap in monitor.trackpadTap(tap) }
        trackpadTap.update(enabled: config.macroPad && config.macroPadThreeFingerTap)
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { [weak self] note in
            let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            let isFinder = app?.bundleIdentifier == "com.apple.finder"
            let bundleID = app?.bundleIdentifier
            let appName = app?.localizedName
            Task { @MainActor in
                self?.hotkey?.finderFrontmost = isFinder
                self?.macroPad.frontmostChanged(bundleID: bundleID, name: appName)
            }
        }
        clipboardWatcher.start()
        windowSwitcher.dark = config.appearance.isDark
        windowSwitcher.start()
        // Grab & Move rides the same Accessibility grant as the hotkey tap;
        // a failure here is non-fatal (everything else still works).
        grabAndMove.update(enabled: config.grabAndMove, modifiers: config.grabMoveModifiers.flags)
        if !grabAndMove.start() { log("controller: Grab & Move tap unavailable") }
        // Agent Pad plumbing: the hook server runs whenever the feature is on
        // (session states accrue even while the panel is closed). Port changes
        // apply on relaunch; a failed bind is non-fatal.
        if config.agentPad {
            hookServer.onEvent = { [weak self] obj in
                Task { @MainActor in self?.claudeRegistry.ingest(obj) }
            }
            hookServer.sessionsJSON = { [weak self] in
                self?.claudeRegistry.pruneDead()  // a crashed claude never sent SessionEnd
                let list: [[String: Any]] = (self?.claudeRegistry.ordered ?? []).map { s in
                    ["id": s.id, "title": s.displayTitle, "project": s.projectName, "cwd": s.cwd,
                     "tty": s.tty, "state": s.state.label, "detail": s.detail, "host": s.hostBundleID]
                }
                return (try? JSONSerialization.data(withJSONObject: list, options: [.prettyPrinted])) ?? Data("[]".utf8)
            }
            if !hookServer.start(port: config.agentPadPort) {
                log("controller: Agent Pad server couldn't bind 127.0.0.1:\(config.agentPadPort)")
            }
            claudeRegistry.loadPersisted()      // survive our own restarts
            claudeRegistry.refreshDiscovered()  // find sessions that predate us
            // A pad the user closed stays closed across our own restarts. Set
            // this BEFORE onChange goes live (and only when a placement record
            // exists — a fresh install has never been closed), so boot itself
            // can't trip the auto-reveal.
            if let saved = PadPlacement.load("agent") { padClosedByUser = (saved.open != true) }
            claudeRegistry.onChange = { [weak self] sessions in
                guard let self else { return }
                self.agentPad.updateSessions(sessions, hooksInstalled: ClaudeHooksInstaller.isInstalled())
                self.notchStrip.refresh()
                self.revealAgentPadIfWaiting(sessions)
            }
            agentPad.onRefresh = { [weak self] in
                guard let self else { return }
                self.claudeRegistry.refreshDiscovered()
                self.refreshWatchers()
            }
            // Closing the pad is a decision, not a glitch — honor it until the
            // user opens the pad again themselves.
            agentPad.onDismiss = { [weak self] in self?.padClosedByUser = true }
        }
        startNotchStrip()
        // Surfaces are built lazily all over the app, so catch new ones as they
        // appear rather than making every call site remember to ask.
        CaptureVisibility.set(config.showInCaptures)
        NotificationCenter.default.addObserver(
            forName: NSApplication.didUpdateNotification, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { CaptureVisibility.applyIfWindowsChanged() }
            }
        // Pads that were open when the app last quit (updates included) come
        // back in their persisted dock/mini state.
        if config.restorePads {
            if config.macroPad, PadPlacement.load("macro")?.open == true, !macroPad.isVisible {
                toggleMacroPad()
            }
            if config.agentPad, PadPlacement.load("agent")?.open == true, !agentPad.isVisible {
                toggleAgentPad()
            }
            // The shelf comes back where it was parked — but EMPTY. What it
            // held was session-only, and the empty state says so.
            if config.shelf, PadPlacement.load(ShelfPad.placementKey)?.open == true, !shelf.isVisible {
                toggleShelf()
            }
        }
        log("controller: ready (hotkey \(config.hotkey.displayName), polish \(config.polish.rawValue))")
    }

    // MARK: Key events

    private func keyDown() {
        guard state == .idle else { return }
        winLastMove = nil; winStep = 0   // fresh window-cycle each hold
        chainH = nil; chainV = nil       // fresh chain each hold
        utterancePeak = 0
        snapAssistRegion = nil; snapAssistExcludeWID = nil
        let ctx = ContextSnapshot.capture()
        if ctx.isSecureField {
            overlay.showError("Secure input field — can't dictate here")
            return
        }
        // The notch Ask field is the target whenever it holds focus — checked
        // first, because the non-activating notch never shows as the frontmost
        // app, so `ctx.bundleID` would point at whatever is behind it.
        let selfFront = ctx.bundleID == "com.grc.whisper"
        dictatingIntoOwnText = nil
        if notchStrip.acceptsDictation {
            dictatingIntoNotchAsk = true
            dictatingIntoCapture = false
        } else if selfFront, quickCapture.isVisible {
            // Dictate INTO the Quick Capture panel when it's open.
            dictatingIntoCapture = true
            dictatingIntoNotchAsk = false
        } else if let tv = OwnTextTarget.current(frontmostIsSelf: selfFront) {
            // One of our own text boxes has the cursor (Meeting Notes, Agenda,
            // the Live Ask field…): insert straight into it — no synthetic ⌘V.
            dictatingIntoOwnText = tv
            dictatingIntoCapture = false
            dictatingIntoNotchAsk = false
        } else if selfFront {
            overlay.showError("Click into a text box first, then hold to dictate")
            return
        } else {
            dictatingIntoCapture = false
            dictatingIntoNotchAsk = false
        }
        cycle += 1
        let gen = cycle
        context = ctx
        state = .recording
        onStateChange?(.recording)
        recordingStarted = Date()
        overlay.showRecording()
        // Secure Input hides letter keys from our tap (modifiers still arrive),
        // so leaders silently do nothing — log each change so it's visible.
        let secure = IsSecureEventInputEnabled()
        if secure != lastSecureInput {
            lastSecureInput = secure
            log(secure ? "hotkey: macOS Secure Input is ON — leader letters can't reach the tap until it clears (lock & unlock the screen)"
                       : "hotkey: macOS Secure Input is off — leader letters work again")
        }
        // On a call (or with music playing), the speakers feed straight back
        // into the mic — mute output for exactly the duration of the hold.
        if config.muteWhileDictating { ducker.duck() }
        if config.polish == .apple { polisher.prewarm() }

        guard let format = audio.currentFormat, format.sampleRate > 0 else {
            fail("No audio input device")
            return
        }

        // From this instant, nothing captured may be dropped — the analyzer may
        // still be starting when the user finishes a short utterance.
        audio.beginHold()

        let utt = engineType.init(locale: Locale(identifier: config.localeIdentifier))
        utt.onPartial = { [weak self] text in
            Task { @MainActor in
                guard let self, self.cycle == gen, self.state == .recording else { return }
                self.overlay.showPartial(text)
            }
        }
        utterance = utt

        let st = Task.detached { try await utt.start() }
        startTask = st

        maxUtteranceTimer = Timer.scheduledTimer(withTimeInterval: TimeInterval(config.maxUtteranceSeconds),
                                                 repeats: false) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.cycle == gen, self.state == .recording else { return }
                log("controller: max utterance reached, finishing")
                self.keyUp(ai: false)
            }
        }

        let analyzerStarted = Date()
        Task { @MainActor in
            do {
                try await st.value
                guard self.cycle == gen, self.state == .recording else { return } // keyUp path takes over
                // Diagnostic: until streaming begins, the overlay can't show the
                // waveform (levels only flow while streaming) — a slow analyzer
                // start looks like "hints never swap" to the user.
                log("controller: analyzer ready in \(Int(Date().timeIntervalSince(analyzerStarted) * 1000))ms, streaming begins")
                // Also keep this dictation's audio as a sample of YOUR voice —
                // meetings enroll it so room speakers know which one is "Me".
                VoiceSample.shared.begin()
                self.audio.beginRecording { buffer in utt.feed(buffer); VoiceSample.shared.append(buffer) }
            } catch {
                guard self.cycle == gen else { return }
                self.fail("Speech engine failed: \(error.localizedDescription)")
            }
        }
    }

    private func keyUp(ai: Bool = false) {
        guard state == .recording, let utt = utterance else { return }
        ducker.restore()  // speakers back the instant the key lifts
        log(String(format: "controller: utterance peak level %.2f (waveform swap threshold 0.22)", utterancePeak))
        maxUtteranceTimer?.invalidate()
        let gen = cycle
        let heldMs = Int((Date().timeIntervalSince(recordingStarted ?? Date())) * 1000)
        let st = startTask

        if heldMs < config.minHoldMs {
            // Accidental tap.
            audio.endRecording()
            utterance = nil
            overlay.hide()
            finishCycle()
            Task.detached { try? await st?.value; await utt.cancel() }
            return
        }

        // Stop live feed only if streaming already began; in the raced case the
        // whole utterance still sits in the held ring and is flushed below.
        // Captured BEFORE endRecording: afterwards isStreaming is always false,
        // so the race-window block below runs for every dictation.
        let streamedLive = audio.isStreaming
        if streamedLive { audio.endRecording() }
        // A real dictation (long enough, loud enough) is a clean sample of the
        // user's voice; keep it once the last buffers are through.
        let keepVoice = heldMs >= 1500 && utterancePeak >= 0.22
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.3) {
            if keepVoice { VoiceSample.shared.commit() } else { VoiceSample.shared.discard() }
        }

        state = .processing
        onStateChange?(.processing)
        overlay.showProcessing()
        let ctx = context
        let cfg = config

        Task { @MainActor in
            do {
                if let st { try await st.value }
            } catch {
                guard self.cycle == gen else { return }
                self.audio.endRecording()
                self.utterance = nil
                self.fail("Speech engine failed: \(error.localizedDescription)")
                return
            }
            guard self.cycle == gen else { return }

            // Race window: the key was released before the analyzer finished
            // starting, so beginRecording never ran. Flush the ring now and give
            // the audio queue a beat to drain into the analyzer.
            if !self.audio.isStreaming {
                // Also keep this dictation's audio as a sample of YOUR voice —
                // meetings enroll it so room speakers know which one is "Me".
                // Only in the real race (streaming never began): after a live
                // dictation, begin() here wiped the audio just gathered (no
                // voice sample was ever saved, v1.107.0–1.108.1), and the ring
                // flushed here is post-release audio — maybe other voices.
                if !streamedLive { VoiceSample.shared.begin() }
                self.audio.beginRecording { buffer in
                    utt.feed(buffer)
                    if !streamedLive { VoiceSample.shared.append(buffer) }
                }
                try? await Task.sleep(nanoseconds: 200_000_000)
                self.audio.endRecording()
            }
            guard self.cycle == gen else { return }

            do {
                let raw = try await utt.finish()
                guard self.cycle == gen else { return }
                self.utterance = nil
                guard !raw.isEmpty else {
                    // A short wordless hold while Secure Input is on is almost
                    // always a leader key (hold + E, S…) that macOS hid from the
                    // tap — "Didn't catch that" sent the user hunting (Dec 2026).
                    self.overlay.showError(heldMs < 1500 && IsSecureEventInputEnabled()
                        ? "Secure Input is on — lock & unlock the screen (⌃⌘Q)"
                        : "Didn't catch that")
                    self.finishCycle()
                    return
                }
                let appName = ctx?.appName ?? "unknown"
                if ai {
                    // AI leader opens Claude with what you said (never pastes a cleanup).
                    guard self.cycle == gen else { return }
                    self.overlay.hide()
                    if self.config.aiChatMode == .browser {
                        ClaudeWeb.open(raw)
                    } else {
                        self.openChat(with: raw)
                    }
                    self.finishCycle()
                    return
                }
                let final = await self.polisher.polish(raw, config: cfg, appName: appName)
                guard self.cycle == gen else { return }
                self.deliver(raw: raw, polished: final, durationMs: heldMs, ctx: ctx)
            } catch {
                guard self.cycle == gen else { return }
                self.utterance = nil
                self.fail("Transcription failed: \(error.localizedDescription)")
            }
        }
    }

    private func deliver(raw: String, polished: String, durationMs: Int, ctx: ContextSnapshot?) {
        lastTranscript = polished
        store.addHistory(app: ctx?.bundleID ?? "", raw: raw, polished: polished, durationMs: durationMs)
        if dictatingIntoNotchAsk {
            if notchStrip.acceptsDictation {
                notchStrip.insertDictation(polished)
                overlay.hide()   // the text is now in the Ask field; no paste toast
            } else {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(polished, forType: .string)
                overlay.showError("Ask closed — dictation copied to clipboard")
            }
            finishCycle()
            return
        }
        if dictatingIntoCapture {
            if quickCapture.isVisible {
                quickCapture.insertTranscript(polished)
                overlay.hide()   // the text is now visible in the panel; no paste toast
            } else {
                // Panel closed mid-dictation — don't paste into a random app; keep the text.
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(polished, forType: .string)
                overlay.showError("Quick Capture closed — dictation copied to clipboard")
            }
            finishCycle()
            return
        }
        if let tv = dictatingIntoOwnText {
            if OwnTextTarget.insert(polished, into: tv) {
                overlay.hide()   // the text is visible where the cursor was; no paste toast
            } else {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(polished, forType: .string)
                overlay.showError("Text box closed — dictation copied to clipboard")
            }
            finishCycle()
            return
        }
        do {
            try Inserter.insert(polished, restoreDelayMs: config.clipboardRestoreDelayMs)
            overlay.showResult(polished)
        } catch {
            // Leave the text on the clipboard as a consolation so nothing is lost.
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(polished, forType: .string)
            overlay.showError("\(error.localizedDescription) — copied to clipboard instead")
        }
        finishCycle()
    }

    /// Drop any in-flight dictation before a non-dictation leader action, so its
    /// transcript never lands: cancel a live recording, OR invalidate a cycle that's
    /// already .processing (finishCycle bumps `cycle`, so the pending deliver's
    /// `guard cycle == gen` fails and nothing is pasted).
    private func interruptDictation() {
        if state == .recording { cancel() }
        else if state == .processing { finishCycle() }
    }

    /// Cancel only interrupts an active recording (Esc / foreign keypress / stale
    /// hold). A cycle already in .processing is protected by the finish watchdog.
    private func cancel() {
        guard state == .recording else { return }
        ducker.restore()
        log(String(format: "controller: utterance peak level %.2f (canceled; waveform swap threshold 0.22)", utterancePeak))
        maxUtteranceTimer?.invalidate()
        audio.endRecording()
        VoiceSample.shared.discard()
        let utt = utterance
        let st = startTask
        utterance = nil
        overlay.hide()
        finishCycle()
        if let utt {
            Task.detached { try? await st?.value; await utt.cancel() }
        }
    }

    private func fail(_ message: String) {
        log("controller: \(message)")
        ducker.restore()
        maxUtteranceTimer?.invalidate()
        audio.endRecording()
        utterance = nil
        overlay.showError(message)
        finishCycle()
    }

    /// OCR flow: let the user select a screen region, recognize text on-device,
    /// and paste it at the cursor (reuses the dictation paste + overlay).
    /// Screen recording is required for all screen grabs (the app is the
    /// responsible process even though the system tool captures). Prompt + open
    /// the pane if missing; the grant needs a quit & reopen to take effect.
    private func ensureScreenRecording() -> Bool {
        if CGPreflightScreenCaptureAccess() { return true }
        _ = CGRequestScreenCaptureAccess()
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
            NSWorkspace.shared.open(url)
        }
        overlay.showError("Turn on Screen Recording for Power Tools, then quit & reopen the app")
        return false
    }

    private static func putImageOnClipboard(_ png: Data) {
        let pb = NSPasteboard.general
        let item = NSPasteboardItem()
        item.setData(png, forType: .png)
        if let tiff = NSImage(data: png)?.tiffRepresentation { item.setData(tiff, forType: .tiff) }
        pb.clearContents()
        pb.writeObjects([item])
    }

    /// hold + T: OCR a screen region to the clipboard (tab-separated if it's a table).
    func captureScreenText() {
        guard state == .idle, ensureScreenRecording() else { return }
        state = .processing
        onStateChange?(.processing)
        Task {
            let png = await grabRegion()
            await MainActor.run {
                defer { self.finishCycle() }
                guard let png else { return } // cancelled
                let text = ScreenCapture.ocr(png).trimmingCharacters(in: .whitespacesAndNewlines)
                guard !text.isEmpty else { self.overlay.showError("No text found in the selection"); return }
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(text, forType: .string)
                let preview = text.replacingOccurrences(of: "\n", with: " ").replacingOccurrences(of: "\t", with: " ")
                let short = preview.count > 60 ? String(preview.prefix(57)) + "…" : preview
                self.overlay.showResult("Copied to clipboard · \(short)")
                self.store.addHistory(app: "screen-ocr", raw: text, polished: text, durationMs: 0)
            }
        }
    }

    /// hold + R: read a screen region aloud — same grab + OCR as hold + T, but
    /// the text goes to the system voice instead of the clipboard. A second
    /// hold + R while it's talking stops it (Esc can't — by then the app is idle).
    func readScreenText() {
        if readAloud.isSpeaking {
            readAloud.stop()
            overlay.showResult("Stopped reading")
            return
        }
        guard state == .idle, ensureScreenRecording() else { return }
        state = .processing
        onStateChange?(.processing)
        Task {
            let png = await grabRegion()
            await MainActor.run {
                defer { self.finishCycle() }
                guard let png else { return } // cancelled
                let text = ScreenCapture.ocr(png).trimmingCharacters(in: .whitespacesAndNewlines)
                guard !text.isEmpty else { self.overlay.showError("No text found in the selection"); return }
                self.readAloud.speak(ReadAloud.applyPronunciations(text, self.config.pronunciations))
                let preview = text.replacingOccurrences(of: "\n", with: " ").replacingOccurrences(of: "\t", with: " ")
                let short = preview.count > 60 ? String(preview.prefix(57)) + "…" : preview
                self.overlay.showResult("Reading aloud · \(short)")
                self.store.addHistory(app: "screen-read", raw: text, polished: text, durationMs: 0)
            }
        }
    }

    /// hold + S: copy a screen region as an image. hold + G: same, then open
    /// Google Lens for you to paste (⌘V) — we don't upload the image ourselves,
    /// so it only leaves your Mac when you choose to paste it into Google.
    /// Every screen grab we start ourselves goes through here, because OUR OWN
    /// HUD must never be in the user's screenshot: the pill sits at .statusBar
    /// level over everything, and `screencapture` photographs it like any other
    /// window unless it is gone before the selector comes up. (Config's
    /// `showInCaptures` is about OTHER people's recordings of this Mac — it has
    /// no say over a shot the user asked this app to take.) The system's
    /// crosshair is the feedback during the drag; the pill has nothing to add
    /// until the image is back.
    private func grabRegion() async -> Data? {
        await MainActor.run { self.overlay.hide() }
        return await ScreenCapture.grabRegionPNG()
    }

    func captureScreenshot(search: Bool) {
        guard state == .idle, ensureScreenRecording() else { return }
        state = .processing
        onStateChange?(.processing)
        Task {
            guard let png = await grabRegion() else {
                await MainActor.run {
                    self.finishCycle()
                    self.overlay.showResult("No screenshot taken")
                }
                return
            }
            await MainActor.run {
                defer { self.finishCycle() }
                AppController.putImageOnClipboard(png)
                log("capture: screenshot on clipboard (\(png.count) bytes)")
                if search {
                    if let url = URL(string: "https://lens.google.com/") {
                        NSWorkspace.shared.open(url)
                    }
                    self.overlay.showResult("Image copied — press ⌘V in Google Lens to search")
                } else {
                    self.overlay.showResult("Screenshot copied to clipboard")
                }
            }
        }
    }

    /// hold + F: record part of the screen (or all of it) as a movie; hold + F
    /// again — or a click on the ● badge — stops. Independent of the dictation
    /// state machine on purpose: dictating over a running recording is the
    /// narrated-demo use case, not a conflict.
    func toggleScreenRecording() {
        overlay.hide()
        if recorder.isActive { recorder.stop(); return }
        guard config.screenRecording else {
            overlay.showError("Screen recording is off — enable it in Settings ▸ General")
            return
        }
        guard state == .idle, ensureScreenRecording() else { return }
        recorder.begin(mic: config.recordingMic, dark: config.appearance.isDark)
    }

    /// App quit: finalize a running recording instead of orphaning it.
    func shutdown() { recorder.shutdown() }

    /// hold + E: annotate. A clipboard image (e.g. the hold + S shot just taken)
    /// opens straight into the whiteboard; an empty clipboard falls back to a
    /// fresh region grab, so hold + E alone = shoot-then-annotate.
    func openWhiteboard() {
        overlay.hide()
        if whiteboard.isVisible { whiteboard.handleEscape(); return }  // toggle = Esc semantics
        guard config.whiteboard else {
            overlay.showError("Whiteboard is off — enable it in Settings ▸ General")
            return
        }
        if let png = ClipboardHistory.pngFromPasteboard(NSPasteboard.general) {
            presentWhiteboard(png: png)
            return
        }
        guard state == .idle, ensureScreenRecording() else { return }
        state = .processing
        onStateChange?(.processing)
        Task {
            let png = await grabRegion()
            await MainActor.run {
                self.finishCycle()
                guard let png else { return } // selection cancelled
                self.presentWhiteboard(png: png)
            }
        }
    }

    private func presentWhiteboard(png: Data) {
        let priorApp = NSWorkspace.shared.frontmostApplication  // refocus target on close
        let mouse = NSEvent.mouseLocation
        guard let screen = NSScreen.screens.first(where: { NSMouseInRect(mouse, $0.frame, false) })
            ?? NSScreen.main else { return }
        whiteboard.present(
            png: png, dark: config.appearance.isDark, screen: screen,
            onSave: { [weak self] out in
                AppController.putImageOnClipboard(out)  // clip history records it, same as hold + S
                self?.overlay.showResult("Annotated screenshot copied to clipboard")
                priorApp?.activate()
            },
            onCancel: { priorApp?.activate() })
    }

    /// hold + K: screen color picker. Show the system loupe; when a color comes
    /// back, offer a palette of formats (HEX/RGB/HSL/HSV/CMYK…) and copy the one
    /// picked to the clipboard, logging it to history. Cancelling is silent.
    private func pickColor() {
        guard state == .idle else { return }
        overlay.hide()
        ColorPicker.pick { [weak self] color in
            guard let self, let color else { return }
            let mouse = NSEvent.mouseLocation
            let screen = NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) } ?? NSScreen.main
            guard let screen else { return }
            self.colorPalette.present(
                color: color, dark: self.config.appearance.isDark, screen: screen,
                onPick: { fmt in
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(fmt.value, forType: .string)
                    self.overlay.showResult("Copied \(fmt.value)")
                    self.store.addHistory(app: "color-picker", raw: fmt.value, polished: fmt.value, durationMs: 0)
                },
                onCancel: { }
            )
        }
    }

    /// hold + P: the paste drawer. The clipboard and the target app are read
    /// NOW; the drawer never takes focus, so the pick pastes straight back in.
    /// hold + P again while it is out closes it.
    private func openAdvancedPaste() {
        interruptDictation()
        overlay.hide()
        if pasteDrawer.isVisible { pasteDrawer.cancel(); return }
        let input = PasteInput.read()
        guard !input.isEmpty else { overlay.showError("Copy some text or an image first, then hold + P"); return }
        guard let target = pasteTarget(key: "P") else { return }
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) } ?? NSScreen.main
        guard let screen else { return }
        pasteDrawer.present(
            input: input, dark: config.appearance.isDark, screen: screen,
            onPick: { t in self.applyAdvancedPaste(t, input: input, target: target, via: "drawer") },
            onCancel: { target.refocus() }
        )
    }

    /// hold + P, then a letter: that transform straight away, no drawer.
    private func advancedPasteDirect(_ letter: String) {
        interruptDictation()
        overlay.hide()
        if pasteDrawer.isVisible { pasteDrawer.dismiss() }
        guard let t = AdvancedPaste.transform(forKey: letter) else {
            overlay.showError("Nothing on hold + P, \(letter) — hold + P to see the letters"); return
        }
        let input = PasteInput.read()
        guard let target = pasteTarget(key: "P") else { return }
        guard AdvancedPaste.canRun(t, on: input) else {
            // A formatted paste with no formatting on the clipboard is just the text.
            if t.needs == .rich, !input.text.isEmpty {
                applyAdvancedPaste(AdvancedPaste.transforms[0], input: input, target: target, via: "\(letter), no formatting → plain")
                return
            }
            overlay.showError(t.needs == .image ? "Copy an image first, then hold + P, \(letter)"
                                                 : "Copy some text first, then hold + P, \(letter)")
            return
        }
        applyAdvancedPaste(t, input: input, target: target, via: letter)
    }

    private func applyAdvancedPaste(_ t: AdvancedPaste.Transform, input: PasteInput, target: PasteTarget, via: String) {
        log("advanced paste: \(t.id) (\(via))" + (target.ownBox != nil ? " → own text box" : ""))
        func paste(_ result: PasteResult) {
            if let tv = target.ownBox {
                // Our own boxes keep plain text (the notes box on purpose), so a
                // formatted result lands as its text. No clipboard swap, no ⌘V.
                switch result {
                case .failure(let message): overlay.showError(message)
                case .image: overlay.showError("This text box takes text, not images")
                case .text(let text), .rich(let text, _):
                    if !OwnTextTarget.paste(text, into: tv) { overlay.showError("That text box closed — nothing pasted") }
                }
                return
            }
            target.refocus()
            switch result {
            case .failure(let message):
                log("advanced paste: \(t.id) → \(message)")
                overlay.showError(message)
            case .text(let text):
                // let focus land in the target field before the synthetic ⌘V
                DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(220)) {
                    try? Inserter.insert(text, restoreDelayMs: self.config.clipboardRestoreDelayMs)
                }
            case .rich(let text, let flavors):
                log("advanced paste: \(t.id) → " + flavors.map { $0.0 == .html ? "HTML" : "RTF" }.joined(separator: " + "))
                DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(220)) {
                    try? Inserter.insert(text, rich: flavors, restoreDelayMs: self.config.clipboardRestoreDelayMs)
                }
            case .image(let png, let w, let h):
                // The smaller image stays on the clipboard, so it can go to a second place too.
                let was = input.image.flatMap(ImageOps.info)
                log("advanced paste: \(t.id) → \(was.map { "\($0.width)×\($0.height) \($0.bytes)B → " } ?? "")\(w)×\(h) \(png.count)B PNG")
                DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(220)) {
                    Inserter.pasteImageLeavingOnClipboard(png)
                }
                overlay.showSuccess("Pasted \(w) × \(h) px · \(ImageOps.bytes(png.count)) — also on the clipboard")
            }
        }
        switch t.kind {
        case .ai(let instruction):
            guard let key = Keychain.get("claude"), !key.isEmpty else {
                overlay.showError("Add a Claude key in Settings ▸ AI to use AI paste"); target.refocus(); return
            }
            overlay.showProcessing()
            let model = config.claudeModel
            let clip = input.text
            Task {
                do {
                    let out = try await CloudPolish.claude(instructions: instruction, prompt: clip, model: model, apiKey: key)
                    await MainActor.run { self.overlay.hide(); paste(.text(out)) }
                } catch {
                    await MainActor.run { self.overlay.showError("Paste transform failed"); target.refocus() }
                }
            }
        case .ocr:
            guard let image = input.image else { paste(.failure("Copy an image first")); return }
            overlay.showProcessing()
            Task.detached {
                let text = ScreenCapture.ocr(image).trimmingCharacters(in: .whitespacesAndNewlines)
                await MainActor.run {
                    self.overlay.hide()
                    paste(text.isEmpty ? .failure(t.emptyMessage) : .text(text))
                }
            }
        case .image(let r):
            guard let image = input.image else { paste(.failure("Copy an image first")); return }
            if let info = ImageOps.info(image) { log("advanced paste: \(t.id) on \(info.width)×\(info.height) \(info.bytes)B") }
            overlay.showProcessing()
            Task.detached {
                let result = AdvancedPaste.resized(image, r)
                await MainActor.run {
                    self.overlay.hide()
                    paste(result)
                }
            }
        default:
            paste(AdvancedPaste.run(t, on: input))
        }
    }

    /// hold + B (or menu bar): toggle the floating per-app macro pad. The pad
    /// is a persistent non-activating panel — clicking its buttons leaves the
    /// frontmost app focused, so the macro keystrokes land there.
    /// hold + Y: the shelf. A persistent tray, so this is a plain toggle —
    /// no summon, no fire-once.
    func toggleShelf() {
        interruptDictation()
        guard config.shelf else {
            overlay.showError("The shelf is off — switch it on in Settings ▸ Shelf")
            return
        }
        if shelf.isVisible { shelf.dismiss(); return }
        let screen = NSScreen.screens.first { NSMouseInRect(NSEvent.mouseLocation, $0.frame, false) }
            ?? NSScreen.main
        guard let screen else { return }
        shelf.store.cap = config.shelfMaxItems
        shelf.moveMode = config.shelfDragMove
        shelf.onModeChange = { [weak self] move in
            guard let self else { return }
            self.config.shelfDragMove = move
            self.config.save()
        }
        shelf.present(dark: config.appearance.isDark, screen: screen)
    }

    func toggleMacroPad() {
        interruptDictation()
        if macroPad.isVisible { macroPad.dismiss(); return }
        presentMacroPad(at: nil)
    }

    /// hold + three-finger tap on the trackpad: the pad beside the cursor for
    /// ONE macro. Hidden → opens there; docked → moves there; already summoned
    /// → the summon ends (back to its berth, or away if it was closed).
    /// hold + three-finger tap: the pad's columns as a dial under the cursor.
    func summonMacroRing() {
        interruptDictation()
        guard config.macroPad else {
            overlay.showError("Macro Pad is off — enable it in Settings ▸ Macro Pad")
            return
        }
        if macroRing.isVisible { macroRing.dismiss(); return }
        // The profile of whatever is in front, resolved the way the pad does.
        let app = NSWorkspace.shared.frontmostApplication
        let bundleID = (app?.bundleIdentifier == "com.grc.whisper" ? nil : app?.bundleIdentifier) ?? ""
        let appLabel = (app?.bundleIdentifier == "com.grc.whisper" ? nil : app?.localizedName) ?? "No app"
        // The same list the board shows — learned Favorites included.
        let buttons = macroPad.effectiveButtons(for: bundleID)
        guard !buttons.isEmpty else {
            overlay.showError("No macros for \(appLabel) — add them in Settings ▸ Macro Pad")
            return
        }
        let mouse = NSEvent.mouseLocation
        macroRing.onAction = { [weak self] button in
            self?.runMacroButton(button, targetBundleID: bundleID)
        }
        // The Move column is a search box; a ring cannot hold one, so it hands
        // straight over to the board at the same spot.
        macroRing.onWantsBoard = { [weak self] in self?.summonMacroPad() }
        macroRing.onVisibility = { [weak self] visible in
            guard let self else { return }
            self.hotkey?.macroPadSummoned = visible
            self.hotkey?.macroRingVisible = visible
        }
        // Digits are live only while a column is open — on the inner ring they
        // belong to whatever app is in front.
        macroRing.onDigitCount = { [weak self] count in
            self?.hotkey?.macroRingButtonCount = count
        }
        macroRing.present(appName: appLabel, buttons: buttons,
                          moveSearch: PadColumns.columns(for: buttons).moveSearch, at: mouse)
    }

    func summonMacroPad() {
        interruptDictation()
        if macroPad.isVisible {
            if macroPad.isSummoned { macroPad.endSummon(); return }
            overlay.hide()
            let mouse = NSEvent.mouseLocation
            guard let screen = NSScreen.screens.first(where: { NSMouseInRect(mouse, $0.frame, false) })
                ?? NSScreen.main else { return }
            macroPad.summon(to: mouse, on: screen)
            return
        }
        presentMacroPad(at: NSEvent.mouseLocation)
    }

    /// Shared open path: `cursor` nil = the pad's berth, non-nil = summoned there.
    private func presentMacroPad(at cursor: NSPoint?) {
        guard config.macroPad else {
            overlay.showError("Macro Pad is off — enable it in Settings ▸ Macro Pad")
            return
        }
        overlay.hide()
        let app = NSWorkspace.shared.frontmostApplication
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) } ?? NSScreen.main
        guard let screen else { return }
        macroPad.present(
            profiles: config.macroPadProfiles, dark: config.appearance.isDark, screen: screen,
            hotkeyName: config.hotkey.displayName, frontApp: app, at: cursor,
            onAction: { [weak self] button, bundleID in self?.runMacroButton(button, targetBundleID: bundleID) }
        )
        // Keyword suggestions ride on SCK window capture — without the Screen
        // Recording grant they'd silently never light up. Ask + explain once.
        // Outlook is the exception: its message is read through Accessibility.
        let hasKeywords = config.macroPadProfiles.contains { profile in
            profile.buttons.contains { !$0.keywords.trimmingCharacters(in: .whitespaces).isEmpty }
        }
        if hasKeywords, app?.bundleIdentifier != OutlookReader.bundleID, !CGPreflightScreenCaptureAccess() {
            _ = CGRequestScreenCaptureAccess()
            overlay.showError("Keyword suggestions need Screen Recording — grant it in Privacy & Security, then quit & reopen")
        }
    }

    /// hold + J (or menu bar): toggle the Agent Pad — the floating Claude Code
    /// session panel. Non-activating like the macro pad, so clicking a row's
    /// buttons leaves the user's app focused unless the action itself focuses
    /// a terminal.
    /// hold + Q: toggle the hotkey cheat sheet.
    func toggleCheatSheet() {
        interruptDictation()
        overlay.hide()
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) } ?? NSScreen.main
        guard let screen else { return }
        let conns = config.connections
            .filter { !$0.endpoint.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            .map { (key: $0.leaderKey, name: $0.name) }
        cheatSheet.toggle(dark: config.appearance.isDark, screen: screen,
                          hotkeyName: config.hotkey.displayName, connections: conns)
    }

    /// hold + Space: chord mode for the app in front. The panel opens on the
    /// screen under the cursor, like the cheat sheet.
    private func startChordMode() {
        interruptDictation()
        overlay.hide()
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) } ?? NSScreen.main
        guard let screen else { return }
        chordMode.start(config: config.chords, app: NSWorkspace.shared.frontmostApplication,
                        dark: config.appearance.isDark, screen: screen)
    }

    /// Run a chord the user released on. Shortcuts wait for the hotkey's
    /// modifiers to lift (a held ⌥ would turn ⌘↑ into ⌥⌘↑); menu presses and
    /// shell commands don't care about the keyboard and go at once.
    private func runChord(_ entry: ChordEntry, in app: NSRunningApplication?, ribbonOriginal: String?) {
        log("chord: “\(entry.code)” → \(entry.name) (\(entry.source)) in \(app?.localizedName ?? "?")")
        switch entry.action {
        case .shortcut(let shortcut):
            guard let key = MacroPad.parseChord(shortcut) else {
                overlay.showError("Chord “\(entry.code)” has an unrecognized shortcut “\(shortcut)” — fix it in config.json")
                return
            }
            Task { @MainActor in
                guard await self.modifiersCleared(timeout: 8) else {
                    self.overlay.showError("“\(entry.name)” skipped — a modifier key never released")
                    return
                }
                if let app, NSWorkspace.shared.frontmostApplication?.processIdentifier != app.processIdentifier {
                    app.activate()
                    try? await Task.sleep(nanoseconds: 150_000_000)
                }
                Inserter.postKey(key.key, flags: key.flags)
            }
        case .menu(let path):
            guard let pid = app?.processIdentifier else { return }
            Task.detached(priority: .userInitiated) {
                let ok = Inserter.clickMenuItem(pid: pid, path: path)
                if !ok {
                    await MainActor.run {
                        self.overlay.showError("“\(entry.name)” didn't run — \(path.joined(separator: " ▸ ")) is greyed out or gone")
                    }
                }
            }
        case .shell(let command):
            ChordMode.runShell(command)
        case .ribbonTab(let tab):
            // Like Alt+W on Windows: go to the tab and stay there.
            guard let pid = app?.processIdentifier else { return }
            Task.detached(priority: .userInitiated) { RibbonChords.openTab(pid: pid, tab: tab) }
        case .ribbon(let tab, let title):
            guard let pid = app?.processIdentifier else { return }
            Task.detached(priority: .userInitiated) {
                let result = RibbonChords.press(pid: pid, tab: tab, title: title, restoreTo: ribbonOriginal)
                log("chord: ribbon \(tab) ▸ \(title) → \(result)")
                guard result != .pressed else { return }
                await MainActor.run {
                    switch result {
                    case .noTab: self.overlay.showError("“\(title)” didn't run — the \(tab) tab isn't showing right now")
                    case .noControl: self.overlay.showError("“\(title)” isn't on the \(tab) tab right now")
                    default: self.overlay.showError("“\(title)” didn't run — no ribbon in this window")
                    }
                }
            }
        case .ribbonLearn:
            guard let pid = app?.processIdentifier, let bundleID = app?.bundleIdentifier else { return }
            overlay.showSuccess("Learning the ribbon — opening every tab…")
            Task.detached(priority: .userInitiated) {
                let t0 = CFAbsoluteTimeGetCurrent()
                let tabs = RibbonChords.learnAll(pid: pid, restoreTo: ribbonOriginal)
                RibbonCache.shared.update(bundleID: bundleID, tabs)
                let n = tabs.values.reduce(0) { $0 + $1.count }
                log("chord: learned ribbon — \(n) commands in \(tabs.count) tabs, \(Int((CFAbsoluteTimeGetCurrent() - t0) * 1000)) ms")
                await MainActor.run {
                    self.overlay.showSuccess("Ribbon learned — \(n) commands across \(tabs.count) tabs")
                }
            }
        }
    }

    /// hold + right-click: the Power Ring at the cursor, slots from config
    /// (Settings ▸ Power Ring designs them).
    func togglePowerRing() {
        interruptDictation()
        overlay.hide()
        guard config.powerRing else { return }
        if powerRing.isVisible { powerRing.dismiss(); return }
        let actions = config.powerRingSlots.compactMap { id -> PowerRing.Action? in
            guard let entry = PowerRingCatalog.entry(id), let run = ringRun(id) else { return nil }
            return .init(glyph: entry.glyph, title: entry.title, run: run)
        }
        powerRing.present(at: NSEvent.mouseLocation, dark: config.appearance.isDark, actions: actions)
    }

    /// Catalog id → the action it fires. Additions here need a PowerRingCatalog
    /// entry (and vice versa) or the slot silently drops out of the ring.
    private func ringRun(_ id: String) -> (() -> Void)? {
        switch id {
        case "screenText": return { [weak self] in self?.captureScreenText() }
        case "screenshot": return { [weak self] in self?.captureScreenshot(search: false) }
        case "search": return { [weak self] in self?.captureScreenshot(search: true) }
        case "whiteboard": return { [weak self] in self?.openWhiteboard() }
        case "clipboard": return { [weak self] in self?.openClipboardHistory() }
        case "pasteAs": return { [weak self] in self?.openAdvancedPaste() }
        case "readAloud": return { [weak self] in self?.readScreenText() }
        case "color": return { [weak self] in self?.pickColor() }
        case "findMouse": return { [weak self] in self?.findMouse.flash() }
        case "newDoc": return { [weak self] in self?.openNewDocMenu() }
        case "grid": return { [weak self] in self?.openGrid() }
        case "palette": return { [weak self] in self?.openWindowPalette() }
        case "macroPad": return { [weak self] in self?.toggleMacroPad() }
        case "agentPad": return { [weak self] in self?.toggleAgentPad() }
        case "cheatSheet": return { [weak self] in self?.toggleCheatSheet() }
        case "record": return { [weak self] in self?.toggleScreenRecording() }
        default: return nil
        }
    }

    /// The user closed the pad. Closing is final: nothing reopens it — not a
    /// pending permission, not a new one, not a restart — until the user opens
    /// it again from the hotkey, the menu bar, or the Power Ring. (The mini
    /// traffic-light strip is a separate thing: an open-but-collapsed pad
    /// still maxes itself for a permission.) Persisted via the pad's own
    /// placement record, so it survives quits.
    private var padClosedByUser = false

    /// Reveal the Agent Pad when a session needs the user's approval — this
    /// maxes the one pad surface instead of spawning a separate popup for
    /// permissions. Only ever fires on a pad the user hasn't closed.
    ///
    /// Gated when the notch strip is carrying agents: the strip already banners
    /// the ask with ✓/✕ on it, and flinging the whole pad open as well is two
    /// notifications for one event.
    private func revealAgentPadIfWaiting(_ sessions: [ClaudeSession]) {
        guard !stripShowsAgents else { return }
        guard config.agentPad, !padClosedByUser, !agentPad.isVisible,
              sessions.contains(where: { $0.state == .needsPermission }) else { return }
        openAgentPad(on: NSScreen.main)
    }

    private var stripShowsAgents: Bool { config.notchStrip && config.notchAgents }

    // MARK: Notch strip

    /// The sessions the strip publishes — same visibility, triage AND
    /// enrichment the pad uses, so a dot and its row are never a different set.
    /// The enrichment step was missing here once, and every notch row drew its
    /// model chip, branch and spend as empty.
    private var stripSessions: [ClaudeSession] {
        AgentPad.triageSorted(AgentPad.visible(claudeRegistry.ordered).filter(notchShows)).map(AgentPad.enriched)
    }

    /// The platforms the notch's filter chips offer, in row order. Claude Code
    /// is split by where it runs; Claude inside Cursor counts as Cursor.
    static let notchPlatforms: [(id: String, name: String)] = [
        ("claude", "Claude CLI"), ("vscode", "VS Code"), ("antigravity", "Antigravity"),
        ("codex", "Codex"), ("cursor", "Cursor"), ("grok", "Grok")]
    /// Platforms unticked there — a focus filter for the notch only; the pad
    /// and the watchers are untouched. Its own file, not config.json: Settings
    /// edits a private copy of Config, and its next save would re-tick them.
    private var notchHiddenKinds: Set<String> = AppController.loadNotchHiddenKinds()
    private static var notchFilterURL: URL {
        Config.appSupportDir.appendingPathComponent("notch-agent-filter.json")
    }
    private static func loadNotchHiddenKinds() -> Set<String> {
        guard let data = try? Data(contentsOf: notchFilterURL),
              let list = try? JSONDecoder().decode([String].self, from: data) else { return [] }
        return Set(list)
    }
    private func notchShows(_ s: ClaudeSession) -> Bool { !notchHiddenKinds.contains(s.platformID) }

    private func toggleNotchPlatform(_ id: String) {
        if notchHiddenKinds.contains(id) { notchHiddenKinds.remove(id) } else { notchHiddenKinds.insert(id) }
        if let data = try? JSONEncoder().encode(notchHiddenKinds.sorted()) {
            try? data.write(to: Self.notchFilterURL, options: .atomic)
        }
        log("notch: agent filter hides [\(notchHiddenKinds.sorted().joined(separator: ", "))]")
    }

    /// One chip per platform, with how many rows (live and finished) it has.
    private var notchPlatformFilters: [NotchStrip.Filter] {
        let all = AgentPad.visible(claudeRegistry.ordered) + claudeRegistry.recentEnded
        let counts = Dictionary(grouping: all, by: \.platformID).mapValues(\.count)
        return Self.notchPlatforms.map {
            NotchStrip.Filter(id: $0.id, title: $0.name, on: !notchHiddenKinds.contains($0.id),
                              count: counts[$0.id] ?? 0)
        }
    }

    /// Rows the filter is hiding right now, live and finished alike.
    private var notchHiddenCount: Int {
        guard !notchHiddenKinds.isEmpty else { return 0 }
        return AgentPad.visible(claudeRegistry.ordered).filter { !notchShows($0) }.count
            + claudeRegistry.recentEnded.filter { !notchShows($0) }.count
    }
    /// Only the LIVE rows earn a dot in the collapsed strip and a live card in
    /// the list — the folded ones (idle-long, or an autonomous Grok bot merely
    /// running) belong under the Recent divider, not as menu-bar lights.
    private var stripLive: [ClaudeSession] { stripSessions.filter { !AgentPad.isRecent($0) } }
    private var stripRecent: [ClaudeSession] { stripSessions.filter(AgentPad.isRecent) }

    /// One card for a session, shared by the live list and the Recent section
    /// so a row looks the same wherever it lands.
    private func agentCard(for s: ClaudeSession) -> NotchStrip.Card {
        var card = NotchStrip.Card(
            title: s.label,
            subtitle: Self.activityLine(for: s),
            accent: AgentPadView.stateColor(s.state),
            repo: s.projectName,
            state: s.state.chip,
            model: s.model,
            branch: s.branch,
            metrics: Self.metricsLine(for: s))
        card.icon = AgentPad.agentIcon(for: s)
        card.kind = s.kindChip
        card.isRecent = AgentPad.isRecent(s)
        card.elapsed = card.isRecent
            ? Elapsed.format(Date().timeIntervalSince(s.stateChanged)) + " ago"
            : Elapsed.format(Date().timeIntervalSince(s.startedAt ?? s.started))
        if card.isRecent {
            // A folded row has one control: ✕ clears it until it speaks again.
            card.actionsAlways = true
            card.actions = [("✕", nil, { [weak self] in self?.claudeRegistry.dismissSession(s.id) })]
        } else if !s.isWatchOnly {
            if s.state == .needsPermission {
                card.actionsAlways = true
                card.actions = [
                    ("✓", NSColor(srgbRed: 0.35, green: 0.75, blue: 0.45, alpha: 1),
                     { [weak self] in self?.handleAgentPadAction(s, .accept) }),
                    ("✕", NSColor(srgbRed: 0.95, green: 0.3, blue: 0.3, alpha: 1),
                     { [weak self] in self?.handleAgentPadAction(s, .deny) }),
                ]
            } else {
                card.actions = [
                    ("✱", nil, { [weak self] in self?.popNotchRowMenu(for: s) }),
                    ("✎", nil, { [weak self] in self?.handleAgentPadAction(s, .prompt) }),
                    ("⇆", nil, { [weak self] in self?.handleAgentPadAction(s, .cycleMode) }),
                    ("■", nil, { [weak self] in self?.handleAgentPadAction(s, .interrupt) }),
                ]
            }
        }
        return card
    }

    /// Line 3 of a notch row: what a running session is doing right now, the
    /// ask or the error while it waits — and nothing at all when it is idle.
    static func activityLine(for s: ClaudeSession) -> String {
        switch s.state {
        case .busy:
            return s.activity ?? ""
        case .needsPermission, .needsInput, .error:
            return s.detail.isEmpty ? "" : s.detail.replacingOccurrences(of: "\n", with: " ")
        case .idle, .unseen:
            return ""
        }
    }

    /// "28 msgs · 50.4k tok", with a + on both when the transcript was folded
    /// from its tail and the counts are lower bounds.
    static func metricsLine(for s: ClaudeSession) -> String {
        guard s.msgs > 0 else { return "" }
        let plus = s.statsPartial == true ? "+" : ""
        return "\(s.msgs)\(plus) msgs · \(compactTokens(s.tokens))\(plus) tok"
    }

    /// The watch-only fleets (Codex, Cursor, Grok Bot) re-derive their rows
    /// from disk on request. Until now only the OPEN Agent Pad asked them to,
    /// so with the pad closed the notch showed a stale or empty fleet.
    private func refreshWatchers() {
        if config.agentPadCodex { CodexWatcher.refresh(into: claudeRegistry) }
        if config.agentPadCursor { CursorWatcher.refresh(into: claudeRegistry) }
        if config.agentPadGrok { GrokBotWatcher.refresh(into: claudeRegistry) }
    }
    private var watcherTimer: Timer?

    private func startNotchStrip() {
        // Pads that were parked in the notch move to an ordinary anchor — the
        // strip is the only citizen of the housing now. What was in the notch
        // stays in the notch, as a published mark.
        if !config.notchStripMigrated {
            let moved = PadPlacement.migrateNotchAnchors()
            if moved.contains("agent") { config.notchAgents = true; config.notchStrip = true }
            config.notchStripMigrated = true
            config.save()
            if !moved.isEmpty { log("notch: migrated \(moved.sorted().joined(separator: ", ")) off the berths") }
        }

        notchStrip.onLog = { msg in log(msg) }
        notchStrip.register(NotchStrip.Source(
            id: "agents", priority: 0, maxMarks: 5,
            marks: { [weak self] in
                // Only LIVE rows are dots — a folded row is not a menu-bar light.
                (self?.stripLive ?? []).map { s in
                    NotchStrip.Mark(
                        color: AgentPadView.stateColor(s.state),
                        // The colour already says needs-you (terracotta / red);
                        // a white ring on top read as a second, different
                        // signal. The ring is a quota-only cue now.
                        ring: false,
                        dim: s.state == .idle && s.stateChanged.timeIntervalSinceNow < -3600,
                        tooltip: "\(s.projectName) · \(s.state.label)")
                }
            },
            card: { [weak self] i in
                guard let self, i < self.stripLive.count else { return nil }
                return self.agentCard(for: self.stripLive[i])
            },
            // Row click = focus that session's terminal, the same thing the
            // pad's own row click does. The notch does not launch the pad.
            activate: { [weak self] i in
                guard let self, i >= 0, i < self.stripLive.count else { return }
                self.handleAgentPadAction(self.stripLive[i], .focus)
            },
            // The band header: how many rows want attention or are working.
            header: { [weak self] in
                let active = (self?.stripLive ?? []).filter {
                    $0.state == .busy || $0.state == .needsPermission || $0.state == .needsInput
                }.count
                return (title: "Agents", active: active)
            },
            // Under the Recent divider: the folded rows (idle-long, and Grok bots
            // merely running) first, then finished sessions (tombstones).
            recent: { [weak self] in
                guard let self else { return [] }
                let folded = self.stripRecent.map { self.agentCard(for: $0) }
                let ended = self.claudeRegistry.recentEnded.filter(self.notchShows).map { s -> NotchStrip.Card in
                    var card = NotchStrip.Card(
                        title: s.label, subtitle: "", accent: NSColor(white: 0.55, alpha: 1),
                        repo: s.projectName, state: "", model: s.model, branch: s.branch,
                        metrics: Self.metricsLine(for: s))
                    card.icon = AgentPad.agentIcon(for: s)
                    card.kind = s.kindChip
                    card.elapsed = s.endedAt.map { Elapsed.format(Date().timeIntervalSince($0)) + " ago" } ?? ""
                    card.actionsAlways = true
                    card.actions = [("✕", nil, { [weak self] in self?.claudeRegistry.dismissSession(s.id) })]
                    return card
                }
                // Everything filtered out: one row saying so, so the list (and
                // its filter chips) stays reachable instead of folding away.
                if folded.isEmpty, ended.isEmpty, self.stripLive.isEmpty, self.notchHiddenCount > 0 {
                    let n = self.notchHiddenCount
                    return [NotchStrip.Card(
                        title: "Tick a platform above to show it", subtitle: "",
                        accent: NSColor(white: 0.55, alpha: 1),
                        repo: "\(n) hidden by the filter")]
                }
                return folded + ended
            },
            // The ↻ in the band: drop dead rows, catch sessions the hooks missed.
            refresh: { [weak self] in
                self?.claudeRegistry.pruneDead()
                self?.claudeRegistry.refreshDiscovered()
                self?.refreshWatchers()
            },
            filters: { [weak self] in self?.notchPlatformFilters ?? [] },
            toggleFilter: { [weak self] id in self?.toggleNotchPlatform(id) }))

        notchStrip.register(NotchStrip.Source(
            id: "quota", priority: 10, maxMarks: 1,
            marks: { [weak self] in
                guard let self, let worst = Self.worstQuota() else { return [] }
                // Silent until it is news: a dot parked in the menu bar
                // permanently is exactly the flourish this app avoids.
                guard worst >= self.config.notchQuotaAt else { return [] }
                let color = worst >= 90 ? NSColor(srgbRed: 0.95, green: 0.3, blue: 0.3, alpha: 1)
                                        : NSColor(srgbRed: 0.85, green: 0.47, blue: 0.34, alpha: 1)
                let stale = (UsageReader.shared.fetchedAt.map { Date().timeIntervalSince($0) > 7200 }) ?? true
                return [NotchStrip.Mark(color: color, ring: worst >= 90, dim: stale,
                                        tooltip: "quota \(worst)% used")]
            },
            card: { _ in
                guard let worst = Self.worstQuota() else { return nil }
                let window = UsageReader.shared.providers
                    .flatMap { p in p.windows.map { (p.name, $0) } }
                    .max { $0.1.usedPercent < $1.1.usedPercent }
                return NotchStrip.Card(
                    title: "",
                    subtitle: window?.1.resetDescription ?? "",
                    accent: worst >= 90 ? NSColor(srgbRed: 0.95, green: 0.3, blue: 0.3, alpha: 1)
                                        : NSColor(srgbRed: 0.85, green: 0.47, blue: 0.34, alpha: 1),
                    repo: "Quota",
                    state: "\(worst)%",
                    metrics: [window?.0, window?.1.label].compactMap { $0 }
                        .filter { !$0.isEmpty }.joined(separator: " · "))
            },
            // Quota's detail already lives on its row; a click just closes.
            activate: { _ in }))

        registerNotchModules()

        // ONE owner for the reader's single update closure, fanned out here.
        UsageReader.shared.onUpdate = { [weak self] in
            self?.agentPad.usageDidUpdate()
            self?.notchStrip.refresh()
        }
        applyNotchConfig()
        notchStrip.start()
        // The notch shows the fleet without the pad, so the watchers need a
        // heartbeat of their own — 10s like the pad's tick, only while the
        // notch's agents source is on.
        watcherTimer = Timer.scheduledTimer(withTimeInterval: 10, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.config.notchStrip, self.config.notchAgents else { return }
                self.refreshWatchers()
            }
        }
        refreshWatchers()
    }

    /// Panels the notch hosts. ONE ordered list, and the order here is the
    /// order on screen — the always-on tiles used to be appended after the
    /// gated loop, which meant the row's order was decided by the gating
    /// mechanism rather than by what a person reaches for.
    ///
    /// The run of it: what can I do (Hotkeys, Snap) · what is going on outside
    /// this machine (Clock, Calendar, Weather — the most glanceable, so they
    /// ride early) · what am I working with (Agent Pad, Macro Pad, Shelf, Ask) ·
    /// how is the machine itself (Usage, System, Disk, Camera) · and the way
    /// into Settings, which stays last because it is the exit.
    private func registerNotchModules() {
        // `gated: false` means the tile is always registered — a notch on
        // screen should always reach its pads and its own settings, whatever
        // `notchModules` says.
        let all: [(id: String, gated: Bool, module: NotchStrip.Module)] = [
            ("hotkeys", true, .init(id: "hotkeys", glyph: "⌨", symbol: "keyboard", title: "Hotkeys", height: 300) { [weak self] in
                // Same shape toggleCheatSheet builds, so the module and the
                // hold+Q sheet can never drift apart.
                let conns = (self?.config.connections ?? [])
                    .filter { !$0.endpoint.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
                    .map { (key: $0.leaderKey, name: $0.name) }
                return HotkeysModuleView(hotkeyName: self?.config.hotkey.displayName ?? "hotkey",
                                         connections: conns)
            }),
            ("snap", true, .init(id: "snap", glyph: "▦", symbol: "rectangle.split.2x2", title: "Snap", height: 210) {
                SnapModuleView()
            }),
            ("clock", true, .init(id: "clock", glyph: "◷", symbol: "clock", title: "Clock", height: 150) { [weak self] in
                ClockModuleView(zones: self?.config.notchClockZones ?? [])
            }),
            ("calendar", true, .init(id: "calendar", glyph: "▤", symbol: "calendar", title: "Calendar", height: 216) {
                CalendarModuleView(frame: .zero)
            }),
            ("timers", true, .init(id: "timers", glyph: "◵", symbol: "timer", title: "Timers", height: 190) {
                TimersModuleView(frame: .zero)
            }),
            ("weather", true, .init(id: "weather", glyph: "☀", symbol: "sun.max", title: "Weather", height: 270) { [weak self] in
                WeatherModuleView(places: self?.config.weatherPlaces ?? [],
                                  fahrenheit: self?.config.weatherFahrenheit ?? true)
            }),
            // Agent Pad is a LIST tile: hovering it shows the agent list right
            // in the notch (the same view a session dot opens); only when the
            // agents source is off does it fall back to toggling the floating
            // pad. Macro Pad and Shelf are ACTION tiles — floating panels with
            // their own docks, so the tile toggles them and folds the notch,
            // exactly as hold+B and hold+Y do. The shelf cannot be hosted at
            // all: the notch folds on hover-out and would drop a drag mid-air.
            ("agentpad", false, .init(id: "agentpad", glyph: "◫", symbol: "terminal", title: "Agent Pad", height: 0,
                                      make: { NSView() },
                                      open: { [weak self] in self?.toggleAgentPad() },
                                      list: "agents")),
            ("macropad", false, .init(id: "macropad", glyph: "⊞", symbol: "square.grid.2x2", title: "Macro Pad", height: 0,
                                      make: { NSView() },
                                      open: { [weak self] in self?.toggleMacroPad() })),
            ("shelf", false, .init(id: "shelf", glyph: "⊟", symbol: "tray.and.arrow.down", title: "Shelf", height: 0,
                                   make: { NSView() },
                                   open: { [weak self] in self?.toggleShelf() })),
            ("meetings", false, .init(id: "meetings", glyph: "✎", symbol: "waveform.and.mic", title: "Meetings", height: 0,
                                      make: { NSView() },
                                      open: { [weak self] in self?.openMeetingNotes() })),
            ("chat", true, .init(id: "chat", glyph: "✦", symbol: "sparkles", title: "Ask", height: 200, make: { [weak self] in
                ChatModuleView(model: self?.config.claudeModel ?? "claude-haiku-4-5",
                               openFull: { [weak self] text in self?.openChat(with: text) })
            }, wantsKeyboard: true)),
            ("usage", true, .init(id: "usage", glyph: "◔", symbol: "gauge.medium", title: "Usage", height: 230) {
                UsageModuleView()
            }),
            ("system", true, .init(id: "system", glyph: "❖", symbol: "cpu", title: "System", height: 274) {
                SystemModuleView(frame: .zero)
            }),
            ("disk", true, .init(id: "disk", glyph: "☰", symbol: "internaldrive", title: "Disk", height: 214) {
                DiskModuleView(frame: .zero)
            }),
            ("camera", true, .init(id: "camera", glyph: "◉", symbol: "camera", title: "Camera", height: 274, make: { [weak self] in
                CameraModuleView(deviceID: self?.config.notchCameraDeviceID ?? "",
                                 mirrored: self?.config.notchCameraMirror ?? true,
                                 remember: { [weak self] id, mirror in
                                     guard let self else { return }
                                     self.config.notchCameraDeviceID = id
                                     self.config.notchCameraMirror = mirror
                                     self.config.save()
                                 })
            }, clickOnly: true)),
            // Settings rides LAST: an action tile, not a hosted panel — it
            // opens the real 860pt window and folds the notch away. Routed
            // through the responder chain to AppDelegate, the same path the
            // menu-bar "Settings…" item takes.
            ("settings", false, .init(id: "settings", glyph: "⚙", symbol: "gearshape", title: "Settings", height: 0,
                                      make: { NSView() },
                                      open: { NSApp.sendAction(#selector(AppDelegate.showSettings(_:)),
                                                               to: nil, from: nil) })),
        ]
        for entry in all where !entry.gated || config.notchModules.contains(entry.id) {
            notchStrip.registerModule(entry.module)
        }
    }

    /// The ✱ menu for a notch row. Built here rather than borrowed from the
    /// pad: the pad's version pops inside its own view and routes through an
    /// `onAction` closure that only exists while the pad is presented, so a
    /// notch-only user would get a menu whose items did nothing.
    private func popNotchRowMenu(for session: ClaudeSession) {
        let menu = NSMenu()
        let header = NSMenuItem(title: session.displayTitle, action: nil, keyEquivalent: "")
        header.isEnabled = false
        menu.addItem(header)
        menu.addItem(.separator())
        if !session.isWatchOnly {
            for (title, alias) in [("Switch to Opus 4.8", "opus"),
                                   ("Switch to Sonnet 5", "sonnet"),
                                   ("Switch to Haiku 4.5", "haiku")] {
                let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
                item.representedObject = alias
                item.target = nil
                menu.addItem(item)
                item.isEnabled = true
                item.action = #selector(NotchMenuTarget.fire(_:))
            }
            menu.addItem(.separator())
            let picker = NSMenuItem(title: "Model & Effort Picker…", action: #selector(NotchMenuTarget.fire(_:)), keyEquivalent: "")
            picker.representedObject = "picker"
            menu.addItem(picker)
            menu.addItem(.separator())
        }
        let close = NSMenuItem(title: "Close Chat", action: #selector(NotchMenuTarget.fire(_:)), keyEquivalent: "")
        close.representedObject = "close"
        menu.addItem(close)

        let target = NotchMenuTarget { [weak self] key in
            guard let self else { return }
            switch key {
            case "picker": self.handleAgentPadAction(session, .modelPicker)
            case "close": self.handleAgentPadAction(session, .closeChat)
            default: self.handleAgentPadAction(session, .setModel(key))
            }
        }
        notchMenuTarget = target   // menus don't retain their target
        for item in menu.items where item.action != nil { item.target = target }
        menu.popUp(positioning: nil, at: NSEvent.mouseLocation, in: nil)
    }

    /// 50421 → "50.4k" — same shortening the pad's rows use.
    private static func compactTokens(_ n: Int) -> String {
        if n >= 1_000_000 { return String(format: "%.1fM", Double(n) / 1_000_000) }
        if n >= 1_000 { return String(format: "%.1fk", Double(n) / 1_000) }
        return "\(n)"
    }

    private static func worstQuota() -> Int? {
        UsageReader.shared.providers.flatMap(\.windows).map(\.usedPercent).max()
    }

    func applyNotchConfig() {
        var on: Set<String> = []
        if config.notchAgents { on.insert("agents") }
        if config.notchQuota { on.insert("quota") }
        notchStrip.apply(master: config.notchStrip, enabled: on)
    }


    func toggleAgentPad() {
        interruptDictation()
        if agentPad.isVisible {
            agentPad.dismiss()   // onDismiss snapshots what was waiting — it stays closed
            return
        }
        guard config.agentPad else {
            overlay.showError("Agent Pad is off — enable it in Settings ▸ Agent Pad")
            return
        }
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) } ?? NSScreen.main
        openAgentPad(on: screen)
    }

    /// Build and show the Agent Pad panel. Shared by the manual hotkey/menu
    /// toggle and the automatic reveal when a permission needs the user.
    private func openAgentPad(on screen: NSScreen?) {
        overlay.hide()
        padClosedByUser = false   // pad is up again — auto-reveal is back in play
        claudeRegistry.pruneDead()
        claudeRegistry.refreshDiscovered()  // catch silent sessions on every open
        refreshWatchers()
        guard let screen else { return }
        agentPad.present(
            sessions: claudeRegistry.ordered, dark: config.appearance.isDark, screen: screen,
            hotkeyName: config.hotkey.displayName, hooksInstalled: ClaudeHooksInstaller.isInstalled(),
            onAction: { [weak self] session, action in self?.handleAgentPadAction(session, action) }
        )
    }

    private func handleAgentPadAction(_ session: ClaudeSession, _ action: AgentPad.Action) {
        // Watch-only rows (Codex, Cursor): focus and close are the whole
        // surface — there is no injection channel into an Electron app.
        if session.isWatchOnly {
            switch action {
            case .focus:
                log("agentpad: row click → focus \(session.kind ?? "?") \(session.displayTitle)")
                if session.isGrok { GrokBotWatcher.focus() } else if session.isCursor { CursorWatcher.focus() } else { CodexWatcher.focus() }
                overlay.showResult("→ \(session.displayTitle)")
            case .closeChat:
                claudeRegistry.dismissSession(session.id)
                overlay.showResult("Closed · \(session.displayTitle)")
            default:
                break
            }
            return
        }
        switch action {
        case .focus:
            log("agentpad: row click → focus \(session.projectName) [\(session.id.prefix(8))]")
            ClaudeInjector.focus(session)
            overlay.showResult("→ \(session.projectName)")
        case .accept:
            ClaudeInjector.sendControl(session, .acceptYes) { [weak self] err in
                if let err { self?.overlay.showError("Approve failed — \(err)") }
                else { self?.overlay.showSuccess("Approved · \(session.projectName)") }
            }
        case .deny:
            ClaudeInjector.sendControl(session, .denyEscape) { [weak self] err in
                if let err { self?.overlay.showError("Deny failed — \(err)") }
                else { self?.overlay.showResult("Denied · \(session.projectName)") }
            }
        case .cycleMode:
            ClaudeInjector.sendControl(session, .cycleMode) { [weak self] err in
                if let err { self?.overlay.showError("Mode switch failed — \(err)") }
            }
        case .interrupt:
            ClaudeInjector.sendControl(session, .interrupt) { [weak self] err in
                if let err { self?.overlay.showError("Interrupt failed — \(err)") }
                else { self?.overlay.showResult("Interrupted · \(session.projectName)") }
            }
        case .prompt:
            openAgentPrompt(session)
        case .closeChat:
            claudeRegistry.dismissSession(session.id)
            overlay.showResult("Closed · \(session.projectName)")
        case .setModel(let alias):
            ClaudeInjector.send(session, text: "/model \(alias)") { [weak self] err in
                if let err { self?.overlay.showError("Model switch failed — \(err)") }
                else { self?.overlay.showSuccess("/model \(alias) → \(session.projectName)") }
            }
        case .modelPicker:
            // The /model dialog carries the effort selector; put the session in
            // front so the arrow keys land in it.
            ClaudeInjector.focus(session)
            ClaudeInjector.send(session, text: "/model") { [weak self] err in
                if let err { self?.overlay.showError("Couldn't open the picker — \(err)") }
            }
        case .modelMenu:
            break   // consumed in the view — the ✱ button pops the menu itself
        }
    }

    /// The prompt box for a session — the Quick Capture panel, so typing AND
    /// hold-to-dictate both already work. Submit types the text into the
    /// session's terminal and presses Return.
    private func openAgentPrompt(_ session: ClaudeSession) {
        interruptDictation()
        overlay.hide()
        let priorApp = NSWorkspace.shared.frontmostApplication
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) } ?? NSScreen.main
        guard let screen else { return }
        quickCapture.present(
            dark: config.appearance.isDark, screen: screen, title: "→ \(session.projectName)",
            onSubmit: { [weak self] text in
                ClaudeInjector.send(session, text: text) { err in
                    if let err {
                        self?.overlay.showError("Send failed — \(err)")
                    } else {
                        self?.overlay.showSuccess("Sent → \(session.projectName)")
                        priorApp?.activate()
                    }
                }
            },
            onCancel: { priorApp?.activate() }
        )
    }

    /// Menu action: merge the Agent Pad hooks into ~/.claude/settings.json.
    func installClaudeHooks() {
        do {
            let summary = try ClaudeHooksInstaller.install(port: config.agentPadPort)
            overlay.showSuccess("Claude Code hooks installed")
            log("controller: \(summary)")
        } catch {
            overlay.showError("Hook install failed: \(error.localizedDescription)")
        }
    }

    /// hold + digit while the pad is open: fire that button without clicking.
    private func fireMacroPadDigit(_ index: Int) {
        // The leader-down already started a recording — drop it, or release
        // would leave the state machine wedged in .recording (windowMode
        // release dispatches .windowEnd, never .up/.cancel).
        interruptDictation()
        // Same funnel as a click: key handoff → onAction (runMacroButton) →
        // fire-once for a summoned pad.
        macroPad.fireButton(index)
    }

    /// Runs are chained so rapid leader-digit fires queue and execute in order
    /// — two macros must never interleave their synthesized keystrokes.
    private var macroChain: Task<Void, Never>?

    /// Run one macro button: an "open" step — chord, or a `menuPath` clicked
    /// via Accessibility when the app has no shortcut for the action — then
    /// (delay) → typed text → (delay) → Return. Focus can drift between
    /// render and click, so the profile's app is re-activated first if
    /// something else slipped in front.
    private func runMacroButton(_ button: Config.MacroButton, targetBundleID: String) {
        let stepMs = max(config.macroPadStepDelayMs, 100)
        let menuPath = button.menuPath.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
        // A hand-edited profile with a typo'd chord must abort — skipping just
        // the chord would type the folder name + Return straight into the email.
        let chord = MacroPad.parseChord(button.chord)
        if !button.chord.isEmpty, chord == nil {
            overlay.showError("Macro “\(button.title)” has an unrecognized chord — fix it in config.json")
            return
        }
        // An Outlook folder move: the pad learns where this sender's mail
        // goes. The sender is read BEFORE the move (the selection changes once
        // the message is gone) and recorded once the move was sent.
        let isOutlookMove = targetBundleID == OutlookReader.bundleID
            && button.menuPath == Config.MacroButton.moveMenuPath && !button.text.isEmpty
        let store = self.store
        let prev = macroChain
        macroChain = Task { @MainActor in
            await prev?.value
            // The trigger may still be physically held (a leader digit, or a
            // habit-held ⌥⇧ after a click) — synthesized keystrokes must not
            // inherit it. Abort loudly rather than post a polluted chord.
            guard await self.modifiersCleared(timeout: 8) else {
                self.overlay.showError("“\(button.title)” skipped — a modifier key never released")
                return
            }
            guard let target = NSRunningApplication
                .runningApplications(withBundleIdentifier: targetBundleID).first else {
                self.overlay.showError("\(targetBundleID) isn't running")
                return
            }
            if NSWorkspace.shared.frontmostApplication?.bundleIdentifier != targetBundleID {
                target.activate()
                try? await Task.sleep(nanoseconds: UInt64(stepMs) * 1_000_000)
            }
            let pid = target.processIdentifier
            // Off the main actor (awaited, so the chain stays serial):
            // typeText/postKey pace themselves with usleep, which must not
            // stall the app's UI mid-macro.
            await Task.detached(priority: .userInitiated) { [weak self] in
                let sender = isOutlookMove ? (OutlookReader.currentMessage()?.fromAddress ?? "") : ""
                func remember() {
                    guard isOutlookMove else { return }
                    store.noteFolderUse(folder: button.text)   // the learned Favorites
                    guard !sender.isEmpty else { return }
                    store.rememberFolder(sender: sender, folder: button.text)
                    log("macropad: remembered “\(button.text)” for mail from \(sender.split(separator: "@").last.map(String.init) ?? "?")")
                }
                var viaPicker = false
                let focusBefore = Inserter.focusedElement(pid: pid)
                if !menuPath.isEmpty, !button.text.isEmpty {
                    // A menu with a folder name to hit (Outlook's Move): click
                    // the matching submenu item directly rather than typing —
                    // an open menu treats keystrokes as item-jump, not a
                    // filter, so typing here can land on the wrong command.
                    switch Inserter.clickMenuItemMatching(pid: pid, path: menuPath, name: button.text) {
                    case .matched:
                        remember()
                        return   // the click alone completed the move
                    case .openedPicker:
                        viaPicker = true   // a real dialog is open now — type into it below
                    case .notFound:
                        if let self {
                            await MainActor.run {
                                self.overlay.showError("“\(button.title)” — couldn't find “\(button.text)” under \(menuPath.joined(separator: " ▸ "))")
                            }
                        }
                        return
                    }
                } else if !menuPath.isEmpty {
                    guard Inserter.clickMenuItem(pid: pid, path: menuPath) else {
                        if let self {
                            await MainActor.run {
                                self.overlay.showError("“\(button.title)” — couldn't find \(menuPath.joined(separator: " ▸ ")) in the menu bar")
                            }
                        }
                        return
                    }
                } else if let chord {
                    Inserter.postKey(chord.key, flags: chord.flags)
                }
                if !button.text.isEmpty {
                    // The picker's search box must hold the caret before we
                    // type: wait for it (a NEW text field focused, not the one
                    // focused before the menu press) rather than trust a fixed
                    // delay — a slow Outlook otherwise got half the name, a
                    // fast one waited for nothing. Timeout → the old delay.
                    if viaPicker, Inserter.waitForFocusedTextField(pid: pid, before: focusBefore, timeout: 1.5) {
                        try? await Task.sleep(nanoseconds: 80_000_000)
                    } else {
                        try? await Task.sleep(nanoseconds: UInt64(stepMs) * 1_000_000)
                    }
                    Inserter.typeText(button.text)
                }
                if button.pressReturn {
                    try? await Task.sleep(nanoseconds: UInt64(stepMs) * 1_000_000)
                    Inserter.postKey(CGKeyCode(36 /* kVK_Return */), flags: [])
                }
                if viaPicker { remember() }
            }.value
        }
    }

    /// True once no physical modifier (Fn included) remains down. While the
    /// leader hotkey itself is still held this waits INDEFINITELY — queued
    /// leader-digit macros must flush whenever the user finally lets go, no
    /// matter how long they kept filing. The timeout only counts once the
    /// leader is up (a stuck-flags guard, not a patience limit).
    private func modifiersCleared(timeout: TimeInterval) async -> Bool {
        var deadline = Date().addingTimeInterval(timeout)
        while true {
            let f = CGEventSource.flagsState(.combinedSessionState)
            let down = f.contains(.maskShift) || f.contains(.maskCommand)
                    || f.contains(.maskControl) || f.contains(.maskAlternate)
                    || f.contains(.maskSecondaryFn)
            if !down { return true }
            if hotkey?.held == true { deadline = Date().addingTimeInterval(timeout) }
            if Date() >= deadline { return false }
            try? await Task.sleep(nanoseconds: 25_000_000)
        }
    }

    /// Build the tap's keyCode→connectionId leader map from the configured
    /// connections (skipping any with an unusable leader letter).
    static func leaderMap(_ conns: [Config.Connection]) -> [Int64: String] {
        var m: [Int64: String] = [:]
        for c in conns where !c.endpoint.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            if let kc = HotkeyMonitor.keyCode(forLetter: c.leaderKey) { m[kc] = c.id }
        }
        return m
    }

    /// hold + D: a small menu of document types at the cursor. The chosen blank
    /// doc is created in the frontmost Finder window's folder, then revealed and
    /// selected so it can be renamed. Reading the Finder folder uses Apple Events
    /// (an Automation prompt the first time).
    private func openNewDocMenu() {
        let folder = NewDocTemplates.currentFinderFolder()
        guard let folder else {
            overlay.showError("Open a Finder window first (or allow Automation for Finder)")
            return
        }
        let menu = NSMenu()
        menu.addItem(withTitle: "New Document in \(folder.lastPathComponent)", action: nil, keyEquivalent: "")
            .isEnabled = false
        menu.addItem(.separator())
        for (i, type) in NewDocTemplates.DocType.allCases.enumerated() {
            let item = NSMenuItem(title: type.menuTitle, action: #selector(createNewDoc(_:)),
                                  keyEquivalent: "\(i + 1)")
            item.keyEquivalentModifierMask = []
            item.target = self
            item.representedObject = ["type": type.rawValue, "folder": folder.path]
            menu.addItem(item)
        }
        menu.popUp(positioning: nil, at: NSEvent.mouseLocation, in: nil)
    }

    @objc private func createNewDoc(_ sender: NSMenuItem) {
        guard let info = sender.representedObject as? [String: String],
              let raw = info["type"], let type = NewDocTemplates.DocType(rawValue: raw),
              let path = info["folder"] else { return }
        do {
            let url = try NewDocTemplates.create(type, in: URL(fileURLWithPath: path, isDirectory: true))
            NSWorkspace.shared.activateFileViewerSelecting([url])   // reveal + select in Finder
            overlay.showSuccess("Created \(url.lastPathComponent)")
        } catch {
            overlay.showError("Couldn't create the document: \(error.localizedDescription)")
        }
    }

    /// hold + <leader>: Quick Capture for a specific connection. Open a small input
    /// panel; the typed/dictated line is POSTed to that connection's endpoint. The
    /// frontmost app is remembered so focus returns to it.
    private func openQuickCapture(connectionId: String) {
        interruptDictation()
        overlay.hide()
        guard let conn = config.connections.first(where: { $0.id == connectionId }),
              !conn.endpoint.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            overlay.showError("Set up this connection in Settings ▸ Connections")
            return
        }
        let priorApp = NSWorkspace.shared.frontmostApplication
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) } ?? NSScreen.main
        guard let screen else { return }
        quickCapture.present(
            dark: config.appearance.isDark, screen: screen, title: conn.name,
            onSubmit: { text in self.sendCapture(text, connection: conn, restore: priorApp) },
            onCancel: { priorApp?.activate() }
        )
    }

    /// POST the captured text to a connection. On success, a green toast and focus
    /// returns to the app you were in. On failure, re-open the panel pre-filled so
    /// the text isn't lost — no automatic retry (the endpoint has no idempotency key).
    private func sendCapture(_ text: String, connection conn: Config.Connection, restore: NSRunningApplication?) {
        let header = conn.authHeader.trimmingCharacters(in: .whitespacesAndNewlines)
        let token = Keychain.get(conn.tokenAccount) ?? ""
        // Inline fields: "call Rhett tomorrow p1 @calls" → title/priority/due/context.
        let parsed = CaptureParse.parse(text)
        overlay.showProcessing()
        Task {
            do {
                try await CloudPolish.postCapture(text: parsed.title, endpoint: conn.endpoint, header: header,
                                                  token: token, bodyTemplate: conn.bodyTemplate,
                                                  priority: parsed.priority, due: parsed.due,
                                                  dueTS: parsed.dueTS, context: parsed.context)
                await MainActor.run {
                    let extras = CaptureParse.summary(parsed)
                    self.overlay.showSuccess("Captured  \(parsed.title)\(extras.isEmpty ? "" : "  ·  \(extras)")")
                    restore?.activate()
                }
            } catch {
                await MainActor.run {
                    self.overlay.showError("\(conn.name) capture failed — check Settings ▸ Connections")
                    let mouse = NSEvent.mouseLocation
                    let screen = NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) } ?? NSScreen.main
                    if let screen {
                        self.quickCapture.present(
                            dark: self.config.appearance.isDark, screen: screen, title: conn.name, prefill: text,
                            onSubmit: { t in self.sendCapture(t, connection: conn, restore: restore) },
                            onCancel: { restore?.activate() }
                        )
                    }
                }
            }
        }
    }

    /// hold + H: clipboard history drawer. The drawer never takes focus, so the
    /// app you are in stays frontmost; the picked clip pastes there and stays on
    /// the clipboard (Win+V semantics).
    private func openClipboardHistory() {
        interruptDictation()
        overlay.hide()
        // hold + H again while the drawer is out slides it away and hands focus back.
        if clipboardPalette.isVisible {
            clipboardPalette.cancel()
            return
        }
        guard config.clipboardHistory else {
            overlay.showError("Clipboard history is off — enable it in Settings ▸ General")
            return
        }
        // The drawer is screen-tall and scrolls, so it carries far more than the
        // old nine-row palette; images are thumbnailed once as it opens.
        let clips = store.recentClips(50)
        guard !clips.isEmpty else {
            overlay.showError("No clipboard history yet — copy something first")
            return
        }
        guard let target = pasteTarget(key: "H") else { return }
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) } ?? NSScreen.main
        guard let screen else { return }
        clipboardPalette.present(
            clips: clips, dark: config.appearance.isDark, screen: screen,
            onPick: { clip in
                if let tv = target.ownBox {
                    // One of our own boxes: the clip goes on the clipboard (Win+V
                    // semantics) and the box pastes it itself — its own paste keeps
                    // only plain text and pictures.
                    log("clipboard history: pick → own text box")
                    if let png = clip.image {
                        Inserter.putImageOnClipboard(png)
                        self.store.addImageClip(png, label: clip.content)
                    } else {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(clip.content, forType: .string)
                        self.store.addClip(clip.content)
                    }
                    if tv.window?.isVisible == true { tv.paste(nil) } else { self.overlay.showError("That text box closed — the clip is on the clipboard") }
                    return
                }
                guard case .app(let app) = target else { return }
                app.activate()
                // let focus land back in the target field before the synthetic ⌘V
                DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(220)) {
                    if let png = clip.image {
                        Inserter.pasteImageLeavingOnClipboard(png)
                        self.store.addImageClip(png, label: clip.content)  // moves to the top
                    } else {
                        Inserter.pasteLeavingOnClipboard(clip.content)
                        self.store.addClip(clip.content)
                    }
                }
            },
            onCancel: { target.refocus() }
        )
    }

    /// Where a hold + P or hold + H pick lands: another app (clipboard swap +
    /// synthetic ⌘V), or one of Power Tools' own text boxes — Meeting Notes,
    /// Agenda, the Live Ask field — which take the text straight in, like
    /// dictation does (a synthetic ⌘V has no route into our own windows).
    enum PasteTarget {
        case app(NSRunningApplication)
        case own(NSTextView)

        var ownBox: NSTextView? { if case .own(let tv) = self { return tv }; return nil }

        @MainActor func refocus() {
            switch self {
            case .app(let app): app.activate()
            case .own(let tv): tv.window?.makeKeyAndOrderFront(nil); tv.window?.makeFirstResponder(tv)
            }
        }
    }

    /// Resolve the target NOW, before a drawer opens: the box with the cursor
    /// in our own key window, else the frontmost other app.
    private func pasteTarget(key: String) -> PasteTarget? {
        guard let app = NSWorkspace.shared.frontmostApplication else { return nil }
        let selfFront = app.bundleIdentifier == "com.grc.whisper"
        if let tv = OwnTextTarget.current(frontmostIsSelf: selfFront) { return .own(tv) }
        if selfFront {
            log("hold + \(key): Power Tools is in front but no text box has the cursor")
            overlay.showError("Click into a text box first, then hold + \(key)")
            return nil
        }
        return .app(app)
    }

    enum FileOp { case copy, cut, paste }

    /// hold + C / X / V: copy, cut (copy + mark for move), or paste files. Paste is a
    /// Finder "Move Item Here" (⌥⌘V) if the last action was a cut, else a plain ⌘V.
    /// A short delay lets the physical hotkey modifiers lift before we synthesize.
    /// hotkey + 3: capture the front window NOW (before the grid steals focus),
    /// then show a full-screen grid to draw where it goes.
    private func openGrid() {
        interruptDictation()
        overlay.hide()
        snapAssistRegion = nil; snapAssistExcludeWID = nil  // the grid replaces snap-assist for this hold
        // Power Tools' own windows (Meeting Notes…) are fair game too.
        guard let app = NSWorkspace.shared.frontmostApplication,
              let window = WindowManager.frontmostWindow() else {
            overlay.showError("Click into a window first, then hold + 3")
            return
        }
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) } ?? NSScreen.main
        guard let screen else { return }
        gridOverlay.present(
            screen: screen, cols: config.gridSize.cols, rows: config.gridSize.rows,
            dark: config.appearance.isDark,
            snap: { rect in WindowManager.setWindow(window, cocoaFrame: rect) },
            done: { Self.refocus(app, window) }
        )
    }

    /// hold + W: Moom-style snap palette — Fill/halves (⌥ quarters), thirds, and a
    /// mini-grid. Capture the front window NOW, before the palette steals focus.
    private func openWindowPalette() {
        interruptDictation()
        overlay.hide()
        snapAssistRegion = nil; snapAssistExcludeWID = nil  // the palette replaces snap-assist for this hold
        guard config.windowPalette else { return }
        guard let app = NSWorkspace.shared.frontmostApplication,
              let target = WindowManager.frontmostWindow() else {
            overlay.showError("Click into a window first, then hold + W")
            return
        }
        guard let screen = WindowManager.screen(of: target) ?? NSScreen.main else { return }
        let chips = store.layouts(3).map { entry -> (entry: LayoutEntry, label: String) in
            let count = WindowLayouts.decode(entry.json).count
            return (entry, "\(entry.name) · \(count)w")
        }
        windowPalette.present(
            dark: config.appearance.isDark,
            gridCols: config.gridSize.cols, gridRows: config.gridSize.rows,
            target: target, screen: screen,
            layouts: chips,
            onSaveLayout: { [weak self] in
                guard let self else { return }
                let items = WindowLayouts.snapshot()
                guard !items.isEmpty else { self.overlay.showError("No windows to save"); return }
                let f = DateFormatter()
                f.dateFormat = "MMM d · h:mm a"
                self.store.addLayout(name: f.string(from: Date()), json: WindowLayouts.encode(items))
                self.overlay.showResult("Layout saved · \(items.count) windows")
                app.activate()
            },
            onRestoreLayout: { [weak self] entry in
                let r = WindowLayouts.restore(WindowLayouts.decode(entry.json))
                self?.overlay.showResult("Restored \(r.restored) of \(r.total) windows")
            },
            done: { Self.refocus(app, target) }
        )
    }

    /// Hand focus back after a palette/grid: the other app, or — when the target
    /// was one of our own windows — that window.
    private static func refocus(_ app: NSRunningApplication, _ target: WindowManager.Target) {
        if case .own(let w) = target {
            NSApp.activate(ignoringOtherApps: true)
            w.makeKeyAndOrderFront(nil)
        } else {
            app.activate()
        }
    }

    /// Arrow/Return in window mode. Fires on each keydown; repeating the same
    /// direction cycles the size (½ → ⅓ → ⅔) so "tap ← ←" shrinks the left snap.
    private func handleWindow(_ move: WindowManager.Move) {
        interruptDictation()
        if move == .maximize {
            winLastMove = nil; winStep = 0; snapAssistRegion = nil  // no empty space to fill
            chainH = nil; chainV = nil
            if WindowManager.maximize() {
                overlay.showWindow(region: CGRect(x: 0, y: 0, width: 1, height: 1), label: "Maximize")
            } else { overlay.showError("No window to move") }
            return
        }
        let steps = config.snapSizes.steps
        if move == winLastMove {
            let next = (winStep + 1) % steps.count
            // Chained-corner unwind: cycling the same arrow past its last size
            // clears that axis and returns to the other axis's plain snap
            // (← ↑↑↑… goes ¼ → ⅓ → ⅔ → … → full-height Left ½ → ¼ …), so a
            // chain always cycles back out instead of trapping the window.
            let isVertical = (move == .up || move == .down)
            if next == 0, isVertical, chainV != nil, let h = chainH {
                chainV = nil
                winLastMove = nil
                applyEdgeSnap(edge: h.edge, f: h.f, fracLabel: h.label)
                return
            }
            if next == 0, !isVertical, chainH != nil, let v = chainV {
                chainH = nil
                winLastMove = nil
                applyEdgeSnap(edge: v.edge, f: v.f, fracLabel: v.label)
                return
            }
            winStep = next
        } else { winStep = 0; winLastMove = move }
        let (f, fracLabel) = steps[winStep]

        // Chain bookkeeping: remember this axis's constraint. If the OTHER axis
        // was already snapped this hold, the two combine into a corner (Moom's
        // "← then ↑ = top-left"). Same-axis repeats keep cycling sizes as before.
        switch move {
        case .left:     chainH = (.left, f, fracLabel)
        case .right:    chainH = (.right, f, fracLabel)
        case .up:       chainV = (.top, f, fracLabel)
        case .down:     chainV = (.bottom, f, fracLabel)
        case .maximize: return
        }
        if let h = chainH, let v = chainV {
            guard WindowManager.snapCorner(hEdge: h.edge, hFraction: h.f,
                                           vEdge: v.edge, vFraction: v.f) != nil else {
                overlay.showError("No window to move"); return
            }
            // The empty complement of a corner is L-shaped — Snap Assist sits out.
            snapAssistRegion = nil; snapAssistExcludeWID = nil
            let region = CGRect(x: h.edge == .left ? 0 : 1 - h.f,
                                y: v.edge == .top ? 0 : 1 - v.f,
                                width: h.f, height: v.f)
            let corner = "\(v.edge == .top ? "Top" : "Bottom") \(h.edge == .left ? "Left" : "Right")"
            let label = (h.f == 0.5 && v.f == 0.5) ? "\(corner) ¼" : "\(corner) \(h.label) × \(v.label)"
            overlay.showWindow(region: region, label: label)
            return
        }

        let edge: WindowManager.Edge
        switch move {
        case .left:  edge = .left
        case .right: edge = .right
        case .up:    edge = .top
        case .down:  edge = .bottom
        case .maximize: return
        }
        applyEdgeSnap(edge: edge, f: f, fracLabel: fracLabel)
    }

    /// Plain single-edge snap + Snap Assist bookkeeping + HUD (shared by the
    /// normal arrow path and the chained-corner unwind).
    private func applyEdgeSnap(edge: WindowManager.Edge, f: CGFloat, fracLabel: String) {
        let region: CGRect
        let name: String
        switch edge {
        case .left:   region = CGRect(x: 0, y: 0, width: f, height: 1);     name = "Left"
        case .right:  region = CGRect(x: 1 - f, y: 0, width: f, height: 1); name = "Right"
        case .top:    region = CGRect(x: 0, y: 0, width: 1, height: f);     name = "Top"
        case .bottom: region = CGRect(x: 0, y: 1 - f, width: 1, height: f); name = "Bottom"
        }
        guard let result = WindowManager.snap(edge: edge, fraction: f) else {
            overlay.showError("No window to move"); return
        }
        // Stash the empty (complement) region so Snap Assist can offer it on release.
        let vf = result.screen.visibleFrame
        let comp: CGRect
        switch edge {
        case .left:   comp = CGRect(x: vf.minX + vf.width * f, y: vf.minY, width: vf.width * (1 - f), height: vf.height)
        case .right:  comp = CGRect(x: vf.minX, y: vf.minY, width: vf.width * (1 - f), height: vf.height)
        case .top:    comp = CGRect(x: vf.minX, y: vf.minY, width: vf.width, height: vf.height * (1 - f))
        case .bottom: comp = CGRect(x: vf.minX, y: vf.maxY - vf.height * (1 - f), width: vf.width, height: vf.height * (1 - f))
        }
        // Only offer Snap Assist if we reliably know the snapped window's ID (else
        // we couldn't exclude it and it'd appear in — and get re-snapped by — its
        // own picker).
        if let wid = result.windowID {
            snapAssistRegion = comp
            snapAssistExcludeWID = wid
        } else {
            snapAssistRegion = nil
            snapAssistExcludeWID = nil
        }
        overlay.showWindow(region: region, label: "\(name) \(fracLabel)")
    }

    /// After the hotkey is released post-snap: offer the other on-screen windows to
    /// fill the empty side (Windows-style). Off if disabled or the gap is tiny.
    private func maybeSnapAssist() {
        guard config.snapAssist, let region = snapAssistRegion, let exclude = snapAssistExcludeWID else {
            snapAssistRegion = nil; snapAssistExcludeWID = nil; return
        }
        snapAssistRegion = nil; snapAssistExcludeWID = nil
        guard region.width > 120, region.height > 100 else { return }
        // The app whose window we just snapped — restore focus to it on cancel so
        // Power Tools (a .regular Dock app) isn't left wedged frontmost.
        let prevApp = NSWorkspace.shared.frontmostApplication
        snapAssist.present(
            in: region, excluding: exclude, dark: config.appearance.isDark,
            onPick: { cand in
                guard let ax = WindowManager.axWindow(pid: cand.pid, windowID: cand.windowID) else {
                    self.overlay.showError("Couldn't move that window")
                    prevApp?.activate()
                    return
                }
                NSRunningApplication(processIdentifier: cand.pid)?.activate()
                WindowManager.setWindow(ax, cocoaFrame: region)
                WindowManager.raise(ax)
            },
            onCancel: { prevApp?.activate() }
        )
    }

    private func fileClipboard(_ op: FileOp) {
        // File ops don't touch the dictation state machine; the caller already
        // cancels an active recording, so don't drop the op while .processing.
        let move = (op == .paste) && fileCutPending
        let label: String
        switch op {
        case .copy:  fileCutPending = false; label = "Copied"
        case .cut:   fileCutPending = true;  label = "Cut — hold + V to move it"
        case .paste: fileCutPending = false; label = move ? "Moved" : "Pasted"
        }
        overlay.showResult(label)
        // Wait until the physical hotkey modifiers are released before synthesizing,
        // or a still-held Shift/Ctrl leaks in (Shift+⌘C = Finder "Go to Computer", etc.).
        afterModifiersClear {
            switch op {
            case .copy, .cut: Inserter.fileCopy()
            case .paste: Inserter.filePaste(move: move)
            }
        }
    }

    /// Run `action` once no physical Shift/Command/Control/Option remains held (or
    /// after a timeout), so a synthesized keystroke isn't polluted by the hotkey.
    private func afterModifiersClear(timeout: TimeInterval = 0.8, _ action: @escaping () -> Void) {
        let deadline = Date().addingTimeInterval(timeout)
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 20_000_000)
            while true {
                let f = CGEventSource.flagsState(.combinedSessionState)
                let held = f.contains(.maskShift) || f.contains(.maskCommand)
                        || f.contains(.maskControl) || f.contains(.maskAlternate)
                if !held || Date() >= deadline { action(); return }
                try? await Task.sleep(nanoseconds: 25_000_000)
            }
        }
    }

    /// Open (or focus) the AI chat window. Optionally seed it with a message and send.
    private func meetingNotesController() -> MeetingNotesController {
        if let m = meetingNotes { return m }
        let m = MeetingNotesController(config: config)
        meetingNotes = m
        return m
    }

    /// Menu bar / notch tile: show the Meeting Notes window without recording.
    func openMeetingNotes() {
        interruptDictation()
        meetingNotesController().present()
    }

    /// hold + O: start recording a new meeting, or stop the running one (which
    /// finalizes the transcript and writes the enhanced notes).
    func toggleMeetingRecording() {
        let m = meetingNotesController()
        m.toggleRecording()
        m.present()
    }

    var isRecordingMeeting: Bool { meetingNotes?.isRecording ?? false }

    func openChat(with text: String = "") {
        if chat == nil { chat = ChatWindowController(config: config) }
        chat?.updateConfig(config)
        chat?.present()
        if !text.isEmpty { chat?.send(text) }
    }

    private func finishCycle() {
        cycle += 1 // invalidate any straggler continuations from this cycle
        state = .idle
        context = nil
        recordingStarted = nil
        startTask = nil
        dictatingIntoCapture = false
        dictatingIntoNotchAsk = false
        dictatingIntoOwnText = nil
        onStateChange?(.idle)
    }
}
