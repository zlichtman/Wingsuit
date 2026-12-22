import AppKit
import AVFoundation
import WingsuitKernel

/// Only foreground launches and explicit opens may start the microphone.
enum ComposerOpening {
    case launch, user, automatic

    /// When an opening starts listening: not at all, at once, or once the wings have landed.
    enum Listening { case no, now, afterLanding }

    func shouldListen(enabled: Bool, active: Bool, wasVisible: Bool) -> Bool {
        enabled && !wasVisible && (self == .user || (self == .launch && active))
    }

    /// While the wings are still `flying` up, listening waits for the landing: starting the
    /// microphone holds the main thread, and the breath begun mid-flight made the landing stutter.
    func listening(enabled: Bool, active: Bool, wasVisible: Bool, flying: Bool) -> Listening {
        guard shouldListen(enabled: enabled, active: active, wasVisible: wasVisible) else { return .no }
        return flying ? .afterLanding : .now
    }
}

/// A single Esc near the end of startup holds the handoff long enough to hear the second.
struct StartupEscapes {
    private var watch = EscapeWatch()
    private(set) var holdUntil: Moment?

    mutating func pressed(at time: Moment) -> Bool {
        let stop = watch.pressed(at: time)
        holdUntil = stop ? nil : time + .seconds(Tuning.escapeTwiceWithin)
        return stop
    }
}

/// The frame's behaviour. The wings live in the Dock icon. Showing the composer starts Wingsuit:
/// the wings lift off the icon, fly to wherever the owner keeps the composer, and settle on its
/// two ends. Stopping it flies them back into the same icon. The flight is never a command of
/// its own; it is what starting and stopping look like.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var state: ComposerFlight.Stage = .docked
    private var flight = ComposerFlight(.current)
    private var quitting = false
    private var art: WingArt?
    private let resources = WingArt.resourceDirectory()
    private var home = CGPoint.zero
    private var overlay: FlightOverlay?
    private lazy var capsule = CapsuleController()
    private let conversation = Conversation()
    /// Taking the picture of the screen before a request goes out.
    private var looking: Task<Void, Never>?
    private let voice = Voice()
    private lazy var cursor = AgentCursor(art: art)
    private let history = History(continuous: true)
    private let preferences = SettingsWindow()
    private var speaker: SpokenReplies { preferences.model.speaker }
    /// Everything the model writes and draws on the screen, its answers included.
    private let canvas = Canvas()
    private lazy var runner = TaskRunner(executor: Executor(), canvas: canvas, history: history)
    /// The last request spoken, so a follow-on fragment joins it instead of replacing it.
    private var correctionForPausedTask: UUID?
    /// The task that paused in this chat. The owner's next words go to it as an update; the model decides what they mean.
    private var pausedInChat: UUID?
    private var lastSpoken: (text: String, at: Date, pointing: [Pointing])?
    /// Withdraws an approval without accepting it.
    private var answerPending: (() -> Void)?
    /// Answers it with the owner's own words, a clear yes or no said or typed, and says how for
    /// History ("by voice").
    private var answerByWords: ((Bool, String) -> Void)?
    private var approvalRequiresClick = false
    /// When that approval question appeared: a typed answer counts only from 400 ms on, as a click.
    private var approvalAskedAt = Date.distantFuture
    /// The line shown under the bar when what the owner said did not answer the question.
    private var shownHint: String?
    /// Answers the model's question to the owner with their typed or spoken words (nil: skipped).
    private var informationPending: ((String?) -> Void)?

    /// Getting a control task ready (starting LM Studio) before the runner has it. Kept so Stop,
    /// Esc, a spoken "stop" and a change of the Control setting can cancel it.
    private var startingControl: Task<Void, Never>? {
        didSet { watchForStopDuringStartup() }
    }
    private var startupMonitors: [Any] = []
    private var startupEscapes = StartupEscapes()
    private var startingWords: [String] = []
    /// What the owner pointed at while saying those words.
    private var startingPointing: [Pointing] = []

    /// Whether Wingsuit is busy with a request.
    private var isBusy: Bool { runner.isRunning || conversation.isAnswering || looking != nil || startingControl != nil }
    /// Getting the microphone ready: loading the voice model, asking for permission.
    private var startingVoice: Task<Void, Never>?

    // The wings on the notch (`NotchMode`), when the owner has chosen that look.
    /// Whether the wings went up to the notch this time: the mode is on and the screen has a
    /// cutout. Otherwise they are on the composer, as always.
    private var onNotch = false
    /// The wings resting on the notch, while they are there.
    private var perch: NotchPerch?
    private let islandWatch = IslandWatch()
    /// What Wingsuit is doing, as the wings show it.
    private var mood: WingMood = .idle
    /// The last line from the task runner, so each new action gets its own wingbeat.
    private var moodStatus: String?
    /// The notice that reports the last problem, so the wings droop while it shows.
    private var problemNotice: String?
    private var pendingControlNotice: (id: String, name: String)?
    private var finishedAt = Date.distantPast
    private var wasWorking = false
    /// The owner stopped the work (Stop, "stop", Esc), so its end is neither done nor a problem.
    private var cancelledByOwner = false
    /// Something to do once the wings are home: going straight back up in the other look.
    private var afterDocking: (() -> Void)?
    private var putAwayOnArrival = false
    private var centerOnTakeoff = false
    private var movesOnTakeoff: [ComposerMove] = []
    /// This opening listens ("Start listening on open"), once the wings have landed.
    private var listenWhenLanded = false
    /// The voice model is to be loaded once the wings have landed, alongside the model's warm-up.
    private var preloadVoiceWhenLanded = false
    /// When the owner's words last came in, so the wings can show they are heard.
    private var heardAt = Date.distantPast

    /// The screen with the camera cutout if there is one, otherwise the main screen.
    private var screen: NSScreen {
        NSScreen.screens.first { ($0.auxiliaryTopLeftArea?.width ?? 0) > 0 } ?? NSScreen.main ?? NSScreen.screens[0]
    }

    /// The composer belongs under the camera. The task belongs on the display
    /// containing the largest part of the window the owner is working in.
    private var workScreen: NSScreen {
        let displays = NSScreen.screens
        guard displays.count > 1, let window = Canvas.frontWindow(),
              let index = Self.display(for: window, in: displays.map(\.frame)) else { return NSScreen.main ?? screen }
        return displays[index]
    }

    static func display(for window: CGRect, in frames: [CGRect]) -> Int? {
        var best: Int?
        var area: CGFloat = 0
        for (index, frame) in frames.enumerated() {
            let part = frame.intersection(window)
            if !part.isEmpty, part.width * part.height > area {
                area = part.width * part.height
                best = index
            }
        }
        return best
    }

    // MARK: - Application

    func applicationDidFinishLaunching(_ notification: Notification) {
        do {
            art = try WingArt.load(from: resources)
        } catch {
            let alert = NSAlert()
            alert.messageText = "Wingsuit could not start"
            alert.informativeText = "\(error)"
            alert.runModal()
            NSApp.terminate(nil)
            return
        }
        // Compact used to be independent of notch placement. Restore the winged mic
        // for anyone who previously had both flags set.
        if WingedLayout.compact && NotchMode.isOn { NotchMode.isOn = false }
        buildMenus()
        Updates.shared.isWorking = { [weak self] in self?.capsule.model.working ?? false }
        Updates.shared.start()
        capsule.model.art = art
        capsule.model.onClose = { [weak self] in self?.escape() }
        capsule.model.onDismiss = { [weak self] in self?.stopAndHideComposer(nil) }
        capsule.model.onTyping = { [weak self] in
            guard let self, self.speaker.speaking || self.voice.midUtterance else { return }
            self.speaker.stop()
            // The editor assigns the owner's new text after this callback. A pending
            // microphone final must not overwrite it or submit a second request.
            self.discardSpeech(evenIfIdle: true)
        }
        capsule.model.onSubmit = { [weak self] text in self?.typed(text) }
        capsule.model.onStop = { [weak self] in self?.stopAnswering() }
        capsule.model.onMicrophone = { [weak self] listening in
            guard let self else { return }
            if self.state == .docked { self.rise() }
            if listening { self.startListening() } else { self.stopListening(send: true) }
        }
        capsule.model.onSettings = { [weak self] in self?.openSettings(nil) }
        capsule.model.onPermissions = { [weak self] in self?.showSettings(.permissions) }
        voice.canShortenPause = { [weak self] in
            guard let self else { return false }
            return UserDefaults.standard.bool(forKey: "liveScrollNow") && self.voice.echoCancelled
                && !self.isBusy && self.answerPending == nil && self.answerByWords == nil
                && self.informationPending == nil && self.capsule.model.listening
        }
        voice.onBargeIn = { [weak self] in
            self?.speaker.stop()
            self?.voice.audibleReply = nil
        }
        voice.onRecognitionFailure = { [weak self] in
            guard let self else { return }
            self.capsule.model.dictation = ""
            self.lastSpoken = nil
            self.correctionForPausedTask = nil
            if self.runner.isRunning {
                self.runner.pause()
                self.answerHint("Couldn’t transcribe that. Resume in Chats to continue.")
            } else {
                if self.isBusy { self.cancelWork() }
                self.answerHint("Couldn’t transcribe that. Please repeat.")
            }
        }
        voice.onSpeechBegan = { [weak self] in self?.runner.speechBegan() }
        voice.onInputLevel = { [weak self] level in self?.capsule.model.receiveLevel(level) }
        voice.onText = { [weak self] text in self?.heardWords(text) }
        // A finished turn goes to the model at once, while listening goes on. Speaking again
        // while it answers replaces the answer with the new instruction. What the owner pointed
        // at as they said "this" or "there" goes with it.
        voice.activeReview = { [weak self] in self?.capsule.model.displayedReview }
        voice.onUnheardReview = { [weak self] in self?.answerHint("Didn’t catch that. Say yes or no.") }
        voice.onTurn = { [weak self] text, pointing, review in
            guard let self, self.capsule.model.listening else { return }
            self.heard(text, pointing: pointing, from: .spoken(echoCancelled: self.voice.echoCancelled), review: review)
        }
        wireControl()
        voice.onInterruption = { [weak self] in self?.inputInterrupted() }
        voice.onStatus = { [weak self] status in self?.capsule.model.voiceStatus = status }
        // The microphone's set-up goes with the request it is used for: the one being worked on,
        // or else the next, never the end of an earlier chat.
        voice.onNote = { [weak self] line in
            guard let self else { return }
            if self.runner.isRunning || self.conversation.isAnswering || self.looking != nil {
                self.history.record(.note, line)
            } else {
                self.history.recordWithNextRequest(.note, line)
            }
        }
        wireSettings()
        // Someone who talks to Wingsuit gets the voice model loaded a moment after launch, so the
        // microphone starts at once. Someone who only types never loads it.
        if UserDefaults.standard.bool(forKey: "usedVoice") {
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(3))
                await self?.voice.preload()
            }
        }
        capsule.model.attach.onAttached = { [weak self] choice in
            self?.useModel(choice, fromSettings: false)
        }
        // The first-launch picker is gone by the time its test ends: a failure shows under the bar.
        capsule.model.attach.onTestFailed = { [weak self] tested, reason in
            // Only while it is still the model in use (another may have been chosen in Settings
            // meanwhile), and not over LM Studio's own reason, which comes with the thing to do.
            guard let self, self.conversation.choice == tested, self.answerPending == nil,
                  self.informationPending == nil, self.capsule.model.access == nil,
                  !self.isBusy, self.problemNotice == nil else { return }
            self.capsule.model.notice = "The sample test didn\u{2019}t pass: \(reason) Tasks may still work."
            self.capsule.model.noticeButton = nil
        }
        NotificationCenter.default.addObserver(
            self, selector: #selector(screensChanged(_:)),
            name: NSApplication.didChangeScreenParametersNotification, object: nil
        )
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(spaceChanged(_:)), name: NSWorkspace.activeSpaceDidChangeNotification, object: nil
        )
        watchMood()
        rise(opening: .launch)
        speaker.preload()
    }

    /// The Dock icon is a toggle: one click with the wings up sends them home, from the bar or
    /// from the notch, whether or not the composer is showing (decision 10). On the notch the
    /// composer comes and goes with a click on the wings instead.
    /// The Dock icon toggles the composer, the same in every style: showing, it goes away (the wings
    /// fly home); not showing, it comes up, with the wings if they are home. With the wings on the
    /// notch and the composer hidden, one click brings the composer, never sends the wings home
    /// ("tapping the wingsuit app icon ... brings it back").
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if state == .aloft && capsule.isShown {
            putAway()
        } else {
            showComposer(nil)
        }
        return false
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        runner.pause()
        freezeDeparture()
        stopListening(send: false)
        switch state {
        case .docked:
            return .terminateNow
        case .aloft:
            quitting = true
            descend(hideComposer: true)
            finishQuitting(after: 3)
            return .terminateLater
        case .rising, .returning:
            quitting = true
            finishQuitting(after: 3)
            return .terminateLater
        }
    }

    private var quitAnswered = false

    /// Lets the quit go ahead: at once, or after `delay` seconds if the wings have not made it
    /// home by then, so quitting can never hang.
    private func finishQuitting(after delay: Double = 0) {
        let reply: @MainActor @Sendable () -> Void = { [weak self] in
            guard let self, !self.quitAnswered else { return }
            self.quitAnswered = true
            NSApp.reply(toApplicationShouldTerminate: true)
        }
        if delay == 0 { reply() } else { DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: reply) }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    /// A spoken reply can outlast its task. Stop must remain reachable during
    /// that playback, and while the microphone is active without a task.
    static func showsDockStop(working: Bool, speaking: Bool, listening: Bool) -> Bool {
        working || speaking || listening
    }

    func applicationDockMenu(_ sender: NSApplication) -> NSMenu? {
        let menu = NSMenu()
        menu.autoenablesItems = false
        if runner.isRunning {
            menu.addItem(withTitle: "Pause Task", action: #selector(pauseCurrentTask), keyEquivalent: "").target = self
        } else if !isBusy, !runner.resumable.isEmpty {
            menu.addItem(withTitle: "Resume Task", action: #selector(showSavedTasks), keyEquivalent: "").target = self
        }
        if Self.showsDockStop(working: capsule.model.working, speaking: speaker.speaking,
                              listening: capsule.model.listening || voice.isListening || startingVoice != nil) {
            let stop = menu.addItem(withTitle: "Stop", action: #selector(stop(_:)), keyEquivalent: "")
            stop.target = self
        }
        if onNotch, state == .aloft {
            // On the notch the composer comes and goes on its own; the wings stay until stopped.
            if capsule.isShown {
                let hide = menu.addItem(withTitle: "Hide Composer", action: #selector(stopAndHideComposer(_:)), keyEquivalent: "")
                hide.target = self
            } else {
                let show = menu.addItem(withTitle: "Show Composer", action: #selector(showComposer(_:)), keyEquivalent: "")
                show.target = self
            }
            let away = menu.addItem(withTitle: "Stop Wingsuit", action: #selector(putAwayFromMenu(_:)), keyEquivalent: "")
            away.target = self
        } else if state == .aloft || state == .rising {
            let hide = menu.addItem(withTitle: "Hide Composer", action: #selector(stopAndHideComposer(_:)), keyEquivalent: "")
            hide.target = self
        } else {
            let show = menu.addItem(withTitle: "Show Composer", action: #selector(showComposer(_:)), keyEquivalent: "")
            show.target = self
        }
        let settings = menu.addItem(withTitle: "Settings", action: #selector(openSettings(_:)), keyEquivalent: "")
        settings.target = self
        return menu
    }

    // MARK: - Starting and stopping

    @objc private func showComposer(_ sender: Any?) {
        if preferences.isKey { preferences.close() }
        switch state {
        case .docked: rise(opening: .user)
        case .aloft: openCapsule(focus: true, opening: .user)
        case .rising: putAwayOnArrival = false
        case .returning:
            afterDocking = { [weak self] in self?.rise(opening: .user) }
        }
    }

    @objc private func showSavedTasks() {
        preferences.model.selectedChatID = nil
        showSettings(.history)
    }

    @objc private func pauseCurrentTask() {
        guard runner.isRunning else { return }
        runner.pause()
        stopListening(send: false)
        speaker.stop()
        withdrawQuestions()
        lastSpoken = nil
        capsule.model.notice = "Task paused. Resume in Chats."
    }

    private func resumeTask(_ id: UUID) {
        guard !isBusy, !quitting, let saved = runner.resumable.first(where: { $0.id == id }),
              conversation.choice != nil, ControlGate.engine == .taskLoop, !ControlGate.isPractice else {
            preferences.model.historyProblem = "Select a model and enable Active mode with the required access to resume."
            return
        }
        preferences.close()
        stopListening(send: false)
        lastSpoken = nil
        showComposer(nil)
        submit(saved.original, route: .start, resuming: saved)
    }

    @objc private func stop(_ sender: Any?) {
        stopAnswering()
    }

    /// The X, Esc with nothing to stop, and Hide Composer. With the wings on the notch only the
    /// composer goes: the wings stay, and whatever is running carries on, shown by their posture.
    @objc private func stopAndHideComposer(_ sender: Any?) {
        if answerPending != nil || informationPending != nil { stopAnswering() }
        if onNotch, state == .aloft {
            stopListening(send: false)
            capsule.hide()
            return
        }
        putAway()
    }

    @objc private func putAwayFromMenu(_ sender: Any?) {
        putAway()
    }

    /// Stops everything and brings the wings home, from the composer or from the notch.
    private func putAway() {
        history.endSession()
        pausedInChat = nil
        freezeDeparture()
        afterDocking = nil
        putAwayOnArrival = state == .rising
        listenWhenLanded = false
        centerOnTakeoff = false
        movesOnTakeoff.removeAll()
        listenAfterRestyle = false
        stopAnswering()
        // The answer stays: putting Wingsuit away (a Dock click) is not "I've read it". It goes when
        // the owner closes it or a new answer takes its place.
        if state == .aloft { descend(hideComposer: true) } else { capsule.hide() }
    }

    private func applyStyle(_ style: ComposerStyle) {
        guard !quitting else { return }
        let change = flight.choose(style, during: state)
        guard change != .stay else { return }
        WingedLayout.compact = style == .mic
        NotchMode.isOn = style == .notch
        preferences.model.style = style
        // Do not resize, hide, or retarget the departing wings. The next takeoff is the
        // only point at which the new style is installed in the actual composer.
        switch change {
        case .stay: break
        case .rise: rise()
        case .queue:
            if state == .returning && afterDocking == nil {
                afterDocking = { [weak self] in self?.rise() }
            }
        case .returnToDock: reseatIfLookChanged()
        }
    }

    private func reseatIfLookChanged() {
        guard state == .aloft, !quitting,
              flight.needsReturn(onNotch: onNotch, hasNotch: TopGeometry(screen: screen).cutoutBand != nil)
        else { return }
        let show = capsule.isShown || flight.displayed != flight.requested
        let resume = listenAfterRestyle || capsule.model.listening || voice.isListening
        let pendingListening = listenWhenLanded
        freezeDeparture()
        if capsule.model.listening || voice.isListening || startingVoice != nil { stopListening(send: false) }
        let generation = listeningSession.generation
        afterDocking = { [weak self] in
            guard let self else { return }
            let current = self.listeningSession.generation == generation
            self.listenAfterRestyle = current && resume
            self.listenWhenLanded = current && pendingListening && self.preferences.model.listenOnOpen
            self.rise(composer: show)
        }
        descend(hideComposer: true)
    }

    /// Set by a change of style; read once the wings have landed in the new style.
    private var listenAfterRestyle = false
    private var listeningSession = ListeningSession()

    /// Gets the attached model and the voice model ready, at most once a minute.
    private var warmedAt = Date.distantPast
    private var warming: Task<Void, Never>?
    private var warmingChoice: ModelChoice?
    private func warmUp() {
        guard Date().timeIntervalSince(warmedAt) > 60, let choice = conversation.choice else { return }
        guard !isBusy, warmingChoice == nil else { return }
        warmedAt = Date()
        warmingChoice = choice
        let key = choice.provider.needsKey ? KeyStore.key(for: choice.provider) : nil
        let screen = self.screen
        warming = Task { [weak self] in
            guard let self else { return }
            defer {
                if !Task.isCancelled {
                    self.warmingChoice = nil
                    self.warming = nil
                }
            }
            guard case .ready = await self.readyLocalModel(choice), !Task.isCancelled,
                  self.conversation.choice == choice, !self.isBusy else { return }
            await TaskRunner.warmUp(choice: choice, key: key, screen: screen)
        }
        // The voice model loads alongside the warm-up rather than after it, but only once the
        // wings have landed: loading it mid-flight could hold up the flight's frames.
        preloadVoiceWhenLanded = true
    }

    private func cancelWarmUp() {
        warming?.cancel()
        warming = nil
        warmingChoice = nil
    }

    /// Join any shared LM Studio load before withdrawing the speculative request.
    /// A foreground task should never wait on the one-token prompt or its network timeout.
    private func foregroundReadiness(_ choice: ModelChoice) async -> Readiness {
        let readiness = await readyLocalModel(choice)
        if case .ready = readiness, !Task.isCancelled, choice.provider.onDevice, warmingChoice == choice {
            cancelWarmUp()
        }
        return readiness
    }

    // MARK: - LM Studio

    /// The line under the bar while LM Studio starts or loads ("Loading Sample Vision 24B (18 GB)…").
    private let lmStudioLine = LMStudioBarLine()

    enum Readiness {
        /// Ready; `note` says what that took ("loaded Sample Vision 24B (18 GB) in 14.2 s"), for
        /// History, or nil when it was ready already.
        case ready(note: String?)
        /// Not ready; the reason is shown under the bar.
        case failed(String)
        case stopped
    }

    /// Gets a model in LM Studio ready (`LMStudio.ready`: started, loaded if it is not loaded),
    /// showing what LM Studio is doing under the bar, and the reason when it cannot. Other models
    /// are ready as they are.
    @discardableResult
    private func readyLocalModel(_ choice: ModelChoice) async -> Readiness {
        guard LMStudio.serves(choice) else { return .ready(note: nil) }
        do {
            let note = try await LMStudio.ready(model: choice.model, baseURL: choice.baseURL) { [weak self] line in
                self?.showPreparing(line)
            }
            if let note { debugLog("LM Studio: \(note)") }
            return .ready(note: note.map { "LM Studio: \($0)" })
        } catch let problem as LMStudio.Problem {
            // Shown only while it is still the model in use.
            if conversation.choice == choice { showLMStudioProblem(problem, choice: choice) }
            return .failed(problem.line)
        } catch {
            return .stopped
        }
    }

    /// Model progress must never replace a permission card or question.
    private func showPreparing(_ line: String?) {
        guard isBusy || line == nil else { return }
        let asking = answerPending != nil || informationPending != nil || capsule.model.access != nil
        lmStudioLine.show(line, on: capsule.model, asking: asking)
    }

    /// Why LM Studio could not get the model ready, with the one thing the owner can do about it:
    /// pick another model, or unload the model in the way (only ever on their click).
    private func showLMStudioProblem(_ problem: LMStudio.Problem, choice: ModelChoice) {
        guard answerPending == nil, informationPending == nil,
              isBusy || capsule.model.access == nil else { return }
        let model = capsule.model
        model.notice = problem.line
        model.noticeNeedsClick = false
        model.noticeSecondButton = nil
        model.noticeButton = nil
        problemNotice = problem.line
        switch problem {
        case .noMemory(_, let inTheWay) where !inTheWay.isEmpty:
            // The line names them; the button unloads exactly those.
            model.noticeButton = inTheWay.count == 1 ? "Unload It" : "Unload Them"
            model.onNoticeButton = { [weak self] in self?.unload(inTheWay, for: choice) }
        case .notFound, .unsuitable:
            model.noticeButton = "Choose"
            model.onNoticeButton = { [weak self] in self?.showSettings(.models) }
        default:
            break
        }
    }

    /// The owner clicked to unload the models that left no room: unload them, then load theirs.
    private func unload(_ others: [LMStudio.Model], for choice: ModelChoice) {
        capsule.model.noticeButton = nil
        capsule.model.notice = nil
        problemNotice = nil
        Task { [weak self] in
            guard let self else { return }
            // A new task or review owns the composer after an asynchronous unload.
            @MainActor func current(_ notice: String? = nil) -> Bool {
                self.conversation.choice == choice && !self.isBusy && self.capsule.model.notice == notice &&
                    self.answerPending == nil && self.informationPending == nil
            }
            for other in others {
                guard current() else { return }
                let progress = "Unloading \(other.name)"
                self.capsule.model.notice = progress
                let unloaded = await LMStudio.unload(other, baseURL: choice.baseURL)
                guard current(progress) else { return }
                guard unloaded else {
                    self.capsule.model.notice = "LM Studio didn’t unload \(other.name). Unload it in LM Studio and try again."
                    return
                }
                self.capsule.model.notice = nil
            }
            if current(), case .ready = await self.readyLocalModel(choice), current() {
                self.capsule.model.notice = "Ready. Ask again."
            }
        }
    }

    /// Brings the wings up from the Dock icon: onto the composer, or onto the notch when that
    /// look is on. On the notch the composer opens only when `composer` is set or there is no
    /// model yet; on the bar it always opens, since the wings are part of it.
    private func rise(composer: Bool = true, opening: ComposerOpening = .automatic) {
        guard state == .docked, let art else { return }
        putAwayOnArrival = false
        let style = flight.departDock()
        capsule.setCompact(style == .mic)
        if opening != .automatic { warmUp() }
        state = .rising
        let screen = self.screen
        let pointer = NSEvent.mouseLocation
        let geometry = TopGeometry(screen: screen)
        // On a screen with no cutout the notch look falls back to the winged bar.
        let notchRest = style == .notch ? NotchLayout.restPose(geometry: geometry, island: nil, art: art) : nil
        onNotch = notchRest != nil
        let toNotch = onNotch
        capsule.settle(on: geometry, underNotch: toNotch)
        if centerOnTakeoff {
            centerOnTakeoff = false
            capsule.move(to: "top center")
        }
        for move in movesOnTakeoff { performMove(move) }
        movesOnTakeoff.removeAll()
        capsule.model.wingsShown = false
        if toNotch { trackIsland(on: screen, geometry: geometry) }
        Task { @MainActor [weak self] in
            // Where exactly the icon is, so the wings leave from the very spots it draws them.
            let place = await DockIcon.measuredPlace(on: screen, pointer: pointer)
            guard let self, self.state == .rising else { return }
            self.home = place.center
            if toNotch { await self.islandWatch.waitForFirstFrame() }
            let mic = self.capsule.model.listening || self.voice.isListening
            let reading = self.islandWatch.current ?? NotchLayout.indicators(
                geometry, microphone: mic, recording: self.islandWatch.isWatching)
            let rest = toNotch ? NotchLayout.landing(reading, geometry: geometry, micLive: mic, art: art)
                ?? self.capsule.restPose() : self.capsule.restPose()
            let plan = FlightPlan(
                dock: art.dockPose(center: place.center, tile: place.tile),
                rest: rest, naturalGapRatio: art.naturalGapRatio, direction: .up
            )
            let overlay = FlightOverlay(art: art, screen: screen, level: toNotch ? NotchLayout.level() : .barFlight)
            self.overlay = overlay
            // The flying wings appear exactly over the icon's own and the icon empties beneath
            // them; only then do they leave, so the Dock's redraw never shows two pairs or none.
            DockIcon.setDetached(true, resources: self.resources)
            overlay.fly(plan, hold: Tuning.dockHandover, onArrival: { [weak self] in
                guard let self, !self.quitting, !self.putAwayOnArrival else { return }
                // Wingsuit is in front when the Dock started it; otherwise leave the keyboard alone.
                // Listening, if this opening listens, waits until the wings have landed.
                if !toNotch || composer || self.conversation.choice == nil || self.capsule.model.access != nil {
                    self.openCapsule(focus: NSApp.isActive && !self.preferences.isKey, opening: opening)
                }
                // On the bar the flying wings are a level below the composer, so they are behind
                // it from its first frame, where its own wings sit. On the notch they fly above
                // everything, to the notch.
                if toNotch { overlay.bringToFront() }
            }, onFinish: { [weak self] landed in
                guard let self, self.overlay === overlay, self.state == .rising else { return }
                // The resting wings take over from the ones that flew, in the same place: the
                // composer's own, or the pair on the notch.
                if toNotch {
                    self.seatOnNotch(geometry: geometry, pose: landed, reading: self.islandWatch.current ?? reading)
                } else {
                    // The flight ended at rest, so the composer's wings begin there and blend into
                    // the mood, as the notch's do.
                    self.capsule.model.moodFromRest()
                    self.capsule.model.wingsShown = true
                }
                self.state = .aloft
                debugLog("aloft; icon at \(Int(place.center.x)), \(Int(place.center.y)), tile \(Int(place.tile))")
                Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(40))
                    overlay.hide()
                    guard self.overlay === overlay, self.state == .aloft else { return }
                    self.overlay = nil
                    if self.quitting || self.putAwayOnArrival {
                        self.putAwayOnArrival = false
                        self.descend(hideComposer: true)
                    } else {
                        // The look was changed in the Dock menu while the wings were flying up.
                        self.reseatIfLookChanged()
                        if self.state == .aloft { self.landed() }
                    }
                }
            })
        }
    }

    /// Do this before stopping audio or cancelling a task can remove a caption or
    /// move the notch's microphone indicator. Repeated calls preserve the same frame.
    private func freezeDeparture() {
        guard state == .aloft else { return }
        capsule.freezeForDeparture()
        if onNotch { perch?.freezeForDeparture() }
    }

    private func descend(hideComposer: Bool) {
        guard state == .aloft, let art else { return }
        freezeDeparture()
        overlay?.hide()
        state = .returning
        listenWhenLanded = false
        let screen = self.screen
        let pointer = NSEvent.mouseLocation
        let fromNotch = onNotch
        if fromNotch { islandWatch.stop() }
        Task { @MainActor [weak self] in
            // Where exactly the icon is now, so each wing lands on its own place in it.
            let place = await DockIcon.measuredPlace(on: screen, pointer: pointer)
            guard let self, self.state == .returning else { return }
            self.home = place.center
            // From the composer's wings as they are held now, mood and all, wherever the owner
            // has it; or from the notch, beside the island as wide as it is at this moment.
            var rest = self.capsule.currentPose()
            if fromNotch, let perch = self.perch {
                rest = perch.currentPose
            }
            let plan = FlightPlan(
                dock: art.dockPose(center: place.center, tile: place.tile),
                rest: rest, naturalGapRatio: art.naturalGapRatio, direction: .down
            )
            let overlay = FlightOverlay(art: art, screen: screen, level: fromNotch ? NotchLayout.level() : .barFlight)
            self.overlay = overlay
            overlay.fly(plan, onDeparture: { [weak self] in
                guard let self, self.state == .returning, self.overlay === overlay else { return }
                self.capsule.model.wingsShown = false
                if fromNotch { self.leaveNotch() }
                if hideComposer { self.capsule.hide() }
            }, onFinish: { [weak self] _ in
                guard let self, self.overlay === overlay, self.state == .returning else { return }
                // The wings are on the icon's own: restore it under them, then let them fade
                // into it, which covers however long the Dock takes to redraw.
                DockIcon.setDetached(false, resources: self.resources)
                debugLog("docked at \(Int(place.center.x)), \(Int(place.center.y)), tile \(Int(place.tile))")
                overlay.fadeOut(after: Tuning.dockHandover, over: 0.12) { [weak self] in
                    guard let self else { return }
                    // Keep the return in progress until the old overlay has actually gone.
                    self.state = .docked
                    self.overlay = nil
                    if self.quitting {
                        self.finishQuitting()
                    } else if let next = self.afterDocking {
                        self.afterDocking = nil
                        next()
                    }
                }
            })
        }
    }

    // MARK: - Asking the model

    /// Text the owner sent from the bar. A typed yes or no answers Wingsuit's approval question
    /// only when sent with their own Return or click (`OwnerWords.sentByOwnersHand`), as a click
    /// on its button must be.
    private func typed(_ text: String) {
        speaker.stop()
        let byOwnersHand = capsule.model.displayedReview != nil &&
            OwnerWords.sentByOwnersHand(NSApp.currentEvent, bar: capsule.model.window, askedAt: approvalAskedAt)
        follow(OwnerWords.route(text, from: .typed(byOwnersHand: byOwnersHand), at: moment), text, how: "by typing")
    }

    /// What is under way, for `OwnerWords.route`.
    private var moment: OwnerWords.Moment {
        OwnerWords.Moment(busy: isBusy, taskRunning: runner.isRunning || startingControl != nil,
                          questionPending: informationPending != nil, approvalPending: answerByWords != nil)
    }

    /// Does what `OwnerWords.route` decided for the owner's words, typed or said. `how` is for
    /// History when the words answer an approval ("by typing").
    private func follow(_ route: OwnerWords.Route, _ text: String, pointing: [Pointing] = [], how: String) {
        switch route {
        case .stop:
            stopAnswering()
        case .approve, .decline:
            answerByWords?(route == .approve, how)
        case .answer:
            informationPending?(text)
        case .ignore(let note, let hint):
            if let note { history.record(.note, note) }
            if let hint { answerHint(hint) }
        case .joinAfterAction:
            answerHint(OwnerWords.sayYesOrNo)
            submit(text, pointing: pointing, route: route)
        case .join, .joinDeclining, .start:
            submit(text, pointing: pointing, route: route)
        }
    }

    /// Shows `line` under the bar for `Tuning.answerHintSeconds`, or takes the one shown away (nil).
    private func answerHint(_ line: String?) {
        if let shownHint, capsule.model.voiceStatus == shownHint { capsule.model.voiceStatus = nil }
        shownHint = line
        guard let line else { return }
        capsule.model.voiceStatus = line
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(Tuning.answerHintSeconds))
            guard let self, self.shownHint == line else { return }
            self.answerHint(nil)
        }
    }

    /// A request or words for the task in hand, as `OwnerWords.route` decided (`join`,
    /// `joinDeclining`, `joinAfterAction` or `start`). `pointing` is what they pointed at while saying it ("this", "over there");
    /// it goes to the model as notes in the pixels of the picture sent with the words.
    private func submit(_ text: String, pointing: [Pointing] = [], route: OwnerWords.Route, resuming: TaskRecord? = nil) {
        speaker.stop()
        if state == .docked { rise() }
        // Typed and spoken corrections belong to the same task, even while the server starts.
        if startingControl != nil {
            startingWords.append(text)
            startingPointing += pointing
            capsule.releaseKeyboard()
            return
        }
        // Only defer speech that cannot be tied to this review or could be playback.
        let afterAction = route == .joinAfterAction
        if runner.add(ownerWords: text, pointing: pointing, afterAction: afterAction) {
            // A correction to a pending command invalidates that command.
            // Only a click or a clear yes or no answers a review.
            if route == .joinDeclining { answerPending?() }
            capsule.releaseKeyboard()
            return
        }
        let access = ControlGate.access
        let engine = access.engine
        guard let choice = conversation.choice else {
            capsule.model.mode = .attach
            return
        }
        if engine == .taskLoop {
            var resume = resuming
            var words = [text]
            if resume == nil, route == .start, !ControlGate.isPractice,
               let saved = runner.resumable.first(where: { $0.id == pausedInChat }) {
                resume = saved
                words = [saved.original, text]
            }
            pausedInChat = nil
            cancelWork()
            capsule.model.notice = nil
            capsule.model.noticeButton = nil
            capsule.model.noticeSecondButton = nil
            capsule.model.working = true
            capsule.model.beat += 1
            startingWords = words
            startingPointing = pointing
            startingControl = Task { [weak self] in
                guard let self else { return }
                // The bar gives the keyboard back to the app the owner was using, so the model's
                // keys never land in the composer.
                self.capsule.releaseKeyboard()
                guard !Task.isCancelled else { return }
                let key = choice.provider.needsKey ? KeyStore.key(for: choice.provider) : nil
                // A model in LM Studio: started and loaded if need be, with the line under the bar.
                let readiness = await self.foregroundReadiness(choice)
                // Stopped, or replaced by a new request, while LM Studio got ready: whoever
                // cancelled it has already reset the bar.
                guard !Task.isCancelled else { return }
                var readyNote: String?
                switch readiness {
                case .ready(let note):
                    readyNote = note
                case .failed(let problem):
                    // The reason is under the bar; History gets the request and what went wrong.
                    self.history.begin(self.startingWords.joined(separator: "\nOwner update: "), model: choice.model)
                    self.history.record(.problem, problem)
                    fallthrough
                case .stopped:
                    self.discardSpeech()
                    self.startingControl = nil
                    self.startingWords = []
                    self.startingPointing = []
                    self.capsule.model.working = false
                    self.capsule.model.status = nil
                    return
                }
                // Keep both presses in the same monitor if the model becomes ready
                // between Esc presses. The runner takes over synchronously below.
                while let until = self.startupEscapes.holdUntil, until > .now {
                    do { try await Task.sleep(until: until, clock: .continuous) } catch { return }
                }
                guard !Task.isCancelled else { return }
                self.startingControl = nil
                // The owner's choice as it is now, not as it was when the request came in: Off
                // or a lost permission ends it here, and Practice posts nothing.
                let currentAccess = ControlGate.access
                guard currentAccess.engine == .taskLoop else {
                    self.discardSpeech()
                    self.startingWords = []
                    self.startingPointing = []
                    self.capsule.model.working = false
                    self.capsule.model.status = nil
                    if let missing = currentAccess.missingAccess {
                        self.showMissingAccess(missing)
                    } else {
                        self.capsule.model.notice = "Control is off now, so nothing was done. Ask again."
                    }
                    return
                }
                self.runner.executor.dryRun = ControlGate.isPractice
                guard let request = self.startingWords.first else { return }
                let updates = Array(self.startingWords.dropFirst())
                let pointing = self.startingPointing
                self.startingWords = []
                self.startingPointing = []
                self.runner.run(request, choice: choice, key: key, screen: self.workScreen, pointing: pointing, updates: updates, resuming: resume)
                // What getting LM Studio ready took, in the task's own section.
                if let readyNote { self.history.record(.note, readyNote) }
            }
            return
        }
        canvas.beginRequest()
        // A previous answer must not stream into the next history section
        // while its screen capture or model startup is still pending.
        conversation.stop()
        history.begin(text, model: choice.model)
        capsule.model.notice = nil
        capsule.model.noticeButton = nil
        if let missing = access.missingAccess {
            showMissingAccess(missing)
            history.record(.note, "Chat only. " + missing)
        }
        // The last answer stays until the new one has words; the wings show it is working.
        capsule.model.beat += 1
        capsule.model.working = true

        // Look at the screen first, if the owner has allowed it, then ask.
        let sighted = ScreenEyes.isAllowed && !ModelVision.isBlind(choice)
        let frontOnly = ScreenEyes.frontAppOnly
        if sighted && frontOnly { capsule.releaseKeyboard() }
        let target = sighted ? workScreen : screen
        let displayID = target.displayID
        let displaySize = target.frame.size
        let displayFrame = target.frame
        looking?.cancel()
        looking = Task { [weak self] in
            let captured = sighted && frontOnly == ScreenEyes.frontAppOnly
                ? try? await ScreenEyes.screenshotForModel(displayID: displayID, displaySize: displaySize) : nil
            guard let self, !Task.isCancelled else { return }
            // A model in LM Studio: started and loaded if need be, instead of asking the owner to
            // open LM Studio by hand.
            let readiness = await self.foregroundReadiness(choice)
            guard !Task.isCancelled else { return }
            switch readiness {
            case .ready(let note):
                if let note { self.history.record(.note, note) }
            case .failed(let problem):
                self.history.record(.problem, problem)
                fallthrough
            case .stopped:
                self.discardSpeech()
                self.looking = nil
                self.capsule.model.working = false
                return
            }
            // A local model may have taken time to load. A revoked or changed
            // capture policy invalidates the old picture and its pointing notes.
            let picture = captured != nil && ScreenEyes.isAllowed && frontOnly == ScreenEyes.frontAppOnly ? captured : nil
            debugLog("asking, \(picture.map { "with a picture of \($0.count / 1024) KB" } ?? "with no picture")")
            // The answer is written beside the window the owner is working in, from its first words.
            guard !Task.isCancelled else { return }
            self.looking = nil
            // What the owner pointed at as they said "this", in the pixels of the picture sent,
            // as Wingsuit's own note after their words.
            var question = text
            if picture != nil {
                let notes = Pointing.notes(pointing) { ScreenEyes.modelPixel($0, displayFrame: displayFrame) }
                for note in notes { self.history.record(.note, "pointing: \(note)") }
                if !notes.isEmpty { question += "\n\n" + Pointing.block(notes) }
            }
            var latest = ""
            let chatStarted = ContinuousClock.now
            self.capsule.model.activeRole = .main
            self.conversation.ask(question, screenshot: picture, onText: { [weak self] answer in
                if latest.isEmpty { self?.runner.modelUsage = ModelUsage(main: choice.model) }
                latest = answer
                self?.canvas.say(answer, streaming: true, beside: nil)
            }, onEnd: { [weak self] problem in
                guard let self else { return }
                self.capsule.model.activeRole = nil
                let elapsed = chatStarted.duration(to: .now).components
                self.history.modelStep(driver: false, model: choice.model, source: choice.source,
                                       detail: problem == nil ? "Chat reply" : "Chat request failed",
                                       seconds: Double(elapsed.seconds) + Double(elapsed.attoseconds) / 1e18)
                if problem == nil, !latest.isEmpty {
                    self.history.record(.reply, latest)
                    self.readReply(latest)
                }
                if let problem {
                    self.discardSpeech()
                    self.history.record(.problem, problem)
                }
                self.canvas.finishAnswer()
                self.capsule.model.working = false
                if let problem {
                    self.problemNotice = problem
                    self.capsule.model.notice = problem
                    self.capsule.model.noticeButton = nil
                }
            })
        }
    }

    private func readReply(_ text: String) {
        guard speaker.enabled, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !voice.midUtterance, startingVoice == nil else { return }
        let active = capsule.model.listening && voice.isListening
        if ListeningSession.canInterrupt(listening: active, echoCancelled: voice.echoCancelled, visible: capsule.isShown) {
            // Keep the existing session. Speech can interrupt synthesis or playback,
            // but the overlapping turn can never authorize an action.
            speaker.speak(text, allowingBargeIn: true)
            voice.audibleReply = speaker.speaking ? ReplySpeechText.prose(text) : nil
            return
        }
        let resume = pauseMicForPlayback()
        guard !voice.isListening else { return }
        speaker.speak(text, finished: resume)
    }

    /// Only the microphone session which was actually live can come back. The
    /// speaker drops this closure on Stop, replacement or a change of voice.
    private func pauseMicForPlayback() -> (() -> Void)? {
        let active = capsule.model.listening && voice.isListening
        if capsule.model.listening || voice.isListening || startingVoice != nil { stopListening(send: false) }
        guard let ticket = listeningSession.pausedForReply(wasListening: active) else { return nil }
        return { [weak self] in
            guard let self, self.listeningSession.takeResume(ticket, visible: self.capsule.isShown, quitting: self.quitting),
                  !self.speaker.speaking, !self.capsule.model.listening, !self.voice.isListening,
                  self.startingVoice == nil, self.capsule.model.text.isEmpty else { return }
            self.startListening()
        }
    }

    private func inputInterrupted() {
        guard capsule.model.listening, !quitting, startingVoice == nil else { return }
        let retry = listeningSession.shouldReconnect(at: .now, active: capsule.isShown)
        // A lost correction must never release the action it was holding back.
        if voice.midUtterance && isBusy {
            lastSpoken = nil
            if runner.isRunning { runner.pause() } else { cancelWork() }
        }
        stopListening(send: false, interrupted: true)
        if retry {
            history.recordWithNextRequest(.note, "Microphone input interrupted. Reconnecting.")
            startListening(reconnecting: true)
        } else {
            answerHint("Mic disconnected · Tap the microphone to reconnect")
        }
    }

    /// During local model startup the runner has not yet installed its input
    /// monitors, but the keyboard already belongs to the owner's previous app.
    private func watchForStopDuringStartup() {
        for monitor in startupMonitors { NSEvent.removeMonitor(monitor) }
        startupMonitors = []
        startupEscapes = StartupEscapes()
        guard startingControl != nil else { return }
        let handle: @Sendable (NSEvent) -> Void = { [weak self] event in
            guard event.keyCode == 53, !event.isARepeat, !(event.cgEvent.map(Executor.isOwn) ?? false) else { return }
            MainActor.assumeIsolated {
                guard let self, self.startingControl != nil else { return }
                if self.startupEscapes.pressed(at: .now) { self.stopAnswering() }
            }
        }
        if let global = NSEvent.addGlobalMonitorForEvents(matching: .keyDown, handler: handle) {
            startupMonitors.append(global)
        }
        if let local = NSEvent.addLocalMonitorForEvents(matching: .keyDown, handler: { event in
            handle(event)
            return event
        }) { startupMonitors.append(local) }
    }

    /// A correction for a stopped or failed request must never start a new task.
    /// Errors can leave an idle microphone open. Explicit Stop always closes it.
    private func discardSpeech(evenIfIdle: Bool = false) {
        guard evenIfIdle || voice.midUtterance else { return }
        lastSpoken = nil
        listenWhenLanded = false
        stopListening(send: false)
    }

    private func stopAnswering() {
        discardSpeech(evenIfIdle: true)
        cancelWork()
    }

    private func cancelWork() {
        capsule.model.activeRole = nil
        speaker.stop()
        // Whatever ends now was stopped by the owner: the wings neither settle as if it were
        // done nor droop as if it went wrong.
        if isBusy { cancelledByOwner = true; pausedInChat = nil }
        withdrawQuestions()
        if let startingControl {
            startingControl.cancel()
            startingWords = []
            startingPointing = []
            self.startingControl = nil
            capsule.model.working = false
            capsule.model.status = nil
        }
        if runner.isRunning { runner.stop(reason: nil) }
        guard looking != nil || conversation.isAnswering else { return }
        looking?.cancel()
        looking = nil
        conversation.stop()
        canvas.finishAnswer()
        capsule.model.working = false
    }

    /// Recheck the card that is still on screen. Returning from System Settings
    /// must never resume the action or clear a newer approval.
    private func refreshAccess() {
        guard let access = capsule.model.access else { return }
        switch access {
        case .screen:
            guard ScreenEyes.isAllowed else { return }
        case .microphone:
            guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else { return }
        case .control(let bundleID, _):
            guard !ControlGate.setting.controlsMac || ControlAccess.allows(bundleID) else { return }
        case .permissions:
            if let missing = ControlGate.missingAccess {
                if capsule.model.notice != "Chat only. " + missing { showMissingAccess(missing) }
                return
            }
        }
        capsule.model.dismissAccess()
    }

    private func showMissingAccess(_ missing: String) {
        guard answerPending == nil, informationPending == nil else { return }
        let updating = capsule.model.access == .permissions
        capsule.model.presentAccess(.permissions, message: "Chat only. " + missing, button: "Open Settings") { [weak self] in
            self?.showSettings(.permissions)
        }
        if !updating { revealAccessCard() }
    }

    /// A task can need permission while the notch wings are up and the composer is hidden.
    private func revealAccessCard() {
        if state == .aloft, !capsule.isShown, !quitting { openCapsule(focus: false) }
    }

    /// macOS may no longer show a prompt. Keep the card and link to its exact pane.
    private func showAccessSettings(_ access: CapsuleModel.Access, pane: PrivacyPane, message: String) {
        capsule.model.presentAccess(access, message: message, button: "Open Settings") { [weak self] in
            guard let self else { return }
            self.refreshAccess()
            guard self.capsule.model.access == access else { return }
            if let fallback = pane.open(), self.capsule.model.access == access {
                self.showAccessSettings(access, pane: pane, message: fallback)
            }
        }
    }

    /// Esc: stop an answer that is being written, else leave the model step, else put Wingsuit
    /// away.
    private func escape() {
        if speaker.speaking {
            stopAnswering()
        } else if capsule.model.listening || voice.isListening {
            stopListening(send: false)
        } else if isBusy {
            stopAnswering()
        } else if capsule.model.mode == .attach, conversation.choice != nil {
            capsule.model.mode = .compose
        } else {
            stopAndHideComposer(nil)
        }
    }

    // MARK: - Control

    private func wireControl() {
        conversation.memoryContext = { [weak self] in
            guard let self else { return "" }
            return OwnerMemory(besideHistory: self.history.file).context
        }
        runner.confirmMemory = { [weak self] line in
            guard let self else { return false }
            let approval = Approval(question: "Save this preference for future tasks?\n“\(line)”", verb: "Save")
            return await self.askOwner(approval, clickOnly: true) == .approved
        }
        runner.onPausedDuringSpeech = { [weak self] in self?.correctionForPausedTask = $0 }
        runner.onTaskChange = { [weak self] task in
            guard let self else { return }
            if self.preferences.model.page == .history {
                self.preferences.model.taskRecords.removeAll { $0.id == task.id }
                if task.resumable { self.preferences.model.taskRecords.insert(task, at: 0) }
            }
            self.pausedInChat = task.phase == .paused && task.resumable ? task.id : nil
            if task.phase == .paused {
                self.capsule.model.notice = "Task paused. Resume in Chats."
            }
        }
        let executor = runner.executor
        runner.ownerSpeaking = { [weak self] in self?.voice.midUtterance == true }
        runner.ownerSpeechProgress = { [weak self] in self?.voice.speechProgress ?? 0 }
        executor.cursor = cursor
        executor.history = history
        executor.ownWindows = { [weak self] in
            ([self?.capsule.frame ?? .zero, self?.preferences.frame ?? .zero] + (self?.perch?.frames ?? [])).filter { !$0.isEmpty }
        }
        executor.settingsWindow = { [weak self] in self?.preferences.spot }
        // Before every key: keys must reach the app, never the composer.
        executor.releaseKeyboard = { [weak self] in
            guard let self, !self.preferences.isKey else { return false }
            return self.capsule.releaseKeyboard()
        }
        // Only the executor's own questions, built from what it read on screen, approve actions.
        executor.controlMode = { ControlGate.setting }
        executor.approve = { [weak self] approval in await self?.askOwner(approval) ?? .withdrawn }
        // The canvas, answer and all, steps aside, so the action reaches the app beneath.
        executor.canvasOutOfTheWay = { [weak self] aside, points in self?.canvas.stepAside(aside, at: points) }
        executor.handBack = { [weak self] line in
            guard let self else { return }
            self.capsule.model.notice = line
            self.capsule.model.noticeButton = nil
            self.capsule.model.noticeSecondButton = nil
            self.capsule.model.noticeNeedsClick = false
        }
        executor.needsPermission = { [weak self] bundleID, name in
            self?.pendingControlNotice = (bundleID, name)
            self?.showControlNotice(bundleID: bundleID, name: name)
        }
        // Wingsuit's own settings, when the owner asks the model to change one: through the same
        // handlers as Settings, with one line on the bar saying what changed.
        runner.ownSettings = OwnSettings.live(preferences.model, composer: capsule) { [weak self] line in
            self?.capsule.model.notice = line
            self?.capsule.model.noticeButton = nil
            self?.capsule.model.noticeSecondButton = nil
        }
        runner.ownSettings?.open = { [weak self] page in
            let wanted = page?.trimmingCharacters(in: .whitespaces).lowercased()
            if let wanted, !wanted.isEmpty && SettingsPage.shortcutSearch(wanted) {
                self?.preferences.model.showingShortcuts = true
            }
            self?.showSettings(SettingsPage.destination(wanted))
        }
        canvas.history = history
        canvas.reservedZone = { [weak self] in Canvas.reservedZone(aroundBar: self?.capsule.frame ?? .zero) }
        // The model's questions ask for information; the answer never approves anything. They
        // are shown as the model's; only Wingsuit's own question when stuck is shown as Wingsuit's.
        runner.ask = { [weak self] question in await self?.askInformation(question) }
        runner.askForHelp = { [weak self] question in await self?.askInformation(question, asker: "Wingsuit") }
        runner.onRole = { [weak self] role in self?.capsule.model.activeRole = role }
        runner.onModelUsage = { [weak self] usage in self?.preferences.model.lastUsage = usage }
        runner.onStatus = { [weak self] status in self?.capsule.model.status = status }
        // Words beside the work; empty words take back a preface the model wrote before acting.
        runner.onMessage = { [weak self] text, streaming, about in
            guard let self else { return }
            if text.isEmpty { self.canvas.clear(Canvas.answer) } else { self.canvas.say(text, streaming: streaming, beside: about) }
            if !streaming { self.readReply(text) }
        }
        runner.onEnd = { [weak self] problem in
            guard let self else { return }
            // The runner handles double Esc itself, bypassing stopAnswering().
            if problem == TaskRunner.stoppedByOwner { self.speaker.stop() }
            if let problem, self.correctionForPausedTask == nil || problem == TaskRunner.stoppedByOwner {
                self.discardSpeech(evenIfIdle: problem == TaskRunner.stoppedByOwner)
            }
            self.withdrawQuestions()
            self.capsule.model.working = false
            self.canvas.finishAnswer()
            self.capsule.model.status = nil
            let permission = self.pendingControlNotice
            self.pendingControlNotice = nil
            if let problem {
                // A refused quick command ends immediately. Keep its actionable notice
                // instead of replacing it with the diagnostic meant for the planner.
                if let permission, problem != TaskRunner.stoppedByOwner,
                   !ControlAccess.allows(permission.id) {
                    self.showControlNotice(bundleID: permission.id, name: permission.name)
                    return
                }
                // Esc twice is the owner stopping it, not a problem.
                if problem == TaskRunner.stoppedByOwner {
                    self.cancelledByOwner = true
                } else {
                    self.problemNotice = problem
                }
                self.capsule.model.notice = problem
                self.capsule.model.noticeButton = nil
                self.capsule.model.noticeSecondButton = nil
            }
        }
    }

    /// The next spoken correction can start before an earlier "yes" finishes
    /// transcribing. Keep the same review open until the owner finishes speaking.
    /// A decline or withdrawal can always settle it, including during Stop.
    static func approvalResponder(voice: Voice, blocked: @escaping () -> Void,
                                  settle: @escaping (Bool, String?) -> Void) -> (Bool, String?) -> Void {
        let once = Once()
        return { yes, how in
            guard !yes || !voice.midUtterance else { blocked(); return }
            once.run { settle(yes, how) }
        }
    }

    /// Asks the owner to approve an action on the composer and waits for the answer. The yes
    /// button names the deed ("Click "Submit"", "Press Return"); both buttons take only a
    /// deliberate click. A clear yes or no typed, or said with echo cancellation on (`heard`),
    /// answers it too. While the question is up, the agent cursor and every
    /// canvas item are hidden, so nothing drawn can pose as the question or cover it.
    private func askOwner(_ approval: Approval, clickOnly: Bool = false) async -> Executor.ApprovalOutcome {
        withdrawQuestions()
        if state == .docked { rise() }
        let clickOnly = clickOnly || approval.kind == .permanentDeletion
        let camera = approval.kind == .camera ? conversation.choice : nil
        var rememberCamera = false
        let outcome: Executor.ApprovalOutcome = await withCheckedContinuation { continuation in
            let answer = Self.approvalResponder(voice: voice, blocked: { [weak self] in
                self?.answerHint("Finish speaking or turn off the mic, then confirm.")
            }) { [weak self] yes, how in
                rememberCamera = yes && how == "rememberCamera"
                continuation.resume(returning: Self.approvalOutcome(yes: yes, how: how))
                guard let self else { return }
                self.history.record(.approval, Self.approvalLine(approval, yes: yes, how: how))
                self.answerPending = nil
                self.answerByWords = nil
                self.approvalRequiresClick = false
                self.approvalAskedAt = .distantFuture
                self.answerHint(nil)
                self.capsule.model.dismissApproval()
                self.canvas.hideAll(false)
                if how?.hasPrefix("by voice") == true {
                    self.answerHint(yes ? "Approved by voice" : "Declined by voice")
                }
            }
            approvalRequiresClick = clickOnly
            answerPending = { answer(false, "withdrawn") }
            // OwnerWords accepts only a deliberate hardware submission or a
            // clear answer from the echo-cancelled mic while this card is active.
            answerByWords = { [weak self] yes, method in
                if yes && clickOnly { self?.answerHint("Click \(approval.verb) to confirm."); return }
                answer(yes, method)
            }
            cursor.disappear()
            canvas.hideAll(true)
            capsule.model.presentApproval(approval) { answer($0, nil) }
            if let camera, approval == CameraConsent.question(for: camera), let id = capsule.model.approvalID {
                capsule.model.rememberCamera = { [weak self] in
                    guard let self, self.capsule.model.displayedReview == id,
                          self.conversation.choice == camera else { return }
                    answer(true, "rememberCamera")
                }
            }
            capsule.model.canSpeakApproval = !clickOnly && voice.isListening && voice.echoCancelled
            approvalAskedAt = Date()
            openCapsule(focus: false)
        }
        if rememberCamera, let camera, !Task.isCancelled {
            if AVCaptureDevice.authorizationStatus(for: .video) == .notDetermined {
                _ = await AVCaptureDevice.requestAccess(for: .video)
            }
            guard !Task.isCancelled, conversation.choice == camera,
                  AVCaptureDevice.authorizationStatus(for: .video) == .authorized else { return .withdrawn }
            _ = preferences.model.cameraConsent.allow(camera, status: .authorized)
        }
        return outcome
    }

    static func approvalOutcome(yes: Bool, how: String?) -> Executor.ApprovalOutcome {
        if how == "withdrawn" { return .withdrawn }
        return yes ? .approved : .declined
    }

    /// Keep the outcome without retaining screen labels, key sequences or spoken words.
    static func approvalLine(_ approval: Approval, yes: Bool, how: String?) -> String {
        let outcome = approvalOutcome(yes: yes, how: how)
        let line = "\(approval.kind.rawValue) · \(outcome.rawValue)"
        guard outcome != .withdrawn else { return line }
        if how == "rememberCamera" { return line + " by click · Allow for this model" }
        let method = how?.hasPrefix("by voice") == true ? "voice" : how == nil ? "click" : "typing"
        return "\(line) by \(method)"
    }

    /// Puts a question to the owner and waits for their typed or spoken answer, or Skip. The
    /// model's question is its own words (or words planted on a page it read), so it is labelled
    /// as the model's, never as Wingsuit's. `asker` is "Wingsuit" only for Wingsuit's own fixed
    /// question when a task is stuck.
    private func askInformation(_ question: String, asker: String = "The model") async -> String? {
        withdrawQuestions()
        if state == .docked { rise() }
        return await withCheckedContinuation { continuation in
            let once = Once()
            let answer: (String?) -> Void = { [weak self] words in
                once.run {
                    let trimmed = words?.trimmingCharacters(in: .whitespacesAndNewlines)
                    continuation.resume(returning: trimmed?.isEmpty == false ? trimmed : nil)
                    guard let self else { return }
                    self.informationPending = nil
                    self.capsule.model.awaitingInformation = false
                    self.capsule.model.text = ""
                    self.capsule.releaseKeyboard()
                    self.capsule.model.notice = nil
                    self.capsule.model.noticeSecondButton = nil
                    self.capsule.model.onNoticeSecondButton = nil
                    self.canvas.hideAll(false)
                }
            }
            informationPending = answer
            capsule.model.awaitingInformation = true
            capsule.model.text = ""
            canvas.hideAll(true)
            capsule.model.mode = .compose
            capsule.model.questionSource = asker == "Wingsuit" ? "Wingsuit" : "Model question"
            capsule.model.notice = question
            capsule.model.noticeNeedsClick = false
            capsule.model.noticeButton = nil
            capsule.model.noticeSecondButton = "Skip"
            capsule.model.onNoticeSecondButton = { answer(nil) }
            openCapsule(focus: true)
        }
    }

    /// Settles any question waiting for the owner: an approval as withdrawn, the model's question as
    /// skipped. Called before anything takes the question off the screen (Settings, another
    /// model, a new question), so the task never waits on a question the owner can no longer see,
    /// and their next words are never taken as the answer to it.
    private func withdrawQuestions() {
        answerPending?()
        informationPending?(nil)
    }

    /// Ask macOS only for the app named on the card. A grant never retries the action.
    private func showControlNotice(bundleID: String, name: String) {
        guard answerPending == nil, informationPending == nil else { return }
        let access = CapsuleModel.Access.control(bundleID: bundleID, name: name)
        guard capsule.model.access != access else { return }
        let message = "Let Wingsuit control \(name)."
        capsule.model.presentAccess(access, message: message, button: "Allow") { [weak self] in
            guard let self else { return }
            self.refreshAccess()
            guard self.capsule.model.access == access else { return }
            _ = ControlAccess.request([bundleID])
            self.refreshAccess()
            guard self.capsule.model.access == access else { return }
            self.showAccessSettings(access, pane: .control, message: message)
        }
        revealAccessCard()
    }

    /// Route every final transcript with the review visible at speech onset. A correction can
    /// withdraw that review and redirect the running task. For chat replies, join fragments
    /// with the previous request and keep what the owner pointed at while speaking.
    private func heard(_ text: String, pointing: [Pointing] = [], from source: OwnerWords.Source, review: UUID?) {
        capsule.model.dictation = ""
        let route = OwnerWords.reviewedRoute(text, from: source, at: moment, heardDuring: review,
                                             visible: capsule.model.displayedReview)
        if let id = correctionForPausedTask {
            correctionForPausedTask = nil
            if route != .stop {
                let saved = route == .start && review == nil && runner.savePausedCorrection(text, taskID: id)
                answerHint(saved ? "Correction saved. Resume in Chats." : "Task paused. Repeat the correction after resuming.")
                return
            }
        }
        guard route == .start else {
            follow(route, text, pointing: pointing, how: "by voice (\u{201C}\(text)\u{201D})")
            return
        }
        var request = text
        var pointed = pointing
        if let last = lastSpoken, isBusy, Date().timeIntervalSince(last.at) < 12 {
            request = last.text + " " + text
            pointed = last.pointing + pointing
        }
        lastSpoken = (request, Date(), pointed)
        submit(request, pointing: pointed, route: .start)
    }

    // MARK: - Voice

    /// The words of the turn being spoken, as they come in: shown in the bar, and the wings show
    /// they are being heard until a moment after the last new words.
    private func heardWords(_ text: String) {
        let changed = text != capsule.model.dictation
        capsule.model.dictation = text
        guard changed, !text.isEmpty else { return }
        heardAt = Date()
        refreshMood()
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(Tuning.hearingHold + 0.05))
            self?.refreshMood()
        }
    }

    private func startListening(reconnecting: Bool = false) {
        listenAfterRestyle = false
        _ = listeningSession.pausedForReply(wasListening: false)
        if preferences.model.micWaiting {
            capsule.model.listening = voice.isListening || startingVoice != nil
            if preferences.model.transferring != nil && startingVoice == nil {
                answerHint("Finish downloading the voice model in Settings.")
            }
            return
        }
        // On the notch the composer opens below it as the owner starts talking.
        if onNotch, state == .aloft, !capsule.isShown { openCapsule(focus: false) }
        preferences.model.preparingMic = true
        heardAt = .distantPast
        capsule.model.startingMic = true
        // A new device or listening session cannot inherit playback authorized for the old mic.
        let wasSpeaking = speaker.speaking
        if wasSpeaking { speaker.stop() }
        speaker.listening = true
        capsule.model.listening = true
        // Listening, including automatic startup, leaves access cards and approvals in place.
        refreshAccess()
        if answerPending == nil, informationPending == nil, capsule.model.access == nil {
            capsule.model.notice = nil
        }
        capsule.model.text = ""
        startingVoice?.cancel()
        startingVoice = Task { [weak self] in
            guard let self else { return }
            do {
                if wasSpeaking { try await Task.sleep(for: .milliseconds(160)) }
                try await self.voice.start()
                guard !Task.isCancelled else { return }
                UserDefaults.standard.set(true, forKey: "usedVoice")
                self.capsule.model.canSpeakApproval = self.answerPending != nil && !self.approvalRequiresClick && self.voice.echoCancelled
                // Pressed again while the model was loading: stop at once.
                if !self.capsule.model.listening { self.voice.cancel() }
                else if reconnecting { self.answerHint("Mic reconnected · Repeat the last phrase") }
            } catch {
                guard !Task.isCancelled else { return }
                self.capsule.model.listening = false
                self.capsule.model.voiceStatus = nil
                self.speaker.listening = false
                self.showVoiceProblem(error)
            }
            self.capsule.model.startingMic = false
            self.preferences.model.preparingMic = false
            self.preferences.model.installed = Voice.installedModels
            self.startingVoice = nil
            self.syncNotch()
            // The microphone is live only now: the listening breath begins here.
            self.refreshMood()
        }
    }

    /// Stops listening. With `send`, what was heard goes to the model as a request.
    private func stopListening(send: Bool, interrupted: Bool = false) {
        if !send { correctionForPausedTask = nil }
        if !interrupted { listeningSession.end() }
        listenAfterRestyle = false
        defer { speaker.listening = false }
        capsule.model.canSpeakApproval = false
        capsule.model.listening = false
        capsule.model.voiceStatus = nil
        startingVoice?.cancel()
        startingVoice = nil
        capsule.model.startingMic = false
        preferences.model.preparingMic = false
        guard voice.isListening else { voice.cancel(); return }
        if send {
            voice.finish { [weak self] text, pointing, echoCancelled, review in
                self?.heard(text, pointing: pointing, from: .micOff(echoCancelled: echoCancelled), review: review)
            }
        } else {
            voice.cancel()
        }
        capsule.model.text = ""
        refreshMood()
    }

    @objc private func toggleListening(_ sender: Any?) {
        if preferences.isKey { preferences.close() }
        if state == .docked { rise() }
        if capsule.model.listening { stopListening(send: true) } else { startListening() }
    }

    private func showVoiceProblem(_ error: Error) {
        // Keep the exact question and its buttons together while the owner reviews them.
        if answerPending != nil || informationPending != nil {
            answerHint("Voice is unavailable. Use the controls below.")
            return
        }
        capsule.model.noticeButton = nil
        defer { problemNotice = capsule.model.notice }
        switch error {
        case Voice.Problem.microphoneDenied:
            showAccessSettings(.microphone, pane: .microphone, message: "Let Wingsuit use your microphone.")
            revealAccessCard()
        case Voice.Problem.noMicrophone:
            capsule.model.notice = "No microphone is connected."
        default:
            capsule.model.notice = Voice.isOnDisk(Voice.model)
                ? "The voice model didn\u{2019}t load. Try again."
                : "Couldn\u{2019}t download the voice model."
        }
    }

    // MARK: - Settings

    @objc private func openSettings(_ sender: Any?) {
        showSettings(nil)
    }

    @objc private func closeKeyWindow(_ sender: Any?) {
        if preferences.isKey { preferences.close() }
        else { stopAndHideComposer(sender) }
    }

    private func showSettings(_ page: SettingsPage?) {
        // Showing Settings doesn't dismiss the visible microphone or stop an active turn.
        // Keep in-flight approvals on the composer. A settings action cannot answer them.
        refreshSettings()
        preferences.show(page)
    }

    private func useModel(_ choice: ModelChoice, fromSettings: Bool) {
        if runner.isRunning { pauseCurrentTask() }
        if startingControl != nil { stopAnswering() }
        withdrawQuestions()
        runner.forget()
        cancelWarmUp()
        warmedAt = .distantPast
        let firstModel = conversation.choice == nil
        if conversation.choice != choice { preferences.model.cameraConsent.revoke() }
        conversation.attach(choice)
        canvas.clear(Canvas.answer)
        capsule.model.notice = nil
        capsule.model.noticeButton = nil
        capsule.model.mode = .compose
        capsule.model.attach.cancel()
        preferences.model.choice = choice
        if preferences.model.beginAccessSetup(firstModel: firstModel) {
            // The picker and composer share a floating panel. Keep it clear of
            // setup, including while the owner visits System Settings.
            listenWhenLanded = false
            capsule.hide()
            showSettings(.permissions)
        } else if !fromSettings {
            openCapsule(focus: true)
        }
        // A model in LM Studio is got ready now (the picker's own test waits for the same load),
        // with the line under the bar.
        Task { [weak self] in await self?.readyLocalModel(choice) }
    }

    private func refreshSettings() {
        refreshAccess()
        let settings = preferences.model
        settings.art = art
        settings.lastUsage = runner.modelUsage
        settings.choice = conversation.choice
        settings.busyWithTask = isBusy
        settings.voice = Voice.model
        settings.installed = Voice.installedModels
        settings.style = .current
        settings.hasNotch = TopGeometry(screen: screen).cutoutBand != nil
        settings.control = ControlGate.setting
        settings.onRefreshPermissions?()
    }

    /// A request during the return belongs to the incoming composer. Its saved
    /// location can differ from the outgoing style's.
    @discardableResult
    private func performMove(_ move: ComposerMove) -> Bool {
        guard !quitting else { return false }
        if state == .returning || state == .docked {
            movesOnTakeoff.append(move)
            if state == .docked { rise() }
            else if afterDocking == nil { afterDocking = { [weak self] in self?.rise() } }
            return true
        }
        if state == .aloft, !capsule.isShown { openCapsule(focus: false) }
        guard capsule.move(move, on: screen) else {
            answerHint("Already at the edge of the screen.")
            return false
        }
        if preferences.model.centered { preferences.model.onCenter?(false) }
        if state == .rising, !onNotch { overlay?.updateLanding(capsule.restPose()) }
        return true
    }

    private func wireSettings() {
        let settings = preferences.model
        let hotKey = ComposerHotKey.shared
        hotKey.onPress = { [weak self] in self?.showComposer(nil) }
        settings.onShortcut = { [weak settings] shortcut in
            guard let settings else { return }
            if hotKey.install(shortcut) {
                settings.shortcut = shortcut
                settings.shortcutNotice = nil
                UserDefaults.standard.set(shortcut.rawValue, forKey: ComposerShortcut.key)
            } else {
                settings.shortcutNotice = "That shortcut is in use. Choose another."
            }
        }
        if !hotKey.install(settings.shortcut) {
            settings.shortcut = .none
            settings.shortcutNotice = "Your shortcut is in use. Choose another."
        }
        settings.speaker.beforePlayback = { [weak self] in
            await self?.voice.waitForMicClose()
        }
        settings.speaker.beforePreview = { [weak self] in
            self?.pauseMicForPlayback()
        }
        settings.attach.canApply = { [weak self] in self?.isBusy == false }
        settings.attach.onAttached = { [weak self] choice in self?.useModel(choice, fromSettings: true) }
        settings.onStyle = { [weak self] in self?.applyStyle($0) }
        settings.onNewChat = { [weak self] in
            guard let self, !self.isBusy else { return }
            if self.voice.midUtterance { self.discardSpeech() }
            self.history.endSession()
            self.pausedInChat = nil
            self.canvas.clear(Canvas.answer)
            self.showComposer(nil)
        }
        settings.onForget = { [weak self] in
            guard let self, !self.isBusy else { return }
            self.lastSpoken = nil
            self.startingWords = []
            self.startingPointing = []
            self.runner.forget()
            self.conversation.forget()
        }
        settings.onVoice = { [weak self] choice in
            guard let self, choice != Voice.model, !settings.voiceBusy else { return }
            if self.capsule.model.listening || self.voice.isListening { self.stopListening(send: false) }
            Voice.model = choice
            self.voice.unload()
            settings.voice = choice
            settings.voiceLine = nil
        }
        settings.onDownload = { [weak self] selected in
            guard let self, !settings.voiceBusy else { return }
            settings.installed = Voice.installedModels
            guard !settings.installed.contains(selected) else { return }
            settings.voiceLine = nil
            settings.transferring = selected
            Task {
                defer {
                    settings.installed = Voice.installedModels
                    settings.transferring = nil
                    settings.voiceProgress = nil
                }
                do {
                    try await self.voice.download(selected) { percent in
                        guard settings.transferring == selected else { return }
                        settings.voiceProgress = Double(min(100, max(0, percent))) / 100
                    }
                } catch {
                    settings.voiceLine = "Couldn’t download \(selected.title). Check your connection and free space."
                }
            }
        }
        settings.onMove = { [weak self] move in self?.performMove(move) ?? false }
        settings.onCenterNow = { [weak self] in
            guard let self, !self.quitting else { return }
            if self.state == .returning || self.state == .docked {
                self.movesOnTakeoff.removeAll()
                self.centerOnTakeoff = true
                if self.state == .docked { self.rise() }
                else if self.afterDocking == nil { self.afterDocking = { [weak self] in self?.rise() } }
                return
            }
            if self.state == .aloft && !self.capsule.isShown { self.openCapsule(focus: false) }
            self.capsule.move(to: "top center")
            if self.state == .rising, !self.onNotch { self.overlay?.updateLanding(self.capsule.restPose()) }
        }
        settings.onCenter = { [weak self, weak settings] center in
            settings?.centered = center
            self?.capsule.centredChanged(center)
            if center { settings?.onCenterNow?() }
        }
        settings.onRefreshPermissions = { [weak settings] in
            settings?.updatePermissions(screen: ScreenEyes.isAllowed, control: ControlAccess.isAllowed,
                                        microphone: AVCaptureDevice.authorizationStatus(for: .audio) == .authorized)
            settings?.cameraConsent.refresh(main: settings?.choice, status: AVCaptureDevice.authorizationStatus(for: .video))
        }
        settings.onAllowCamera = { [weak settings] choice in
            guard let settings, settings.choice == choice else { return }
            settings.permissionLine = nil
            let status = AVCaptureDevice.authorizationStatus(for: .video)
            switch settings.cameraConsent.allow(choice, status: status) {
            case .request:
                Task { @MainActor [weak settings] in
                    guard settings?.cameraConsent.pending == choice else { return }
                    _ = await AVCaptureDevice.requestAccess(for: .video)
                    settings?.onRefreshPermissions?()
                }
            case .settings:
                settings.permissionLine = PrivacyPane.camera.open()
            case nil:
                settings.onRefreshPermissions?()
            }
        }
        settings.onContinueSetup = { [weak self] in self?.preferences.close() }
        settings.onSetupClosed = { [weak self] in
            Task { @MainActor in
                guard let self, !self.quitting, self.state == .aloft, !self.capsule.isShown else { return }
                self.openCapsule(focus: NSApp.isActive)
            }
        }
        settings.onAllowScreen = { [weak self, weak settings] in
            settings?.permissionLine = ScreenEyes.ask()
            self?.refreshSettings()
        }
        settings.onAllowControl = { [weak self, weak settings] in
            settings?.permissionLine = PrivacyPane.control.open()
            self?.refreshSettings()
        }
        settings.onControl = { [weak self] choice in
            guard let self, choice != ControlGate.setting else { return }
            // A task started (or still starting) under the old choice does not carry on under the new one.
            if self.runner.isRunning || self.startingControl != nil { self.stopAnswering() }
            ControlGate.setting = choice
            settings.control = choice
            self.refreshAccess()
        }
        settings.onResumeTask = { [weak self] id in self?.resumeTask(id) }
        settings.onPauseTask = { [weak self] in self?.pauseCurrentTask() }
        settings.onShowHistory = { [weak self] in
            guard let self else { return }
            settings.refreshChats(from: self.history)
            settings.taskRecords = self.runner.tasksForDisplay
        }
        settings.onRenameChat = { [weak self, weak settings] chat, name in
            guard let self, let settings else { return false }
            let saved = self.history.rename(chat, to: name)
            settings.onShowHistory?()
            if !saved { settings.historyProblem = "Couldn’t rename this chat. It may have changed. Try again." }
            return saved
        }
        settings.onDeleteChat = { [weak self, weak settings] chat in
            guard let self, let settings else { return false }
            guard !self.isBusy else {
                settings.historyProblem = "Wait for the current task to finish before deleting a chat."
                return false
            }
            let latest = self.history.sections(limit: 1).first == chat
            let saved = self.history.delete(chat)
            // Deletion shifts every subsequent numeric index. Do not let an
            // open detail view quietly switch to the next conversation.
            settings.selectedChatID = nil
            settings.onShowHistory?()
            guard saved else {
                settings.historyProblem = "Couldn’t delete this chat. Check the refreshed list and try again."
                return false
            }
            if latest {
                self.speaker.stop()
                self.canvas.clear(Canvas.answer)
            }
            // Both conversation buffers can contain context from earlier
            // turns. Forget the transient context, keeping other saved chats.
            settings.onForget?()
            return true
        }
        settings.onClearHistory = { [weak self] in
            guard let self, !self.isBusy else { return }
            guard self.history.clear(), TaskRecording.clear(besideHistory: self.history.file) else {
                settings.historyProblem = "Couldn’t clear the history file on this Mac."
                return
            }
            settings.historyProblem = nil
            settings.sections = []
            settings.taskRecords = []
            self.speaker.stop()
            settings.onForget?()
            self.canvas.clear()
        }
        // A permission granted in System Settings shows as soon as Wingsuit is back in front.
        NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.refreshSettings() }
        }
        settings.onAllowMicrophone = { [weak self] in
            guard let self else { return }
            self.preferences.model.permissionLine = nil
            if AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined {
                Task {
                    _ = await AVCaptureDevice.requestAccess(for: .audio)
                    self.refreshSettings()
                }
            } else {
                self.preferences.model.permissionLine = PrivacyPane.microphone.open()
            }
        }
    }

    // MARK: - The composer

    /// Opens the composer. An opening that listens starts the microphone at once, or, while the
    /// wings are still flying up, once they have landed (`landed`).
    private func openCapsule(focus: Bool, opening: ComposerOpening = .automatic) {
        let wasVisible = capsule.isShown
        // Offer new capture choices before listening on a foreground open.
        // Background launches, automatic reopens and ongoing work stay clear.
        if focus, opening != .automatic, !wasVisible, !isBusy, !voice.isListening, !speaker.speaking,
           answerPending == nil, informationPending == nil, let main = conversation.choice,
           preferences.model.beginCaptureReview(for: main) {
            listenWhenLanded = false
            showSettings(.permissions)
            return
        }
        // Placed before it shows, so it never moves once it has.
        if !wasVisible, onNotch, let perch { capsule.settle(on: perch.geometry, underNotch: true) }
        // First launch, or no model yet: the first thing to do is attach one.
        if conversation.choice == nil && answerPending == nil { capsule.model.mode = .attach }
        refreshAccess()
        capsule.show(focus: focus && !preferences.isKey)
        switch opening.listening(enabled: preferences.model.listenOnOpen, active: NSApp.isActive,
                                 wasVisible: wasVisible, flying: state == .rising) {
        case .now: listenOnOpen()
        case .afterLanding: listenWhenLanded = true
        case .no: break
        }
    }

    /// Starts listening for an opening that listens, unless something else has the composer by
    /// now: Settings, a task, a question, words already typed.
    private func listenOnOpen() {
        guard capsule.isShown, !preferences.isKey, !quitting, !isBusy, !preferences.model.micWaiting,
              AVCaptureDevice.authorizationStatus(for: .audio) == .authorized,
              !voice.isListening, !capsule.model.listening, capsule.model.mode == .compose,
              capsule.model.text.isEmpty, answerPending == nil, informationPending == nil else { return }
        startListening()
    }

    /// The wings have landed and the flying pair is gone: now the microphone, if this opening
    /// listens, after a short beat, and the voice model, if the warm-up asked for it.
    private func landed() {
        if preloadVoiceWhenLanded {
            preloadVoiceWhenLanded = false
            Task { [weak self] in await self?.voice.preload() }
        }
        let generation = listeningSession.generation
        if listenAfterRestyle {
            // Keep the intent until the final style lands, even if the owner selects
            // another style during the short pause before the microphone comes back.
            listenWhenLanded = false
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(Tuning.listenAfterLanding))
                guard let self, self.state == .aloft, self.listenAfterRestyle,
                      self.listeningSession.generation == generation else { return }
                self.listenAfterRestyle = false
                guard !self.quitting, self.capsule.isShown,
                      !self.voice.isListening, !self.capsule.model.listening, !self.speaker.speaking else { return }
                self.startListening()
            }
            return
        }
        guard listenWhenLanded else { return }
        listenWhenLanded = false
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(Tuning.listenAfterLanding))
            guard let self, self.state == .aloft, self.listeningSession.generation == generation else { return }
            self.listenOnOpen()
        }
    }

    /// The visible menu area changes when switching into or out of a full-screen Space.
    /// Refit the existing panel without taking the keyboard or starting another listening turn.
    @objc private func spaceChanged(_ notification: Notification) {
        guard state == .aloft, capsule.isShown, !capsule.model.dragging else { return }
        capsule.updateVisibleArea(TopGeometry(screen: screen))
    }

    @objc private func screensChanged(_ notification: Notification) {
        let geometry = TopGeometry(screen: screen)
        preferences.model.hasNotch = geometry.cutoutBand != nil
        guard state != .returning else { return }
        if state == .aloft, flight.needsReturn(onNotch: onNotch, hasNotch: geometry.cutoutBand != nil) {
            reseatIfLookChanged()
            return
        }
        // Space, menu and Dock changes also emit this notification. Preserve the
        // active capture and its fitted width when the physical cutout hasn't moved.
        if onNotch, state == .aloft, perch?.geometry.frame != geometry.frame ||
            perch?.geometry.cutoutBand != geometry.cutoutBand {
            leaveNotch()
            if let art, let rest = NotchLayout.restPose(
                geometry: geometry, island: nil, micLive: capsule.model.listening || voice.isListening, art: art
            ) {
                seatOnNotch(geometry: geometry, pose: rest)
            } else {
                // The cutout is gone (the lid closed, say): the wings go back onto the bar.
                onNotch = false
                capsule.model.wingsShown = true
                capsule.settle(on: geometry)
                openCapsule(focus: false)
                return
            }
        }
        guard capsule.isShown, !capsule.model.dragging else { return }
        capsule.updateVisibleArea(geometry)
    }

    // MARK: - The wings on the notch

    private func seatOnNotch(geometry: TopGeometry, pose: WingPose, reading: IslandReading? = nil) {
        guard let art else { return }
        var island: IslandMeasure?
        if case .island(let measure)? = reading { island = measure }
        let perch = NotchPerch(art: art, screen: screen, geometry: geometry, pose: pose, mood: mood,
                               island: island, micLive: capsule.model.listening || voice.isListening)
        perch.onClick = { [weak self] in self?.wingsClicked() }
        perch.show()
        if let reading { perch.follow(reading) }
        self.perch = perch
        syncNotch()
    }

    /// Begin measuring before planning the flight. The same cropped stream follows
    /// the island through landing, mic changes and any simultaneous activities.
    private func trackIsland(on screen: NSScreen, geometry: TopGeometry) {
        guard !islandWatch.isWatching, ScreenEyes.isAllowed else { return }
        islandWatch.start(displayID: screen.displayID, geometry: geometry) { [weak self] reading in
            guard let self, self.onNotch, self.flight.displayed == .notch,
                  self.state == .rising || self.state == .aloft else { return }
            if let perch = self.perch {
                perch.follow(reading)
            } else if self.state == .rising, let art = self.art,
                      let target = NotchLayout.landing(reading, geometry: geometry,
                        micLive: self.capsule.model.listening || self.voice.isListening, art: art) {
                self.overlay?.updateLanding(target)
            }
        }
    }

    private func syncNotch() {
        guard state != .returning, onNotch, let perch else { return }
        let model = capsule.model
        let microphone = model.listening || voice.isListening || startingVoice != nil
        perch.setMicLive(microphone)
        if ScreenEyes.isAllowed {
            trackIsland(on: screen, geometry: perch.geometry)
        } else {
            islandWatch.stop()
            perch.follow(NotchLayout.indicators(perch.geometry, microphone: microphone, recording: model.working))
        }
    }

    private func leaveNotch() {
        islandWatch.stop()
        perch?.hide()
        perch = nil
    }

    /// A click on the wings opens the composer below the notch, or puts it away again. While the
    /// owner is being asked something it only brings the question forward.
    private func wingsClicked() {
        guard state == .aloft else { return }
        if capsule.isShown, answerPending == nil, informationPending == nil {
            stopListening(send: false)
            capsule.hide()
        } else {
            openCapsule(focus: true, opening: .user)
        }
    }

    /// Keeps `mood` in step with the composer's state, whatever changes it.
    private func watchMood() {
        withObservationTracking {
            _ = speaker.speaking
            _ = speaker.playing
            _ = capsule.model.listening
            _ = capsule.model.working
            _ = capsule.model.status
            _ = capsule.model.notice
        } onChange: { [weak self] in
            // Called just before the change: look once it has happened.
            Task { @MainActor in
                self?.refreshMood()
                self?.watchMood()
            }
        }
    }

    private func refreshMood() {
        let model = capsule.model
        model.speaking = speaker.speaking
        model.playing = speaker.playing
        if !model.speaking { voice.audibleReply = nil }
        syncNotch()
        preferences.model.busyWithTask = model.working
        if wasWorking, !model.working {
            if preferences.model.page == .history, !preferences.frame.isEmpty { preferences.model.onShowHistory?() }
            if cancelledByOwner {
                // Stopped by the owner: straight back to rest, with no settle and no droop.
                problemNotice = nil
            } else if model.notice == nil || model.notice != problemNotice {
                finishedAt = Date()
                // Back to rest once the settle is over.
                Task { @MainActor [weak self] in
                    try? await Task.sleep(for: .seconds(WingMood.doneDuration))
                    self?.refreshMood()
                }
            }
            cancelledByOwner = false
        }
        // New work began straight after a stop (a new request replaces the old): the flag
        // belonged to the old work.
        if model.working { cancelledByOwner = false }
        wasWorking = model.working
        if model.notice == nil || model.notice != problemNotice { problemNotice = nil }
        // Listening shows once the microphone is really live, not while it starts.
        let live = model.listening && voice.isListening
        let next = WingMood.derive(
            listening: live, hearing: live && Date().timeIntervalSince(heardAt) < Tuning.hearingHold,
            working: model.working, status: model.status,
            asking: answerPending != nil || informationPending != nil, problem: problemNotice != nil,
            justFinished: Date().timeIntervalSince(finishedAt) < WingMood.doneDuration
        )
        // Each new action is a new beat, even when the mood stays the same.
        let newAction = next == .acting && model.status != moodStatus
        moodStatus = model.status
        guard next != mood || newAction else { return }
        mood = next
        perch?.setMood(next, restart: newAction)
        capsule.model.setMood(next, restart: newAction)
        debugLog("mood: \(next.rawValue)\(model.status.map { " (\($0))" } ?? "")")
    }

    // MARK: - Menus

    private func buildMenus() {
        let main = NSMenu()

        let appItem = NSMenuItem()
        main.addItem(appItem)
        let appMenu = NSMenu()
        let show = appMenu.addItem(withTitle: "Show Composer", action: #selector(showComposer(_:)), keyEquivalent: "n")
        show.target = self
        let hide = appMenu.addItem(withTitle: "Close Window", action: #selector(closeKeyWindow(_:)), keyEquivalent: "w")
        hide.target = self
        let stop = appMenu.addItem(withTitle: "Stop", action: #selector(stop(_:)), keyEquivalent: ".")
        stop.target = self
        // Command-D switches between talking and typing.
        let talk = appMenu.addItem(withTitle: "Talk", action: #selector(toggleListening(_:)), keyEquivalent: "d")
        talk.target = self
        appMenu.addItem(.separator())
        let settingsItem = appMenu.addItem(withTitle: "Settings", action: #selector(openSettings(_:)), keyEquivalent: ",")
        settingsItem.target = self
        appMenu.addItem(.separator())
        let updates = appMenu.addItem(withTitle: "Check for Updates", action: #selector(Updates.checkForUpdates(_:)), keyEquivalent: "")
        updates.target = Updates.shared
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Quit Wingsuit", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = appMenu

        let editItem = NSMenuItem()
        main.addItem(editItem)
        let edit = NSMenu(title: "Edit")
        edit.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        edit.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "Z")
        edit.addItem(.separator())
        edit.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editItem.submenu = edit

        NSApp.mainMenu = main
    }
}
