import AppKit
import CoreGraphics
import os
import TaptoneAudio
import TaptoneCore
import TaptoneHaptics

/// What the trackpad does for one session: the motor voice when the actuator opens, otherwise a fixed
/// AppKit tap on each kick, or nothing when there's no Force Touch trackpad. Create one per session
/// and stop it once.
@MainActor
final class TrackpadOutput {
    enum Mode { case motor, taps, none }

    let device: OutputDevice?
    let mode: Mode
    /// The trackpad whose motor opened, and the ones it was to try, in order: when that order changes,
    /// another trackpad should be playing.
    let trackpad: Trackpad?
    let order: [UInt64]
    private let voice: MotorVoice?
    private var taps = TapRateLimiter()
    /// The volume silences the trackpad only while haptics follow it: muted, or turned all the way down.
    private var followsVolume = false
    private var outputGain: Float = 1
    /// The player's kick count at the last `update`.
    private var reportedKicks = 0
    /// The pace each trackpad's motor was found to take, by device ID, so only its first session spends
    /// a moment finding it.
    private static var paces: [UInt64: UInt64] = [:]

    /// The trackpads changed, or the Mac woke: what was learned may be about another device now.
    static func forgetPaces() { paces = [:] }

    /// `trackpads`: the ones to try, the chosen one first. The first whose motor opens plays.
    init(settings: Settings, surroundings: AudioSurroundings.State, trackpads: [Trackpad],
         onFailure: @escaping @Sendable () -> Void) {
        device = OutputDevice.current()
        order = trackpads.map(\.id)
        voice = MotorVoice(intensity: settings.intensity, trackpads: trackpads, paces: Self.paces, onFailure: onFailure)
        trackpad = voice?.trackpad
        // The motor's symbols loaded but no actuator opened: there's no Force Touch trackpad. Without the
        // symbols, as on a future macOS that drops them, AppKit taps still reach one.
        mode = voice != nil ? .motor : TrackpadActuator.isSupported ? .none : .taps
        apply(settings)
        follow(surroundings)
    }

    var usesMotor: Bool { mode == .motor }

    /// The motor analyzes PCM itself; AppKit taps only need beat events.
    var consumePCM: CaptureEngine.ConsumePCM? {
        guard let voice else { return nil }
        return { voice.consume($0) }
    }

    func apply(_ settings: Settings) {
        followsVolume = settings.followsVolume
        guard let voice else { return }
        voice.player.setIntensity(settings.intensity)
        voice.configure(sensitivity: settings.sensitivity, followsVolume: settings.followsVolume)
        let delay = Int64(device?.latencyNs ?? 0) + Int64(settings.syncOffsetMs(for: device)) * 1_000_000
        voice.player.setLatency(UInt64(max(0, delay)))
    }

    /// With Follow volume, the volume scales what the motor hears, down to nothing when muted.
    func follow(_ surroundings: AudioSurroundings.State) {
        outputGain = surroundings.outputGain
        voice?.setOutput(gain: surroundings.outputGain)
    }

    /// The motor's live state, for display. Nil for AppKit taps.
    func reading() -> HapticPlayer.Reading? { voice?.player.reading() }

    /// Call on each capture update: kicks played since the last call, and the motor's peak level.
    func update(beat: UInt64?, now: UInt64) -> (kicks: Int, motorLevel: Float) {
        guard let voice else {
            guard mode == .taps, !(followsVolume && outputGain == 0), let beat, taps.accept(beat: beat, now: now) else { return (0, 0) }
            Self.tap()
            return (1, 0)
        }
        let reading = voice.player.takeReading()
        defer { reportedKicks = reading.kicks }
        return (reading.kicks - reportedKicks, reading.peakLevel)
    }

    /// How long the bass steps aside for a click: about the length of the click and its echo in the finger.
    static let clickRoomNs: UInt64 = 60_000_000

    /// A press, a release, or a Force Click step was seen. The motor is the trackpad's own for the click:
    /// the driver refusing segments just then is no failure, and with `makingRoom` the bass steps aside.
    func note(_ press: PressWatcher.Press, makingRoom: Bool) {
        guard let player = voice?.player else { return }
        player.notePress(down: press == .down ? true : press == .up ? false : nil)
        if makingRoom { player.makeRoom(forNs: Self.clickRoomNs) }
    }

    /// Presses are no longer watched, so a button held now won't be seen coming up.
    func forgetPress() { voice?.player.notePress(down: false) }

    /// One kick now, without audio.
    func kick() {
        if let voice { voice.player.kick() } else if mode == .taps { Self.tap() }
    }

    func stop() {
        guard let voice else { return }
        // A session that ended with the motor refusing everything says nothing about its pace.
        let reading = voice.player.reading()
        if !reading.failed { Self.paces[voice.trackpad.id] = reading.paceNs }
        voice.player.stop()
    }

    private static func tap() {
        NSHapticFeedbackManager.defaultPerformer.perform(.generic, performanceTime: .now)
    }

    /// No built-in display is on: a closed MacBook, where an external trackpad is the one in use.
    static var lidIsClosed: Bool {
        var count: UInt32 = 0
        guard CGGetActiveDisplayList(0, nil, &count) == .success, count > 0 else { return false }
        var displays = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard CGGetActiveDisplayList(count, &displays, &count) == .success else { return false }
        return !displays.prefix(Int(count)).contains { CGDisplayIsBuiltin($0) != 0 }
    }
}

/// Analysis on the capture worker, playback on the player's thread.
private final class MotorVoice: Sendable {
    let player: HapticPlayer
    let trackpad: Trackpad
    private struct Tuning {
        var sensitivity = BeatDetector.Sensitivity.normal
        var followsVolume = false
        /// What the output volume leaves of the signal; 0 while muted.
        var outputGain: Float = 1
    }
    /// Set from the main thread, read once per packet; the analysis itself runs outside the lock.
    private let tuning = OSAllocatedUnfairLock(initialState: Tuning())
    /// Only touched from `consume`, which the capture worker calls one packet at a time.
    private nonisolated(unsafe) var analyzer: HapticAnalyzer?

    init?(intensity: HapticIntensity, trackpads: [Trackpad], paces: [UInt64: UInt64], onFailure: @escaping @Sendable () -> Void) {
        var opened: (trackpad: Trackpad, actuator: TrackpadActuator)?
        for trackpad in trackpads {
            guard let actuator = TrackpadActuator.open(trackpad) else { continue }
            opened = (trackpad, actuator)
            break
        }
        guard let (trackpad, actuator) = opened else { return nil }
        self.trackpad = trackpad
        // The built-in trackpad takes segments as fast as they come; only an external one has a pace to find.
        player = HapticPlayer(output: actuator, latencyNs: 0, intensity: intensity,
                              paceNs: trackpad.isBuiltIn ? 0 : paces[trackpad.id] ?? 0, learnsPace: !trackpad.isBuiltIn,
                              onFailure: onFailure)
    }

    /// A backstop: the player's thread keeps running, with the actuator open, until it's stopped. The
    /// app always stops it first, which makes this a no-op.
    deinit { player.stop() }

    func consume(_ packet: CapturePCM) {
        let current = tuning.withLock { $0 }
        if analyzer?.sampleRate != packet.sampleRate {
            analyzer = HapticAnalyzer(sampleRate: packet.sampleRate, sensitivity: current.sensitivity)
        } else if packet.discontinuity {
            analyzer?.reset()
        }
        // Mutated in place: a copy would duplicate the analyzer's buffers on every packet.
        if analyzer?.sensitivity != current.sensitivity { analyzer?.sensitivity = current.sensitivity }
        analyzer?.followsVolume = current.followsVolume
        // The tap hears apps before the output volume applies, so apply it here when following it.
        let gain = current.followsVolume ? current.outputGain : 1
        let stereo = gain == 1 ? packet.stereo : packet.stereo.map { $0 * gain }
        var cues: [HapticCue] = []
        analyzer?.analyze(stereo, hostTimeNs: packet.hostTimeNs) { cues.append($0) }
        // Following a volume that's muted or all the way down: keep analyzing, so turning it up picks up
        // mid-song, but play nothing. Not following it, the volume has no say, muted or not.
        if !current.followsVolume || current.outputGain > 0 { cues.forEach(player.append) }
    }

    func configure(sensitivity: BeatDetector.Sensitivity, followsVolume: Bool) {
        tuning.withLock { tuning in
            tuning.sensitivity = sensitivity
            tuning.followsVolume = followsVolume
        }
    }

    func setOutput(gain: Float) {
        tuning.withLock { $0.outputGain = gain }
    }
}
