import Foundation
import os
import TaptoneCore

/// Where rendered segments go. Called only from the player's thread, which also closes it.
public protocol HapticOutput: AnyObject {
    func play(_ segment: HapticSegment) -> Bool
    @discardableResult func close() -> Bool
}

/// Plays cues on its own timing thread, each when the audio it describes reaches the listener.
/// Starts on creation; feed it from any thread and call `stop` once.
public final class HapticPlayer: @unchecked Sendable {
    /// What the motor is doing, for display.
    public struct Reading: Sendable, Equatable {
        public var kicks = 0
        /// Host time of the last kick played.
        public var lastKickNs: UInt64?
        /// Command level of the segment playing now; zero while idle.
        public var level: Float = 0
        /// Highest command level since the last `takeReading()`.
        public var peakLevel: Float = 0
        /// Sustained bass intensity being followed (0...1), without kicks.
        public var body = 0.0
        public var carrierHz = HapticSynth.restingHz
        /// The bass note being followed, while there is one.
        public var pitchHz: Double?
        /// Segments the driver has refused, in all.
        public var refusals = 0
        /// The least time between segments this motor has shown it needs; zero while it takes them as
        /// fast as they end.
        public var paceNs: UInt64 = 0
        /// The motor refused everything for too long, and the player gave up.
        public var failed = false

        public init() {}
    }

    public typealias Clock = @Sendable () -> UInt64
    public typealias Sleep = @Sendable (_ untilNs: UInt64) -> Void

    private struct Shared {
        var timeline = HapticTimeline()
        var intensity: HapticIntensity
        var latencyNs: UInt64
        var manualKick: Double?
        /// Until then, nothing is sent: a press has the motor to itself.
        var quietUntilNs: UInt64 = 0
        /// When the button went down, while it's held, and when the last press, release or Force Click
        /// step was seen: the trackpad's click has the motor at those moments.
        var pressedAtNs: UInt64?
        var lastPressNs: UInt64?
        /// Silence still to spend, and when that was last worked out (zero: never).
        var quietBudgetNs = HapticPlayer.maximumQuietNs
        var budgetAsOfNs: UInt64 = 0
        var reading = Reading()
        var stopping = false
        /// The thread is waiting for work, so the next cue, kick, or stop should wake it.
        var waiting = false

        /// Clears `waiting`, returning whether the thread needs a signal.
        mutating func wakeIfWaiting() -> Bool {
            defer { waiting = false }
            return waiting
        }
    }

    /// A motor that has refused every segment for this long has stopped: fail closed. A few refusals
    /// prove nothing, because the trackpad's own click takes the motor and the driver turns Taptone away
    /// meanwhile.
    static let failureAfterNs: UInt64 = 1_000_000_000
    /// Each refusal no press explains stretches the pace by this much, from the length of the segment
    /// refused: a Magic Trackpad takes one about every 22 ms, the built-in one as fast as they come.
    static let paceStretch = 1.125
    /// Slower than this, stretching the pace further wouldn't help.
    static let slowestPaceNs: UInt64 = 60_000_000
    /// A pace that's too fast shows as segments taken and refused by turns, a moment apart. One refusal
    /// with none this soon before it is a stray; refusals with nothing taken between them are a click, a
    /// held press, or a motor that has stopped. Stretching for either would slow a session for nothing.
    static let paceEvidenceNs: UInt64 = 2_000_000_000
    /// Between two refused attempts, no more than this counts toward `failureAfterNs`: two refusals with
    /// a long silence between them aren't a motor refusing all that while.
    static let longestRefusedGapNs: UInt64 = 250_000_000
    /// Refusals this soon after a press, release or Force Click step, or while the button is held (for
    /// no longer than `longestPressNs`, in case its release is never seen), are the click's doing.
    static let pressGraceNs: UInt64 = 500_000_000
    static let longestPressNs: UInt64 = 30_000_000_000
    /// Silence is spent from a budget this deep, refilled as the bass plays: a press and its release each
    /// get their room, and however fast presses come, clicking thins the bass without muting it.
    public static let maximumQuietNs: UInt64 = 150_000_000
    /// While the motor rests between cues, how often to look for the next one: up to 10 ms late on a
    /// kick, well inside the timeline's lateness allowance.
    static let restingPollNs: UInt64 = 10_000_000
    /// With no cues at all (nothing playing), the thread waits to be woken instead of polling; this is
    /// only a backstop.
    static let idleWait = DispatchTimeInterval.seconds(1)

    private let shared: OSAllocatedUnfairLock<Shared>
    private let output: HapticOutput
    private let clock: Clock
    private let sleep: Sleep
    private let onFailure: @Sendable () -> Void
    private let initialPaceNs: UInt64
    private let learnsPace: Bool
    private let finished = DispatchSemaphore(value: 0)
    private let wake = DispatchSemaphore(value: 0)

    /// `latencyNs` is how long after its capture timestamp the audio is heard. `paceNs` is the pace this
    /// motor was found to need before, if it has played already. `learnsPace` is for motors that may take
    /// segments slowly, as an external trackpad's does; the built-in one takes them as fast as they come,
    /// so nothing it refuses is a reason to slow down.
    public init(output: HapticOutput, latencyNs: UInt64, intensity: HapticIntensity, paceNs: UInt64 = 0,
                learnsPace: Bool = true,
                clock: @escaping Clock = HostClock.nowNs, sleep: @escaping Sleep = HostClock.sleep(untilNs:),
                onFailure: @escaping @Sendable () -> Void) {
        initialPaceNs = min(paceNs, Self.slowestPaceNs)
        self.learnsPace = learnsPace
        self.output = output
        self.clock = clock
        self.sleep = sleep
        self.onFailure = onFailure
        var state = Shared(intensity: intensity, latencyNs: latencyNs)
        state.reading.paceNs = initialPaceNs // There to read even if it's stopped before its thread runs.
        shared = OSAllocatedUnfairLock(initialState: state)
        let thread = Thread { [self] in run() }
        thread.name = "com.theiskaa.taptone.haptics"
        thread.qualityOfService = .userInteractive
        thread.start()
    }

    public func append(_ cue: HapticCue) {
        // A cue the timeline leaves out, as silence after silence, isn't worth waking the thread for.
        if shared.withLock({ state in state.timeline.append(cue) && state.wakeIfWaiting() }) { wake.signal() }
    }

    public func setIntensity(_ intensity: HapticIntensity) { shared.withLock { $0.intensity = intensity } }

    public func setLatency(_ latencyNs: UInt64) { shared.withLock { $0.latencyNs = latencyNs } }

    /// Play a kick now, independent of audio.
    public func kick(strength: Double = 1) {
        let wakes = shared.withLock { state in
            state.manualKick = max(state.manualKick ?? 0, strength)
            return state.wakeIfWaiting()
        }
        if wakes { wake.signal() }
    }

    /// The button went down (true), came up (false), or crossed a Force Click step (nil). The driver
    /// refusing segments around these moments is the trackpad's click at work, not a failure.
    public func notePress(down: Bool?) {
        let now = clock()
        shared.withLock { state in
            state.lastPressNs = now
            if let down { state.pressedAtNs = down ? now : nil }
        }
    }

    /// Sends nothing for `duration`, starting when the segment now playing ends (a segment already sent
    /// can't be recalled). A kick that falls due meanwhile is let go, not played late.
    public func makeRoom(forNs duration: UInt64) {
        let now = clock()
        shared.withLock { state in
            // Refill by the time played since the budget was last worked out.
            let playingSince = max(state.quietUntilNs, state.budgetAsOfNs)
            if state.budgetAsOfNs != 0, now > playingSince {
                state.quietBudgetNs = min(Self.maximumQuietNs, state.quietBudgetNs &+ (now - playingSince))
            }
            state.budgetAsOfNs = now
            let quietUntil = max(state.quietUntilNs, now)
            guard now &+ duration > quietUntil else { return }
            let more = min(now &+ duration - quietUntil, state.quietBudgetNs)
            state.quietBudgetNs -= more
            state.quietUntilNs = quietUntil &+ more
        }
    }

    public func reading() -> Reading { shared.withLock { $0.reading } }

    /// The current reading, then restart its peak.
    public func takeReading() -> Reading {
        shared.withLock { state in
            defer { state.reading.peakLevel = 0 }
            return state.reading
        }
    }

    /// Ends the thread, which then closes the output. Returns false if a driver call outlived `timeout`.
    @discardableResult
    public func stop(timeout: DispatchTimeInterval = .milliseconds(250)) -> Bool {
        let (first, wakes) = shared.withLock { state in
            defer { state.stopping = true }
            return (!state.stopping, state.wakeIfWaiting())
        }
        if wakes { wake.signal() }
        return !first || finished.wait(timeout: .now() + timeout) == .success
    }

    private func run() {
        defer {
            output.close()
            finished.signal()
        }
        var synth = HapticSynth(intensity: shared.withLock { $0.intensity })
        /// How long the driver has gone on refusing, with nothing accepted and no press to explain it, and
        /// when it last did.
        var refusedForNs: UInt64 = 0
        var lastUnexplainedNs: UInt64?
        /// The least time to leave between segments, learned from refusals, and when the last one was taken.
        var paceNs = initialPaceNs
        var lastTakenNs: UInt64?
        var lastRefusedNs: UInt64?
        var tookOneSinceRefusal = false
        var next = clock()
        while true {
            let now = clock()
            let step = shared.withLock { state -> (cue: HapticCue?, onset: Double?, intensity: HapticIntensity, quietUntil: UInt64)? in
                guard !state.stopping else { return nil }
                let taken = state.timeline.take(at: now > state.latencyNs ? now - state.latencyNs : 0)
                // A kick asked for by hand waits out the silence; one from the music, due in it, is let go.
                let manual = now < state.quietUntilNs ? nil : state.manualKick
                if now >= state.quietUntilNs { state.manualKick = nil }
                return (taken.cue, [taken.onset, manual].compactMap { $0 }.max(), state.intensity, state.quietUntilNs)
            }
            guard let step else { return }
            synth.intensity = step.intensity
            synth.segmentSeconds = max(HapticSynth.segmentSeconds, Double(paceNs) / 1_000_000_000)
            if now < step.quietUntil {
                synth.rest(at: now)
                shared.withLock { state in
                    state.reading.level = 0
                    state.reading.body = step.cue?.body ?? 0
                }
                next = min(step.quietUntil, now &+ Self.restingPollNs)
                sleep(next)
                continue
            }
            // After a scheduling hiccup, restart from now instead of bunching segments to catch up.
            if now > next &+ 5_000_000 { next = now }
            let segment = synth.next(at: now, cue: step.cue, onset: step.onset)
            let played = segment.map(output.play) ?? true
            let carrierHz = synth.carrierHz
            let excused = shared.withLock { state -> Bool in
                if !played { state.reading.refusals += 1 }
                // A press noted while this pass was under way has a time after `now`: it counts.
                let held = state.pressedAtNs.map { $0 > now || now - $0 < Self.longestPressNs } ?? false
                let justPressed = state.lastPressNs.map { $0 > now || now - $0 < Self.pressGraceNs } ?? false
                state.reading.level = played ? segment?.level ?? 0 : 0
                state.reading.peakLevel = max(state.reading.peakLevel, state.reading.level)
                state.reading.body = step.cue?.body ?? 0
                state.reading.carrierHz = carrierHz
                // Hold the last note through a pitchless moment (a kick); clear it when the bass stops.
                state.reading.pitchHz = (step.cue?.body ?? 0) > 0 ? step.cue?.pitchHz ?? state.reading.pitchHz : nil
                if played, segment?.isKick == true, step.onset != nil {
                    state.reading.kicks += 1
                    state.reading.lastKickNs = now
                }
                return held || justPressed
            }
            guard let segment else {
                // Nothing playing at all: wait to be woken rather than wake 100 times a second for hours.
                let idle = shared.withLock { state in
                    let heard = now > state.latencyNs ? now - state.latencyNs : 0
                    state.waiting = !state.stopping && state.manualKick == nil && state.timeline.isSpent(at: heard)
                    return state.waiting
                }
                if idle {
                    _ = wake.wait(timeout: .now() + Self.idleWait)
                    shared.withLock { $0.waiting = false }
                    next = clock()
                } else {
                    next = now &+ Self.restingPollNs
                    sleep(next)
                }
                continue
            }
            if played {
                refusedForNs = 0
                lastUnexplainedNs = nil
                lastTakenNs = now
                tookOneSinceRefusal = true
                // The next one when this one ends, and no sooner than the motor takes them.
                next = max(next, now) &+ max(segment.durationNs, paceNs)
            } else {
                if excused {
                    refusedForNs = 0
                    lastUnexplainedNs = nil
                } else {
                    if let last = lastUnexplainedNs { refusedForNs += min(now &- last, Self.longestRefusedGapNs) }
                    lastUnexplainedNs = now
                    guard refusedForNs < Self.failureAfterNs else {
                        shared.withLock { state in
                            state.stopping = true
                            state.reading.failed = true
                        }
                        onFailure()
                        return
                    }
                }
                // Turned away for coming too soon, again within a moment, with a segment taken in between:
                // this motor takes segments more slowly. Stretch the pace, and come back when it allows.
                if !excused, learnsPace {
                    let again = tookOneSinceRefusal && (lastRefusedNs.map { now &- $0 < Self.paceEvidenceNs } ?? false)
                    lastRefusedNs = now
                    tookOneSinceRefusal = false
                    if again, paceNs < Self.slowestPaceNs {
                        let stretched = Double(paceNs > 0 ? paceNs : segment.durationNs) * Self.paceStretch
                        paceNs = min(Self.slowestPaceNs, UInt64(stretched))
                        shared.withLock { [paceNs] in $0.reading.paceNs = paceNs }
                    }
                }
                // Not at once, either: a few milliseconds on, or at the resting pace once it has taken
                // nothing for a while. A motor that's busy or gone isn't to be knocked at without pause.
                let quiet = lastTakenNs.map { now &- $0 > 100_000_000 } ?? true
                let wait = quiet ? Self.restingPollNs : max(5_000_000, paceNs / 2)
                next = max((lastTakenNs ?? now) &+ paceNs, now &+ wait)
            }
            sleep(next)
        }
    }
}
