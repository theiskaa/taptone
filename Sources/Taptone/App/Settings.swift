import Foundation
import Observation
import TaptoneAudio
import TaptoneCore

/// Preferences shared by the menu, the main window, and the welcome window. Saved as they change.
@Observable @MainActor
final class Settings {
    /// Wide enough for Bluetooth and AirPlay outputs that report their latency wrong.
    static let syncOffsetRangeMs = -300...300
    static let syncOffsetStepMs = 10

    var intensity: HapticIntensity { didSet { save(intensity.rawValue, "intensity") } }
    var sensitivity: BeatDetector.Sensitivity { didSet { save(sensitivity.rawValue, "sensitivity") } }
    /// Added to the output's reported latency, for devices that report it wrong. The one adjustment
    /// from before each output had its own; still used for an output that hasn't been adjusted.
    var syncOffsetMs: Int { didSet { save(syncOffsetMs, "syncOffsetMs") } }
    /// Each output's own adjustment, by device UID: tuning a Bluetooth speaker leaves the built-in ones alone.
    var syncOffsets: [String: Int] { didSet { save(syncOffsets, "syncOffsets") } }
    /// Which trackpad plays, where there's more than one.
    var trackpadChoice: TrackpadChoice { didSet { saveTrackpadChoice() } }
    /// Haptics get weaker as the volume goes down. Off: they keep the same strength at any volume.
    var followsVolume: Bool { didSet { save(followsVolume, "followsVolume") } }
    /// Haptics pause while an app uses the microphone, as during a call.
    var pausesDuringCalls: Bool { didSet { save(pausesDuringCalls, "pausesDuringCalls") } }
    /// Bundle IDs of apps whose audio Taptone leaves out.
    var ignoredApps: [String] { didSet { save(ignoredApps, "ignoredApps") } }
    /// ⌃⌥⌘P pauses or resumes from anywhere.
    var pauseShortcut: Bool { didSet { save(pauseShortcut, "pauseShortcut") } }
    var checksForUpdates: Bool { didSet { save(checksForUpdates, "checksForUpdates") } }
    /// When a pause ends: `.distantFuture` until resumed, nil when not paused. Survives a relaunch.
    var pausedUntil: Date? { didSet { save(pausedUntil, "pausedUntil") } }
    var didShowWelcome: Bool { didSet { save(didShowWelcome, "didShowWelcome") } }
    /// The bass steps aside when the trackpad is pressed, so its click can be felt. Off, and only in the
    /// Diagnostics menu, until it's shown to help: it costs a moment of bass on every click.
    var makesRoomForClicks: Bool { didSet { save(makesRoomForClicks, "makesRoomForClicks") } }

    /// Bookkeeping that nothing displays, so changing it doesn't call `onChange`.
    @ObservationIgnored var lastUpdateCheck: Date? {
        get { defaults.object(forKey: "lastUpdateCheck") as? Date }
        set { defaults.set(newValue, forKey: "lastUpdateCheck") }
    }
    @ObservationIgnored var declinedMoveToApplications: Bool {
        get { defaults.bool(forKey: "declinedMoveToApplications") }
        set { defaults.set(newValue, forKey: "declinedMoveToApplications") }
    }

    /// Called after any change, so the running session can follow.
    @ObservationIgnored var onChange: () -> Void = {}
    @ObservationIgnored private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        intensity = defaults.string(forKey: "intensity").flatMap(HapticIntensity.init(rawValue:)) ?? .medium
        sensitivity = defaults.string(forKey: "sensitivity").flatMap(BeatDetector.Sensitivity.init(rawValue:)) ?? .normal
        syncOffsetMs = Self.syncOffsetRangeMs.clamped(defaults.integer(forKey: "syncOffsetMs"))
        syncOffsets = (defaults.dictionary(forKey: "syncOffsets") as? [String: Int] ?? [:]).mapValues(Self.syncOffsetRangeMs.clamped)
        trackpadChoice = switch defaults.string(forKey: "trackpad") {
        case "builtIn": .builtIn
        case "external": .external(serial: defaults.string(forKey: "trackpadSerial"),
                                   name: defaults.string(forKey: "trackpadName") ?? "External Trackpad")
        default: .automatic
        }
        followsVolume = defaults.bool(forKey: "followsVolume")
        pausesDuringCalls = defaults.object(forKey: "pausesDuringCalls") as? Bool ?? true
        ignoredApps = defaults.stringArray(forKey: "ignoredApps") ?? []
        pauseShortcut = defaults.bool(forKey: "pauseShortcut")
        checksForUpdates = defaults.object(forKey: "checksForUpdates") as? Bool ?? true
        pausedUntil = (defaults.object(forKey: "pausedUntil") as? Date).flatMap { $0 > .now ? $0 : nil }
        didShowWelcome = defaults.bool(forKey: "didShowWelcome")
        makesRoomForClicks = defaults.bool(forKey: "makesRoomForClicks")
    }

    func syncOffsetMs(for device: OutputDevice?) -> Int {
        device?.uid.flatMap { syncOffsets[$0] } ?? syncOffsetMs
    }

    func setSyncOffsetMs(_ value: Int, for device: OutputDevice?) {
        let value = Self.syncOffsetRangeMs.clamped(value)
        if let uid = device?.uid { syncOffsets[uid] = value } else { syncOffsetMs = value }
    }

    private func saveTrackpadChoice() {
        var (kind, serial, name): (String?, String?, String?) = (nil, nil, nil)
        switch trackpadChoice {
        case .automatic: break
        case .builtIn: kind = "builtIn"
        case .external(let itsSerial, let itsName): (kind, serial, name) = ("external", itsSerial, itsName)
        }
        defaults.set(kind, forKey: "trackpad")
        defaults.set(serial, forKey: "trackpadSerial")
        defaults.set(name, forKey: "trackpadName")
        onChange()
    }

    private func save(_ value: Any?, _ key: String) {
        defaults.set(value, forKey: key)
        onChange()
    }
}

extension BeatDetector.Sensitivity {
    /// How many kicks get through: Fewer only takes clear ones.
    var title: String {
        switch self {
        case .low: "Fewer"
        case .normal: "Normal"
        case .high: "More"
        }
    }
}

private extension ClosedRange<Int> {
    func clamped(_ value: Int) -> Int { Swift.min(upperBound, Swift.max(lowerBound, value)) }
}
