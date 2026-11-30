import CoreFoundation
import Darwin
import IOKit
import TaptoneCore

/// The Force Touch motor, driven through Apple's private MultitouchSupport framework.
/// This ABI is undocumented and may change in any macOS release; everything here fails closed.
/// Not thread-safe: use one instance from one thread at a time.
public final class TrackpadActuator: HapticOutput, @unchecked Sendable {
    /// The private symbols resolve on this macOS version. Doesn't prove a Force Touch trackpad is present.
    public static var isSupported: Bool { Symbols.shared != nil }

    private let symbols: Symbols
    private let actuator: CFTypeRef
    private let devices: CFArray
    private var isOpen = true
    /// What the driver answered to the last segment: zero when it took it. For diagnostics.
    public private(set) var lastStatus: Int32 = 0

    /// The trackpads with a motor that are connected now, the built-in one first.
    /// The system's device registry says which multitouch devices have a motor (a Magic Mouse is one that
    /// doesn't), and gives the external ones a name and a serial. Where it says nothing, as when the lookup
    /// isn't there, every device is listed under a plain name, and `open` finds out which ones play.
    public static func trackpads() -> [Trackpad] {
        guard let symbols = Symbols.shared, let list = symbols.deviceList()?.takeRetainedValue() else { return [] }
        var found: [(trackpad: Trackpad, hasMotor: Bool?)] = []
        for index in 0..<CFArrayGetCount(list) {
            guard let raw = CFArrayGetValueAtIndex(list, index) else { continue }
            let device = UnsafeMutableRawPointer(mutating: raw)
            var id: UInt64 = 0
            guard symbols.deviceID(device, &id) == 0 else { continue }
            let builtIn = symbols.isBuiltIn(device)
            let entry = symbols.service?(device) ?? 0
            let name = builtIn ? nil : (property(entry, "Product") as? String).flatMap { $0.isEmpty ? nil : $0 }
            let trackpad = Trackpad(id: id, isBuiltIn: builtIn, name: name ?? (builtIn ? Trackpad.builtInName : "External Trackpad"),
                                    serial: builtIn ? nil : property(entry, "SerialNumber") as? String)
            found.append((trackpad, property(entry, "ActuationSupported") as? Bool))
        }
        // Trust the registry once it vouches for any device. A macOS that doesn't say keeps them all,
        // bar what names itself a mouse: a Magic Mouse is a multitouch device with no motor.
        if found.contains(where: { $0.hasMotor == true }) {
            found.removeAll { $0.hasMotor != true && !$0.trackpad.isBuiltIn }
        } else {
            found.removeAll { !$0.trackpad.isBuiltIn && $0.trackpad.name.localizedCaseInsensitiveContains("mouse") }
        }
        // A steady order whatever order the system lists them in: built-in first, then by name.
        var trackpads = found.map(\.trackpad).sorted {
            ($0.isBuiltIn ? 0 : 1, $0.name, $0.id) < ($1.isBuiltIn ? 0 : 1, $1.name, $1.id)
        }
        // Without serials, two of one name couldn't be told apart, or chosen: number them.
        var seen: [String: Int] = [:]
        for index in trackpads.indices where trackpads[index].serial == nil && !trackpads[index].isBuiltIn {
            let trackpad = trackpads[index]
            seen[trackpad.name, default: 0] += 1
            if let count = seen[trackpad.name], count > 1 {
                trackpads[index] = Trackpad(id: trackpad.id, isBuiltIn: false, name: "\(trackpad.name) \(count)")
            }
        }
        return trackpads
    }

    /// Opens one trackpad's motor. Nil when it has gone, or has no motor after all.
    public static func open(_ trackpad: Trackpad) -> TrackpadActuator? {
        guard let symbols = Symbols.shared, let list = symbols.deviceList()?.takeRetainedValue(),
              let actuator = symbols.makeActuator(trackpad.id)?.takeRetainedValue(),
              symbols.openActuator(actuator) == 0 else { return nil }
        return TrackpadActuator(symbols: symbols, actuator: actuator, devices: list)
    }

    private static func property(_ entry: io_registry_entry_t, _ key: String) -> Any? {
        guard entry != 0 else { return nil }
        return IORegistryEntryCreateCFProperty(entry, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
    }

    private init(symbols: Symbols, actuator: CFTypeRef, devices: CFArray) {
        self.symbols = symbols
        self.actuator = actuator
        self.devices = devices
    }

    deinit { _ = close() }

    public func play(_ segment: HapticSegment) -> Bool {
        let milliseconds = Double(segment.durationNs) / 1_000_000
        guard isOpen, segment.frequencyHz.isFinite, (40...1_000).contains(segment.frequencyHz),
              (0.5...40).contains(milliseconds), segment.level.isFinite else { return false }
        let level = min(HapticSynth.maximumLevel, max(0, segment.level))
        let description: [String: Any] = [
            "BaseWaveform": ["Type": "Gaussian", "Amplitude": 0.0, "DurationMS": milliseconds],
            "Tones": [["Type": "Sine", "Amplitude": 1.0, "DurationMS": milliseconds,
                       "DelayMS": 0.0, "FrequencykHz": segment.frequencyHz / 1_000]],
        ]
        guard let actuation = symbols.makeActuation(description as CFDictionary, 0) else { return false }
        defer { Unmanaged<AnyObject>.fromOpaque(actuation).release() }
        let target = Unmanaged.passUnretained(actuator).toOpaque()
        lastStatus = symbols.actuate(actuation, target, 0, level, 0)
        return lastStatus == 0
    }

    @discardableResult
    public func close() -> Bool {
        guard isOpen else { return true }
        isOpen = false
        return withExtendedLifetime(devices) { symbols.closeActuator(actuator) == 0 }
    }
}

private struct Symbols: @unchecked Sendable {
    typealias DeviceList = @convention(c) () -> Unmanaged<CFArray>?
    typealias IsBuiltIn = @convention(c) (UnsafeMutableRawPointer) -> Bool
    typealias DeviceID = @convention(c) (UnsafeMutableRawPointer, UnsafeMutablePointer<UInt64>) -> Int32
    typealias MakeActuator = @convention(c) (UInt64) -> Unmanaged<CFTypeRef>?
    typealias ActuatorCall = @convention(c) (CFTypeRef) -> Int32
    typealias MakeActuation = @convention(c) (CFDictionary, Int32) -> UnsafeMutableRawPointer?
    typealias Actuate = @convention(c) (UnsafeMutableRawPointer, UnsafeMutableRawPointer, UInt32, Float, Float) -> Int32
    typealias Service = @convention(c) (UnsafeMutableRawPointer) -> io_service_t

    let deviceList: DeviceList
    let isBuiltIn: IsBuiltIn
    let deviceID: DeviceID
    let makeActuator: MakeActuator
    let openActuator: ActuatorCall
    let closeActuator: ActuatorCall
    let makeActuation: MakeActuation
    let actuate: Actuate
    /// A device's entry in the system registry, not retained. Only used to name and sort out trackpads,
    /// so the motor works without it.
    let service: Service?

    /// Loaded once and never unloaded.
    static let shared: Symbols? = {
        let path = "/System/Library/PrivateFrameworks/MultitouchSupport.framework/MultitouchSupport"
        guard let handle = dlopen(path, RTLD_NOW | RTLD_LOCAL) else { return nil }
        func load<Fn>(_ name: String, as _: Fn.Type) -> Fn? {
            dlsym(handle, name).map { unsafeBitCast($0, to: Fn.self) }
        }
        guard let deviceList = load("MTDeviceCreateList", as: DeviceList.self),
              let isBuiltIn = load("MTDeviceIsBuiltIn", as: IsBuiltIn.self),
              let deviceID = load("MTDeviceGetDeviceID", as: DeviceID.self),
              let makeActuator = load("MTActuatorCreateFromDeviceID", as: MakeActuator.self),
              let openActuator = load("MTActuatorOpen", as: ActuatorCall.self),
              let closeActuator = load("MTActuatorClose", as: ActuatorCall.self),
              let makeActuation = load("MTActuationCreateFromDictionary", as: MakeActuation.self),
              let actuate = load("MTActuationActuate", as: Actuate.self) else { return nil }
        return Symbols(deviceList: deviceList, isBuiltIn: isBuiltIn, deviceID: deviceID, makeActuator: makeActuator,
                       openActuator: openActuator, closeActuator: closeActuator,
                       makeActuation: makeActuation, actuate: actuate,
                       service: load("MTDeviceGetService", as: Service.self))
    }()
}
