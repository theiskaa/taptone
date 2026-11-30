/// A trackpad with a motor, as found while it's connected.
public struct Trackpad: Sendable, Hashable, Identifiable {
    public static let builtInName = "Built-in Trackpad"

    /// The multitouch device's ID, which opens its motor now. Not something to remember it by: the same
    /// Magic Trackpad gets one over Bluetooth and another over a cable.
    public let id: UInt64
    public let isBuiltIn: Bool
    public let name: String
    /// Nil for the built-in one. A Magic Trackpad's is its Bluetooth address over Bluetooth, and its own
    /// serial number over a cable.
    public let serial: String?

    /// The name as it reads in the middle of a sentence.
    public var spokenName: String { isBuiltIn ? "the built-in trackpad" : name }

    public init(id: UInt64, isBuiltIn: Bool, name: String, serial: String? = nil) {
        self.id = id
        self.isBuiltIn = isBuiltIn
        self.name = name
        self.serial = serial
    }
}

/// Which trackpad plays.
public enum TrackpadChoice: Sendable, Hashable {
    /// The built-in trackpad, or an external one while the lid is closed and nobody can reach it.
    case automatic
    case builtIn
    /// One external trackpad, remembered by its serial, and by its name to show while it's away.
    case external(serial: String?, name: String)

    /// A row of the setting: a choice and what to call it.
    public struct Option: Sendable, Hashable, Identifiable {
        public let choice: TrackpadChoice
        public let title: String
        /// The saved trackpad's row while it isn't connected.
        public let isAway: Bool
        /// Its place in the list: two rows can carry the same choice when the registry gives no serials.
        public let id: Int
    }

    public init(_ trackpad: Trackpad) {
        self = trackpad.isBuiltIn ? .builtIn : .external(serial: trackpad.serial, name: trackpad.name)
    }

    /// The trackpad this choice names, while it's there to play on; nil for Automatic.
    /// An external one is matched by serial. Failing that, the only external trackpad connected is taken for
    /// it: the serial changes when a cable replaces Bluetooth, and that is almost always the same trackpad.
    /// The built-in one doesn't count while the lid is closed over it, unless it's all there is.
    public func chosen(among trackpads: [Trackpad], lidClosed: Bool) -> Trackpad? {
        let external = trackpads.filter { !$0.isBuiltIn }
        switch self {
        case .automatic:
            return nil
        case .builtIn:
            return lidClosed && !external.isEmpty ? nil : trackpads.first(where: \.isBuiltIn)
        case .external(let serial, let name):
            if let serial, let match = external.first(where: { $0.serial == serial }) { return match }
            // With no serial to go by, as when the registry gives none, the name, if only one has it.
            let named = external.filter { $0.name == name }
            if serial == nil, named.count == 1 { return named[0] }
            return external.count == 1 ? external[0] : nil
        }
    }

    /// The trackpads to try, in order: the chosen one, then the rest as Automatic would take them. A choice
    /// that can't play (switched off, away, under a closed lid) falls back that way rather than to silence,
    /// so a MacBook taken off its desk keeps playing.
    public func order(among trackpads: [Trackpad], lidClosed: Bool) -> [Trackpad] {
        let builtIn = trackpads.filter(\.isBuiltIn)
        let external = trackpads.filter { !$0.isBuiltIn }
        let automatic = lidClosed ? external + builtIn : builtIn + external
        guard let chosen = chosen(among: trackpads, lidClosed: lidClosed) else { return automatic }
        return [chosen] + automatic.filter { $0 != chosen }
    }

    /// The setting's rows: Automatic, the built-in trackpad, and each external one connected. A saved
    /// external trackpad keeps its row while it's away, so the selection never shows blank; when it's
    /// connected under another serial, its row carries the saved choice, so it shows as selected.
    public static func options(saved: TrackpadChoice, among trackpads: [Trackpad]) -> [Option] {
        var rows: [(choice: TrackpadChoice, title: String, isAway: Bool)] = [(.automatic, "Automatic", false)]
        if saved == .builtIn || trackpads.contains(where: \.isBuiltIn) { rows.append((.builtIn, Trackpad.builtInName, false)) }
        let external = trackpads.filter { !$0.isBuiltIn }
        let match: Trackpad? = if case .external = saved { saved.chosen(among: trackpads, lidClosed: false) } else { nil }
        for trackpad in external {
            // Two trackpads of the same name are told apart by the end of their serials.
            let twins = external.filter { $0.name == trackpad.name }.count > 1
            let title = twins ? "\(trackpad.name) (\(trackpad.serial.map { "…" + $0.suffix(4) } ?? "no serial"))" : trackpad.name
            let choice = trackpad == match ? saved : TrackpadChoice(trackpad)
            // Never two rows for one choice: both would show as selected.
            if !rows.contains(where: { $0.choice == choice }) { rows.append((choice, title, false)) }
        }
        if case .external(_, let name) = saved, match == nil { rows.append((saved, name, true)) }
        return rows.enumerated().map { Option(choice: $1.choice, title: $1.title, isAway: $1.isAway, id: $0) }
    }
}
