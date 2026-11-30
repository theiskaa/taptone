import AppKit
import OSLog
import SwiftUI
import TaptoneAudio
import TaptoneCore
import TaptoneHaptics

/// Owns the menu, the capture session, the trackpad output, and the windows. Runs on the main actor.
@MainActor
final class MenuBarController: NSObject, NSApplicationDelegate, NSMenuDelegate, NSWindowDelegate {
    private static let privacySettings = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")!
    private static let trackpadSettings = URL(string: "x-apple.systempreferences:com.apple.Trackpad-Settings.extension")!

    /// Quieter than this, with the motor still, a capture update counts as no sound.
    private static let audibleDBFS: Float = -70
    /// How long without sound before the status says it's waiting, so gaps between notes don't flicker it.
    private static let soundHoldNs: UInt64 = 600_000_000

    private let diagnostics = flag("diagnostics")
    private lazy var engine = CaptureEngine(diagnostics: diagnostics)
    private let log = Logger(category: "Session")
    private let settings = Settings()
    private let activity = ActivityModel()
    private lazy var surroundings = AudioSurroundings { [weak self] in self?.surroundingsChanged($0) }
    private lazy var hotKey = HotKey { [weak self] in self?.toggleHaptics() }
    /// Nil when IOKit won't say when trackpads come and go; then a missing one is looked for on a timer.
    private lazy var trackpadWatcher = TrackpadWatcher { [weak self] in self?.trackpadsChanged() }

    // A live session or the kick test, never both.
    private var sessionID: UUID?
    private var output: TrackpadOutput?
    private var kickTest: Task<Void, Never>?
    /// When the session last heard sound, for "Waiting for audio".
    private var lastAudible: UInt64?
    /// Recent reconnects, so one that keeps happening stops instead.
    private var reconnects: [Date] = []
    private var liveTimer: Timer?
    /// Ticks a second of `liveTimer`; zero while it's off.
    private var liveRate = 0.0
    private var pauseTimer: Timer?
    private var updateTimer: Timer?
    /// When the last update check failed, so nothing asks again within the hour.
    private var updateFailedAt: Date?
    private var trackpadTimer: Timer?
    /// Watches for presses while the motor plays, so the bass can step aside for the click.
    private var pressWatcher: PressWatcher?
    /// The status menu is open, or the main window is on screen: something shows the motor's state.
    private var menuIsOpen = false
    private var mainWindowShown = false
    private var quitTask: Task<Void, Never>?

    // Sleep, lock, and other users' sessions.
    private var screenLocked = false
    /// Asleep, the display off, or another user's session in front: nothing starts listening by itself.
    private var suspended = false
    /// This user's session is the one in front.
    private var sessionActive = true
    /// Counts suspensions, so a resume, which waits a second, can tell whether one came since.
    private var suspensions = 0

    /// Calls pause listening only as they start, so pressing play during one still works.
    private var microphoneWasInUse = false
    /// The first launch's welcome starts listening when it closes; reopening it later doesn't.
    private var welcomeStartsListening = false
    /// Listening to resume after the kick test, and the failure to show again if it doesn't.
    private var resumesAfterKickTest = false
    private var failureBeforeKickTest: ActivityModel.Phase?
    /// A Bluetooth trackpad can take a few seconds to come back after wake, and a Magic Trackpad can
    /// connect at any time, so a missing one is looked for again: quickly at first, then now and then.
    private var trackpadRetries = 0
    private var retryingTrackpad = false
    /// The setting as last seen, to tell when it's turned on in the middle of a call.
    private var pausedDuringCalls = true
    /// The trackpad choice as last seen, so only a change of it looks for another trackpad.
    private var trackpadChoice = TrackpadChoice.automatic
    /// The rows of the Trackpad submenu, by menu item tag.
    private var trackpadOptions: [TrackpadChoice.Option] = []
    /// Trackpads whose motor stopped answering while still connected: passed over until the list of
    /// trackpads changes, the Mac wakes, or play is pressed.
    private var unresponsiveTrackpads: Set<UInt64> = []
    /// Without a watcher, trackpads coming and going are looked for on a timer.
    private var trackpadPoll: Timer?
    /// A trackpad passed over is given another chance after half a minute.
    private var unresponsiveTimer: Timer?
    /// The order of trackpads when it was last looked at, to tell a real change from a second look.
    private var lastTrackpadOrder: [UInt64] = []
    /// The apps the running session ignores, so only a real change rewrites the tap.
    private var ignoredApps: Set<String> = []

    private var statusItem: NSStatusItem!
    private lazy var header = MenuHeaderView(settings: settings) { [weak self] in
        self?.toggleHaptics()
    }
    private lazy var updateItem = item("Update Available…", #selector(checkForUpdates))
    private lazy var accessItem = item("Allow System Audio Access…", #selector(openPrivacySettings))
    /// Pauses for an hour while listening; otherwise the way to resume from the keyboard.
    private lazy var pauseItem = item("Pause for 1 Hour", #selector(pauseForAnHour))
    private lazy var previewItem = item("Preview Demo", #selector(togglePreview))
    private lazy var trackpadItem = submenu("Trackpad", [])
    /// Off unless turned on here. Only in the menu with `--diagnostics`, while the remedy is being tried.
    private lazy var clickRoomItem: NSMenuItem = {
        let row = item("Make Room for Clicks", #selector(toggleClickRoom))
        row.toolTip = "The bass pauses for a moment when you press, so the click can be felt."
        row.isHidden = !diagnostics
        return row
    }()
    private lazy var mainWindow: NSWindow = {
        let window = window("Taptone", MainView(activity: activity, settings: settings, actions: .init(
            toggleHaptics: { [weak self] in self?.toggleHaptics() },
            openPrivacySettings: { [weak self] in self?.openPrivacySettings() },
            explainAudioAccess: { [weak self] in self?.explainAudioAccess() },
            toggleKickTest: { [weak self] in self?.toggleKickTest() },
            openTrackpadSettings: { NSWorkspace.shared.open(Self.trackpadSettings) },
            checkForUpdates: { [weak self] in self?.checkForUpdates() }
        )), showsTitle: true, resizesVertically: true)
        window.delegate = self
        return window
    }()
    private var welcomeWindow: NSWindow?

    // MARK: Lifecycle

    func applicationDidFinishLaunching(_ notification: Notification) {
        quitOtherCopies()
        installMainMenu()
        installStatusMenu()
        settings.onChange = { [weak self] in self?.settingsChanged() }
        pausedDuringCalls = settings.pausesDuringCalls
        trackpadChoice = settings.trackpadChoice
        activity.usesMotor = TrackpadActuator.isSupported
        _ = trackpadOrder()
        if trackpadWatcher == nil {
            let poll = Timer(timeInterval: 30, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.trackpadsChanged() }
            }
            poll.tolerance = 5
            RunLoop.main.add(poll, forMode: .common)
            trackpadPoll = poll
        }
        activity.device = OutputDevice.current()
        updateMuted()
        microphoneWasInUse = surroundings.state.microphoneInUse
        applyShortcut()
        render()
        observeSleepAndLock()

        // The first launch explains the audio permission before asking; closing the welcome starts listening.
        // Developer aids, each also an environment variable such as TAPTONE_DEMO=1: `--demo` plays the
        // generated demo instead of listening, `--open` shows the main window, `--welcome` the welcome,
        // and `--diagnostics` logs session details.
        let demo = Self.flag("demo")
        if !demo, AppMover.offerIfNeeded(settings) { return }
        activity.pausedUntil = settings.pausedUntil
        schedulePauseEnd()
        if demo {
            activity.pausedUntil = .distantFuture // Not saved: the next launch listens as usual.
            start(.demo)
        } else if !settings.didShowWelcome {
            showWelcome()
        } else {
            autoStart()
        }
        render()
        if Self.flag("open") { showMainWindow() }
        if Self.flag("welcome") { showWelcome() }
        scheduleUpdateCheck()
    }

    /// One Taptone at a time: two would both drive the motor. The copy just opened wins, so opening a
    /// newer download replaces the one running, and the mover never replaces an app that's in use.
    private func quitOtherCopies() {
        guard let id = Bundle.main.bundleIdentifier else { return }
        let others = NSRunningApplication.runningApplications(withBundleIdentifier: id).filter { $0 != .current }
        guard !others.isEmpty else { return }
        others.forEach { $0.terminate() }
        // Quitting closes the capture first, which can take a second.
        let deadline = Date.now.addingTimeInterval(3)
        while others.contains(where: { !$0.isTerminated }), .now < deadline {
            RunLoop.current.run(mode: .default, before: .now.addingTimeInterval(0.05))
        }
    }

    /// Allowing system audio happens in System Settings; coming back from there, try again.
    func applicationDidBecomeActive(_ notification: Notification) {
        retryAfterAccess()
    }

    private func retryAfterAccess() {
        guard case .failed(_, needsAccess: true) = activity.phase else { return }
        autoStart()
    }

    /// Opening Taptone again, from Finder or Spotlight, shows its window: the way back in when the
    /// menu bar hides its icon.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showMainWindow()
        return false
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard quitTask == nil else { return .terminateLater }
        stop(updateMenu: false)
        quitTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled else { return }
            // HAL can wait on a system consent dialog. Don’t make Quit wait on that indefinitely.
            self?.finishQuit()
        }
        engine.shutdown { [weak self] _ in DispatchQueue.main.async { self?.finishQuit() } }
        return .terminateLater
    }

    func applicationWillTerminate(_ notification: Notification) {
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        DistributedNotificationCenter.default().removeObserver(self)
        hotKey.unregister()
    }

    private func finishQuit() {
        guard let quitTask else { return }
        quitTask.cancel()
        self.quitTask = nil
        NSApp.reply(toApplicationShouldTerminate: true)
    }

    // MARK: Session

    /// Listening that starts by itself: at launch, after wake, after a pause or a call. It holds back
    /// while paused, locked, in a demo or kick test, or during a call.
    private func autoStart() {
        // A timer can fire late, as after sleep; a pause that has run out is over.
        if let until = activity.pausedUntil, until <= .now { endPause() }
        guard quitTask == nil, settings.didShowWelcome, !activity.isPaused, !screenLocked, !suspended, sessionActive,
              !activity.phase.isLive, activity.phase != .preview else { return }
        // The kick test has the motor; listening picks up when it ends.
        if kickTest != nil {
            resumesAfterKickTest = true
            return
        }
        if settings.pausesDuringCalls, surroundings.state.microphoneInUse {
            activity.inCall = true
            return render()
        }
        start(.system)
    }

    private func start(_ source: CaptureEngine.Source) {
        guard quitTask == nil else { return }
        stop(updateMenu: false)
        // The demo leaves a call's pause as it is: listening still resumes when the call ends.
        if source == .system { activity.inCall = false }
        activity.history = ActivityHistory()
        let id = UUID()
        var consumePCM: CaptureEngine.ConsumePCM?
        // The demo is visual only: it never drives the trackpad.
        if source == .system {
            let output = makeOutput { [weak self] in self?.motorFailed(id) }
            activity.device = output.device
            if diagnostics, let device = output.device {
                log.info("Output \(device.name, privacy: .public) reports \(Double(device.latencyNs) / 1e6, format: .fixed(precision: 1), privacy: .public) ms; mode: \(String(describing: output.mode), privacy: .public)")
            }
            guard output.mode != .none else {
                self.output = nil
                // Nothing left to play on because of what was passed over: that's the motor, not a missing trackpad.
                if !unresponsiveTrackpads.isEmpty {
                    unresponsiveTrackpads = []
                    return fail(Self.motorStopped)
                }
                activity.phase = .noTrackpad
                render()
                if !retryingTrackpad { trackpadRetries = 0 }
                return retryTrackpad()
            }
            trackpadRetries = 0
            consumePCM = output.consumePCM
            // The one that should play is listed, but its motor didn't open: it can take a few seconds to
            // answer after it connects. Look again, rather than stay on the fallback for the session.
            if let preferred = activity.nextTrackpad, output.trackpad?.id != preferred.id, !probedTrackpad {
                retryPreferredTrackpad(preferred)
            }
        }
        sessionID = id
        ignoredApps = Set(settings.ignoredApps)
        activity.phase = source == .system ? .starting : .preview
        render()
        engine.start(id: id, source: source, sensitivity: settings.sensitivity, ignoring: ignoredApps,
                     consumePCM: consumePCM) { [weak self] event in
            DispatchQueue.main.async { self?.receive(event, from: id) }
        }
    }

    private func stop(updateMenu: Bool = true) {
        if let sessionID { engine.stop(id: sessionID) }
        sessionID = nil // Invalidate already-enqueued UI events immediately.
        kickTest?.cancel()
        kickTest = nil
        if case .running = activity.kickTest { activity.kickTest = .idle }
        if diagnostics, let output, let reading = output.reading() {
            log.info("\(output.trackpad?.name ?? "Trackpad", privacy: .public): pace \(Double(reading.paceNs) / 1e6, format: .fixed(precision: 1), privacy: .public) ms, \(reading.refusals, privacy: .public) segments refused, \(reading.kicks, privacy: .public) kicks")
        }
        output?.stop()
        output = nil
        liveTimer?.invalidate()
        liveTimer = nil
        liveRate = 0
        trackpadTimer?.invalidate()
        trackpadTimer = nil
        lastAudible = nil
        activity.playingTrackpad = nil
        // The demo's kicks were drawn, never played: they don't stay on as "kicks played".
        if activity.phase == .preview { activity.history = ActivityHistory() }
        activity.update(live: nil)
        activity.hearsOnlySilence = false
        activity.phase = .off
        if updateMenu { render() }
    }

    private func receive(_ event: CaptureEngine.Event, from id: UUID) {
        guard id == sessionID else { return }
        switch event {
        case .failed(let message, let needsAccess):
            fail(message, needsAccess: needsAccess)
        case .interrupted(let reason):
            reconnect(reason)
        case .onlySilence(let silent):
            activity.hearsOnlySilence = silent
            render()
        case .signal(let level, let beat):
            let now = HostClock.nowNs()
            let fresh = beat.flatMap { PulseTiming.isFresh($0, at: now) ? $0 : nil }
            // The demo has no output: its detected kicks go straight to the chart.
            let (kicks, motorLevel) = output?.update(beat: fresh, now: now) ?? (fresh == nil ? 0 : 1, 0)
            activity.history.record(at: now, levelDBFS: level, motorLevel: motorLevel, kicks: kicks)
            // Quiet apps still count as sound: the analyzer normalizes their level.
            if level > Self.audibleDBFS || motorLevel > 0 { lastAudible = now }
            let phase = ActivityModel.Phase.listening(hasSound: lastAudible.map { now - $0 < Self.soundHoldNs } ?? false)
            if activity.phase.isLive, phase != activity.phase {
                activity.phase = phase
                render()
            }
        }
    }

    /// The live state for the icon, and for the header and the window while they're on show.
    private func refreshLive() {
        let reading = output?.reading()
        renderIcon(reading)
        // With the menu and the window closed, only the icon moves. The last refresh, as the timer
        // stops, still goes through, so nothing is left showing a note that has ended.
        guard menuIsOpen || mainWindowShown || liveTimer == nil else { return }
        if let reading { activity.update(live: reading) }
        if menuIsOpen { header.update(activity, settings: settings) }
    }

    /// The live displays tick only while something moves on them: bass on the motor, or the demo.
    /// A dozen times a second steps the icon; an open menu or window gets a smoother thirty. Waiting
    /// for audio, nothing wakes at all.
    private func updateLiveTimer() {
        let moving = activity.phase == .preview
            || activity.phase == .listening(hasSound: true) && activity.usesMotor && !activity.outputMuted
        let rate: Double = !moving ? 0 : menuIsOpen || mainWindowShown ? 30 : 12
        guard rate != liveRate else { return }
        liveRate = rate
        liveTimer?.invalidate()
        liveTimer = nil
        guard rate > 0 else { return refreshLive() }
        let timer = Timer(timeInterval: 1 / rate, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.refreshLive() }
        }
        timer.tolerance = 0.2 / rate
        RunLoop.main.add(timer, forMode: .common) // Keep ticking while the menu is open.
        liveTimer = timer
    }

    /// Starts over after the output changes or the stream drops, unless that keeps happening.
    private func reconnect(_ reason: String) {
        let now = Date.now
        reconnects = reconnects.filter { now.timeIntervalSince($0) < 60 } + [now]
        guard reconnects.count <= 3 else {
            reconnects = []
            return fail("\(reason) Press play when your audio output is ready.")
        }
        if diagnostics { log.info("Reconnecting: \(reason, privacy: .public)") }
        stop(updateMenu: false)
        activity.phase = .starting
        render()
        // Give the new output a moment to settle before tapping it.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            guard let self, self.activity.phase == .starting, self.sessionID == nil else { return }
            self.start(.system)
        }
    }

    /// Looks for the trackpad again after 2, 4, and 6 seconds: after wake, one can take that long to
    /// answer. Later arrivals come from the watcher. The search goes on every half minute only where
    /// there's no watcher, or a trackpad is listed whose motor won't open yet.
    private func retryTrackpad() {
        trackpadRetries += 1
        guard trackpadRetries <= 3 || trackpadWatcher == nil || !activity.trackpads.isEmpty else { return }
        let wait = trackpadRetries <= 3 ? 2 * trackpadRetries : 30
        let timer = Timer(timeInterval: TimeInterval(wait), repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.activity.phase == .noTrackpad else { return }
                self.retryingTrackpad = true
                self.autoStart()
                self.retryingTrackpad = false
            }
        }
        timer.tolerance = TimeInterval(wait) / 10
        RunLoop.main.add(timer, forMode: .common)
        trackpadTimer = timer
    }

    /// A start made because the preferred trackpad just answered a probe doesn't arm another probe.
    private var probedTrackpad = false

    /// After 2, 4 and 6 seconds, tries the preferred trackpad's motor, and starts over on it once it opens.
    private func retryPreferredTrackpad(_ preferred: Trackpad, attempt: Int = 1) {
        guard attempt <= 3 else { return }
        let timer = Timer(timeInterval: TimeInterval(2 * attempt), repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.activity.phase.isLive, let playing = self.output?.trackpad, playing.id != preferred.id else { return }
                guard let motor = TrackpadActuator.open(preferred) else {
                    return self.retryPreferredTrackpad(preferred, attempt: attempt + 1)
                }
                motor.close()
                self.probedTrackpad = true
                self.start(.system)
                self.probedTrackpad = false
            }
        }
        timer.tolerance = 0.2
        RunLoop.main.add(timer, forMode: .common)
        trackpadTimer = timer
    }

    private static let motorStopped = "The trackpad motor stopped responding."

    private func motorFailed(_ id: UUID) {
        guard id == sessionID else { return }
        if diagnostics {
            log.info("The motor of \(self.output?.trackpad?.name ?? "the trackpad", privacy: .public) refused every segment for a second")
        }
        // The trackpad going away, switched off or onto a cable, is a change of trackpad, not a failure.
        // Nor is one that stops answering while another could play: out of range, or its battery flat.
        if let playing = output?.trackpad {
            let listed = TrackpadActuator.trackpads()
            guard listed.contains(where: { $0.id == playing.id }) else { return start(.system) }
            if listed.contains(where: { $0.id != playing.id && !unresponsiveTrackpads.contains($0.id) }) {
                unresponsiveTrackpads.insert(playing.id)
                unresponsiveTimer?.invalidate()
                let timer = Timer(timeInterval: 30, repeats: false) { [weak self] _ in
                    MainActor.assumeIsolated {
                        guard let self, !self.unresponsiveTrackpads.isEmpty else { return }
                        self.unresponsiveTrackpads = []
                        self.trackpadsChanged()
                    }
                }
                timer.tolerance = 3
                RunLoop.main.add(timer, forMode: .common)
                unresponsiveTimer = timer
                return start(.system)
            }
        }
        fail(Self.motorStopped)
    }

    private func fail(_ message: String, needsAccess: Bool = false) {
        stop(updateMenu: false)
        activity.phase = .failed(message, needsAccess: needsAccess)
        render()
    }

    /// The trackpad output for a session or the kick test, on the chosen trackpad or the next one that
    /// can play. `onFailure` runs on the main actor.
    private func makeOutput(onFailure: @escaping @MainActor () -> Void) -> TrackpadOutput {
        let output = TrackpadOutput(settings: settings, surroundings: surroundings.state, trackpads: trackpadOrder()) {
            DispatchQueue.main.async { MainActor.assumeIsolated(onFailure) }
        }
        self.output = output
        activity.usesMotor = output.usesMotor
        activity.playingTrackpad = output.trackpad
        return output
    }

    /// The trackpads to try, the chosen one first. Also brings what the setting lists up to date.
    private func trackpadOrder() -> [Trackpad] {
        let trackpads = TrackpadActuator.trackpads()
        if trackpads != activity.trackpads {
            activity.trackpads = trackpads
            unresponsiveTrackpads = [] // A new list: whatever stopped answering may be back.
            TrackpadOutput.forgetPaces()
        }
        let lidClosed = TrackpadOutput.lidIsClosed
        if lidClosed != activity.lidClosed { activity.lidClosed = lidClosed }
        let order = settings.trackpadChoice.order(among: trackpads, lidClosed: lidClosed)
            .filter { !unresponsiveTrackpads.contains($0.id) }
        if order.first != activity.nextTrackpad { activity.nextTrackpad = order.first }
        return order
    }

    /// A trackpad came or went, the lid moved, or the choice changed: play on the one that's now first.
    /// The chosen trackpad coming back takes over again; the one in use going away hands over to the next.
    private func trackpadsChanged() {
        let order = trackpadOrder()
        let ids = order.map(\.id)
        let changed = ids != lastTrackpadOrder
        lastTrackpadOrder = ids
        switch activity.phase {
        case .noTrackpad, .failed(Self.motorStopped, _):
            // Only for something new: opening the menu to read why it stopped mustn't start it again.
            if changed { autoStart() }
        case .starting, .listening:
            // Only a change to the trackpad that plays, or to the ones that come before it, is a reason
            // to start over: one arriving behind it changes nothing that's felt.
            guard let output, let playing = output.trackpad?.id else { break }
            let ahead = { (ids: [UInt64]) in Array(ids.prefix { $0 != playing }) }
            if !ids.contains(playing) || ahead(ids) != ahead(output.order) { start(.system) }
        default:
            break
        }
        render()
    }

    private func settingsChanged() {
        output?.apply(settings)
        if let sessionID {
            engine.setSensitivity(settings.sensitivity, id: sessionID)
            if Set(settings.ignoredApps) != ignoredApps {
                ignoredApps = Set(settings.ignoredApps)
                engine.ignore(ignoredApps, id: sessionID)
            }
        }
        let turnedOn = settings.pausesDuringCalls && !pausedDuringCalls
        pausedDuringCalls = settings.pausesDuringCalls
        if turnedOn, surroundings.state.microphoneInUse, activity.phase.isLive {
            // Turned on in the middle of a call: this call counts too.
            stop(updateMenu: false)
            activity.inCall = true
        } else if !settings.pausesDuringCalls, activity.inCall {
            activity.inCall = false
            autoStart()
        }
        applyShortcut()
        updateMuted()
        if settings.checksForUpdates != (updateTimer != nil) { scheduleUpdateCheck() }
        if settings.trackpadChoice != trackpadChoice {
            trackpadChoice = settings.trackpadChoice
            unresponsiveTrackpads = [] // Choosing is asking for it to be tried.
            return trackpadsChanged()
        }
        render()
    }

    /// The volume silences the trackpad only while haptics follow it. Otherwise they play at any volume,
    /// muted included. Returns whether that changed.
    @discardableResult
    private func updateMuted(_ state: AudioSurroundings.State? = nil) -> Bool {
        let muted = settings.followsVolume && (state ?? surroundings.state).outputGain == 0
        guard muted != activity.outputMuted else { return false }
        activity.outputMuted = muted
        return true
    }

    /// Volume, mute, and calls.
    private func surroundingsChanged(_ state: AudioSurroundings.State) {
        if diagnostics {
            log.info("Volume \(state.volume ?? -1, privacy: .public), muted \(state.isMuted, privacy: .public), microphone in use \(state.microphoneInUse, privacy: .public)")
        }
        output?.follow(state)
        // A new output usually arrives with its own volume: keep the one on show current while idle.
        if !activity.phase.isLive { activity.device = OutputDevice.current() }
        if updateMuted(state) { render() }
        let callStarted = state.microphoneInUse && !microphoneWasInUse
        let callEnded = !state.microphoneInUse && microphoneWasInUse
        microphoneWasInUse = state.microphoneInUse
        if callStarted, settings.pausesDuringCalls, activity.phase.isLive {
            stop(updateMenu: false)
            activity.inCall = true
            render()
        } else if callEnded, activity.inCall {
            activity.inCall = false
            autoStart()
            render()
        }
    }

    // MARK: Pause

    @objc private func toggleHaptics() {
        if activity.phase == .preview { return stop() }
        if activity.phase.isLive {
            pause(until: .distantFuture)
        } else {
            endPause()
            unresponsiveTrackpads = []
            start(.system)
        }
    }

    @objc private func pauseForAnHour() { pause(until: .now.addingTimeInterval(60 * 60)) }

    private func pause(until date: Date) {
        activity.pausedUntil = date
        settings.pausedUntil = date
        stop()
        schedulePauseEnd()
    }

    private func endPause() {
        pauseTimer?.invalidate()
        pauseTimer = nil
        activity.pausedUntil = nil
        if settings.pausedUntil != nil { settings.pausedUntil = nil }
    }

    private func schedulePauseEnd() {
        pauseTimer?.invalidate()
        pauseTimer = nil
        guard let until = activity.pausedUntil, until != .distantFuture else { return }
        let timer = Timer(fire: until, interval: 0, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.activity.pausedUntil == until else { return }
                self.endPause()
                self.autoStart()
                self.render()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        pauseTimer = timer
    }

    private func applyShortcut() {
        if settings.pauseShortcut {
            activity.shortcutTaken = !hotKey.register()
        } else {
            hotKey.unregister()
            activity.shortcutTaken = false
        }
    }

    // MARK: Kick test

    /// Pauses listening while it runs; listening picks up again afterwards.
    private func toggleKickTest() {
        guard quitTask == nil else { return }
        if case .running = activity.kickTest {
            stop()
            return resumeAfterKickTest()
        }
        resumesAfterKickTest = activity.phase.isLive
        switch activity.phase {
        case .failed, .noTrackpad: failureBeforeKickTest = activity.phase
        default: failureBeforeKickTest = nil
        }
        stop()
        let output = makeOutput { [weak self] in self?.kickTestFailed() }
        guard output.mode != .none else {
            self.output = nil
            activity.kickTest = .noTrackpad
            return resumeAfterKickTest()
        }
        activity.kickTest = .running(sent: 0)
        updatePressWatcher()
        kickTest = Task { [weak self] in
            try? await KickTest.run { number in
                output.kick()
                self?.activity.kickTest = .running(sent: number)
            }
            try? await Task.sleep(for: .milliseconds(300)) // Let the last kick ring out.
            guard !Task.isCancelled, let self else { return }
            self.stop()
            self.activity.kickTest = .finished
            // The motor just worked, so an earlier "no trackpad" or motor failure no longer holds:
            // listen again. A failure to hear audio says nothing about the motor, and stays.
            switch self.failureBeforeKickTest {
            case .noTrackpad, .failed(Self.motorStopped, _):
                self.failureBeforeKickTest = nil
                self.resumesAfterKickTest = true
            default:
                break
            }
            self.resumeAfterKickTest()
        }
    }

    private func resumeAfterKickTest() {
        defer { failureBeforeKickTest = nil }
        if resumesAfterKickTest {
            resumesAfterKickTest = false
            autoStart()
        } else if let failure = failureBeforeKickTest {
            activity.phase = failure
            render()
        }
    }

    private func kickTestFailed() {
        guard case .running = activity.kickTest else { return }
        stop()
        activity.kickTest = .failed
        resumeAfterKickTest()
    }

    // MARK: Updates

    /// Once a day, counted from the last check, so relaunching doesn't check again.
    /// After a failed check (offline, rate limited), not again for an hour, whatever reschedules it.
    private func scheduleUpdateCheck() {
        updateTimer?.invalidate()
        updateTimer = nil
        guard settings.checksForUpdates else { return }
        let due = (settings.lastUpdateCheck ?? .distantPast).addingTimeInterval(UpdateChecker.interval)
        let retry = updateFailedAt?.addingTimeInterval(60 * 60) ?? .distantPast
        let wait = max(15, max(due, retry).timeIntervalSinceNow)
        let timer = Timer(timeInterval: wait, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.checkQuietly() }
        }
        RunLoop.main.add(timer, forMode: .common)
        updateTimer = timer
    }

    /// Asks GitHub, shows a newer version in the menu, and schedules the next check. Nil when a
    /// check is already on its way.
    private func checkForUpdate() async -> UpdateChecker.Outcome? {
        guard !activity.isCheckingForUpdates else { return nil }
        activity.isCheckingForUpdates = true
        let outcome = await UpdateChecker.check()
        activity.isCheckingForUpdates = false
        if case .available(let release) = outcome {
            activity.availableUpdate = release
            render()
        }
        if case .failed = outcome {
            updateFailedAt = .now
        } else {
            updateFailedAt = nil
            settings.lastUpdateCheck = .now
        }
        scheduleUpdateCheck()
        return outcome
    }

    private func checkQuietly() {
        Task { _ = await checkForUpdate() }
    }

    @objc private func checkForUpdates() {
        if let release = activity.availableUpdate { return UpdateChecker.present(release) }
        Task {
            switch await checkForUpdate() {
            case .available(let release)?: UpdateChecker.present(release)
            case .upToDate?: UpdateChecker.presentUpToDate()
            case .failed?: UpdateChecker.presentFailure()
            case nil: break
            }
        }
    }

    // MARK: Sleep and lock

    private func observeSleepAndLock() {
        let workspace = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.willSleepNotification, NSWorkspace.screensDidSleepNotification] {
            workspace.addObserver(self, selector: #selector(suspend), name: name, object: nil)
        }
        for name in [NSWorkspace.didWakeNotification, NSWorkspace.screensDidWakeNotification] {
            workspace.addObserver(self, selector: #selector(resume), name: name, object: nil)
        }
        workspace.addObserver(self, selector: #selector(sessionDidResignActive),
                              name: NSWorkspace.sessionDidResignActiveNotification, object: nil)
        workspace.addObserver(self, selector: #selector(sessionDidBecomeActive),
                              name: NSWorkspace.sessionDidBecomeActiveNotification, object: nil)
        // Delivered at once: by default these wait until Taptone is the active app, which it rarely is.
        let screen = DistributedNotificationCenter.default()
        screen.addObserver(self, selector: #selector(screenDidLock), name: .init("com.apple.screenIsLocked"),
                           object: nil, suspensionBehavior: .deliverImmediately)
        screen.addObserver(self, selector: #selector(screenDidUnlock), name: .init("com.apple.screenIsUnlocked"),
                           object: nil, suspensionBehavior: .deliverImmediately)
        NotificationCenter.default.addObserver(self, selector: #selector(screensChanged),
                                               name: NSApplication.didChangeScreenParametersNotification, object: nil)
    }

    /// Closing or opening the lid changes which trackpad is under the hand.
    @objc private func screensChanged() { trackpadsChanged() }

    @objc private func suspend() {
        suspensions += 1
        suspended = true
        stop()
    }

    /// After wake or unlock. Audio devices take a moment to come back, so wait a little, and don't
    /// start if the screen is still locked or something suspended Taptone again meanwhile.
    @objc private func resume() {
        let suspensionsAtWake = suspensions
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
            guard let self, suspensionsAtWake == self.suspensions else { return }
            self.suspended = false
            self.unresponsiveTrackpads = []
            TrackpadOutput.forgetPaces()
            // Timers count only time awake, so one set before sleep would fire late: set them again.
            self.schedulePauseEnd()
            self.scheduleUpdateCheck()
            guard !self.welcomeStartsListening else { return }
            self.autoStart()
            self.render()
        }
    }

    @objc private func screenDidLock() {
        screenLocked = true
        suspend()
    }

    @objc private func screenDidUnlock() {
        screenLocked = false
        resume()
    }

    /// Another user's session came to the front: their trackpad isn't Taptone's to drive.
    @objc private func sessionDidResignActive() {
        sessionActive = false
        suspend()
    }

    @objc private func sessionDidBecomeActive() {
        sessionActive = true
        resume()
    }

    // MARK: Menu

    private func installStatusMenu() {
        let headerItem = NSMenuItem()
        headerItem.view = header
        let menu = NSMenu()
        menu.autoenablesItems = false
        menu.delegate = self
        menu.addItem(headerItem)
        menu.addItem(updateItem)
        menu.addItem(accessItem)
        menu.addItem(.separator())
        menu.addItem(item("Open Taptone", #selector(showMainWindow), key: "o"))
        menu.addItem(pauseItem)
        menu.addItem(trackpadItem)
        menu.addItem(submenu("Diagnostics", [previewItem, item("Welcome…", #selector(showWelcome)), clickRoomItem]))
        menu.addItem(.separator())
        menu.addItem(item("About Taptone", #selector(showAbout)))
        menu.addItem(item("Quit Taptone", #selector(quit), key: "q"))
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        statusItem.menu = menu
    }

    /// The app menu, so ⌘W, ⌘M, ⌘Q, and ⌘, work while one of Taptone's windows is in front.
    private func installMainMenu() {
        let app = NSMenu()
        app.addItem(item("About Taptone", #selector(showAbout)))
        app.addItem(item("Check for Updates…", #selector(checkForUpdates)))
        app.addItem(.separator())
        app.addItem(item("Settings…", #selector(showMainWindow), key: ","))
        app.addItem(.separator())
        app.addItem(NSMenuItem(title: "Hide Taptone", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h"))
        app.addItem(item("Quit Taptone", #selector(quit), key: "q"))
        // Cut, copy and paste in text fields, such as the Add App… panel's search.
        let edit = NSMenu(title: "Edit")
        edit.addItem(NSMenuItem(title: "Undo", action: Selector(("undo:")), keyEquivalent: "z"))
        let redo = NSMenuItem(title: "Redo", action: Selector(("redo:")), keyEquivalent: "z")
        redo.keyEquivalentModifierMask = [.command, .shift]
        edit.addItem(redo)
        edit.addItem(.separator())
        edit.addItem(NSMenuItem(title: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x"))
        edit.addItem(NSMenuItem(title: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c"))
        edit.addItem(NSMenuItem(title: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v"))
        edit.addItem(NSMenuItem(title: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a"))
        let window = NSMenu(title: "Window")
        window.addItem(NSMenuItem(title: "Close", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w"))
        window.addItem(NSMenuItem(title: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m"))
        let main = NSMenu()
        for (title, submenu) in [("Taptone", app), ("Edit", edit), ("Window", window)] {
            let top = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            top.submenu = submenu
            main.addItem(top)
        }
        NSApp.mainMenu = main
        NSApp.windowsMenu = window
    }

    func menuWillOpen(_ menu: NSMenu) {
        guard menu === statusItem.menu else { return }
        menuIsOpen = true
        if !activity.phase.isLive { activity.device = OutputDevice.current() }
        trackpadsChanged()
        retryAfterAccess()
        render()
    }

    func menuDidClose(_ menu: NSMenu) {
        guard menu === statusItem.menu else { return }
        menuIsOpen = false
        updateLiveTimer()
    }

    private func render() {
        updateLiveTimer()
        updatePressWatcher()
        clickRoomItem.state = settings.makesRoomForClicks ? .on : .off
        var status = "Taptone · \(activity.summary)"
        statusItem.button?.setAccessibilityLabel(status)
        // The menu only has room for "Stopped listening"; the tooltip says why.
        if case .failed(let problem, _) = activity.phase { status += "\n\(problem)" }
        statusItem.button?.toolTip = status
        renderIcon()
        updateItem.isHidden = activity.availableUpdate == nil
        updateItem.title = activity.availableUpdate.map { "Update Available: \($0.version)…" } ?? "Update Available…"
        accessItem.isHidden = !activity.needsAudioAccess
        pauseItem.isHidden = activity.phase == .preview
        pauseItem.title = activity.phase.isLive ? "Pause for 1 Hour" : activity.isPaused ? "Resume" : "Start Listening"
        pauseItem.action = activity.phase.isLive ? #selector(pauseForAnHour) : #selector(toggleHaptics)
        renderTrackpadMenu()
        previewItem.title = activity.phase == .preview ? "Stop Demo" : "Preview Demo"
        previewItem.isEnabled = !activity.phase.isLive
        header.update(activity, settings: settings)
    }

    /// The Trackpad submenu: Automatic, the built-in one, and each external one, with a checkmark on the
    /// choice. Hidden where there's nothing to choose.
    private func renderTrackpadMenu() {
        trackpadItem.isHidden = !activity.offersTrackpadChoice(settings.trackpadChoice)
        guard !trackpadItem.isHidden, let menu = trackpadItem.submenu else { return }
        let options = TrackpadChoice.options(saved: settings.trackpadChoice, among: activity.trackpads)
        // Rebuilt only when the rows change: this runs while the menu is open, and new items would drop
        // the highlight under the pointer.
        if options != trackpadOptions || menu.items.count != options.count {
            trackpadOptions = options
            menu.removeAllItems()
            for (index, option) in options.enumerated() {
                let row = item(option.isAway ? "\(option.title) (not connected)" : option.title, #selector(chooseTrackpad))
                row.tag = index
                menu.addItem(row)
            }
        }
        for (row, option) in zip(menu.items, options) {
            row.state = option.choice == settings.trackpadChoice ? .on : .off
        }
    }

    @objc private func toggleClickRoom() { settings.makesRoomForClicks.toggle() }

    /// Presses are watched while the motor has something to play, bass or the kick test: the trackpad's
    /// click takes the motor then, which the player must not take for a failure. With the experiment in
    /// the Diagnostics menu on, the bass also steps aside for it. The kick test's kicks never do.
    private func updatePressWatcher() {
        var testing = false
        if case .running = activity.kickTest { testing = true }
        let playing = activity.phase == .listening(hasSound: true) && !activity.outputMuted
        let wanted = (playing || testing) && output?.usesMotor == true
        if wanted, pressWatcher == nil {
            pressWatcher = PressWatcher { [weak self] press in
                guard let self, let output = self.output else { return }
                // Without `--diagnostics` the switch isn't in the menu, so it doesn't apply there.
                let makingRoom = self.activity.phase.isLive && self.diagnostics && self.settings.makesRoomForClicks
                if self.diagnostics, let reading = output.reading() {
                    self.log.info("Press \(String(describing: press), privacy: .public): motor at \(reading.level, format: .fixed(precision: 2), privacy: .public), pace \(Double(reading.paceNs) / 1e6, format: .fixed(precision: 1), privacy: .public) ms, \(reading.refusals, privacy: .public) segments refused so far, room \(makingRoom, privacy: .public)")
                }
                output.note(press, makingRoom: makingRoom)
            }
            // A button already down, as in a drag that began in silence, would otherwise go unseen.
            if NSEvent.pressedMouseButtons != 0 { output?.note(.down, makingRoom: false) }
        } else if !wanted, let watcher = pressWatcher {
            watcher.stop()
            pressWatcher = nil
            output?.forgetPress()
        }
    }

    @objc private func chooseTrackpad(_ sender: NSMenuItem) {
        guard trackpadOptions.indices.contains(sender.tag) else { return }
        settings.trackpadChoice = trackpadOptions[sender.tag].choice
    }

    /// `reading` is the motor's state when the caller already has it.
    private func renderIcon(_ reading: HapticPlayer.Reading? = nil) {
        let state: TouchIcon.State = switch activity.phase {
        case .off: activity.isPaused ? .paused : .off
        case .starting: .connecting
        case .listening(false): .waiting
        case .listening(true) where activity.outputMuted: .waiting
        case .listening(true) where !activity.usesMotor: .taps
        case .listening(true):
            NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
                ? .listening(step: 1) : .listening(step: min(3, Int(((reading ?? output?.reading())?.body ?? 0) * 4)))
        case .preview: .demo
        case .failed, .noTrackpad: .failed
        }
        let image = TouchIcon.image(state)
        if statusItem.button?.image !== image { statusItem.button?.image = image }
    }

    @objc private func togglePreview() {
        guard !activity.phase.isLive else { return }
        if activity.phase == .preview { stop() } else { start(.demo) }
    }

    @objc private func quit() { NSApp.terminate(nil) }

    // MARK: Windows

    @objc private func showMainWindow() {
        if !activity.phase.isLive { activity.device = OutputDevice.current() }
        trackpadsChanged()
        present(mainWindow)
        mainWindowShown = true
        updateLiveTimer()
    }

    /// Covered, minimized, hidden or closed, the window shows nothing, so nothing is drawn for it.
    func windowDidChangeOcclusionState(_ notification: Notification) {
        guard let window = notification.object as? NSWindow, window !== welcomeWindow else { return }
        mainWindowShown = window.occlusionState.contains(.visible)
        updateLiveTimer()
    }

    @objc private func showWelcome() {
        welcomeStartsListening = !settings.didShowWelcome
        let view = WelcomeView(activity: activity, firstRun: welcomeStartsListening, actions: .init(
            toggleKickTest: { [weak self] in self?.toggleKickTest() },
            openTrackpadSettings: { NSWorkspace.shared.open(Self.trackpadSettings) },
            start: { [weak self] in self?.welcomeWindow?.close() }
        ))
        if let welcomeWindow {
            welcomeWindow.contentViewController = hosting(view)
        } else {
            let window = window("Welcome to Taptone", view, showsTitle: false)
            window.delegate = self
            welcomeWindow = window
        }
        present(welcomeWindow!)
    }

    @objc private func showAbout() {
        NSApp.activate()
        NSApp.orderFrontStandardAboutPanel(nil)
    }

    func windowWillClose(_ notification: Notification) {
        // Back to a menu bar app, without a Dock icon, once its last window closes. A minimized
        // window still counts: it's in the Dock.
        DispatchQueue.main.async { [weak self] in
            guard !NSApp.windows.contains(where: { ($0.isVisible || $0.isMiniaturized) && $0.delegate === self }) else { return }
            NSApp.setActivationPolicy(.accessory)
        }
        guard notification.object as? NSWindow === welcomeWindow else {
            mainWindowShown = false
            return updateLiveTimer()
        }
        // Seen once it's closed, so quitting during the first welcome shows it again next time.
        if !settings.didShowWelcome { settings.didShowWelcome = true }
        // The welcome's kick test ends with it; one run from the main window carries on.
        let mainWindowOpen = NSApp.windows.contains { $0.delegate === self && $0 !== welcomeWindow && $0.isVisible }
        if case .running = activity.kickTest, !mainWindowOpen {
            stop()
            resumeAfterKickTest()
        }
        guard welcomeStartsListening else { return }
        welcomeStartsListening = false
        // A pause set while the first welcome was open still holds.
        autoStart()
    }

    @objc private func openPrivacySettings() { NSWorkspace.shared.open(Self.privacySettings) }

    private func explainAudioAccess() {
        NSAlert.inform("Why Taptone needs system audio", "While it’s open and not paused, Taptone listens to audio already playing on your Mac to find the bass and kicks. Your audio keeps playing normally. No microphone or screen images are used, and audio is never saved or uploaded.")
    }

    // MARK: Building blocks

    /// A developer aid, as `--demo` or `TAPTONE_DEMO=1`.
    private static func flag(_ name: String) -> Bool {
        CommandLine.arguments.contains("--\(name)") || ProcessInfo.processInfo.environment["TAPTONE_\(name.uppercased())"] == "1"
    }

    /// Shows a window, with a Dock icon while it's open so ⌘Tab can find it.
    private func present(_ window: NSWindow) {
        // Let the status menu finish closing before handing focus to the window.
        DispatchQueue.main.async {
            NSApp.setActivationPolicy(.regular)
            if window.isMiniaturized { window.deminiaturize(nil) }
            NSApp.activate()
            window.makeKeyAndOrderFront(nil)
        }
    }

    private func hosting<Content: View>(_ view: Content) -> NSHostingController<Content> {
        let host = NSHostingController(rootView: view)
        host.sizingOptions = .preferredContentSize
        return host
    }

    /// `resizesVertically`: the view scrolls, so the window can be shorter than its content, as it
    /// has to be on a small display, and it remembers where it was left.
    private func window<Content: View>(_ title: String, _ view: Content, showsTitle: Bool,
                                       resizesVertically: Bool = false) -> NSWindow {
        let host = hosting(view)
        if resizesVertically { host.sizingOptions = [.minSize, .maxSize] }
        let window = NSWindow(contentViewController: host)
        window.title = title
        window.styleMask = [.titled, .closable, .miniaturizable, .fullSizeContentView]
        window.isReleasedWhenClosed = false
        if !showsTitle {
            window.titleVisibility = .hidden
            window.titlebarAppearsTransparent = true
            window.styleMask.remove(.miniaturizable)
        }
        if resizesVertically {
            window.styleMask.insert(.resizable)
            let room = (window.screen ?? NSScreen.main)?.visibleFrame.height ?? MainView.idealHeight
            window.setContentSize(NSSize(width: MainView.width, height: min(MainView.idealHeight, room)))
        }
        window.center()
        if resizesVertically { window.setFrameAutosaveName(title) }
        return window
    }

    private func item(_ title: String, _ selector: Selector, key: String = "") -> NSMenuItem {
        let row = NSMenuItem(title: title, action: selector, keyEquivalent: key)
        row.target = self
        return row
    }

    private func submenu(_ title: String, _ rows: [NSMenuItem]) -> NSMenuItem {
        let parent = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        let menu = NSMenu()
        menu.autoenablesItems = false
        rows.forEach(menu.addItem)
        parent.submenu = menu
        return parent
    }
}
