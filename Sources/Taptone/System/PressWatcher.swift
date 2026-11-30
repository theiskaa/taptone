import AppKit

/// Tells when the trackpad or a mouse button is pressed or let go, in any app, and when a press crosses
/// into or out of a Force Click. The click you feel is made by the same motor Taptone plays on, so the bass
/// steps aside for it. Watching mouse buttons needs no permission.
@MainActor
final class PressWatcher {
    enum Press { case down, up, forceStep }

    private var monitors: [Any] = []
    private var stage = 0

    init(onPress: @escaping @MainActor (Press) -> Void) {
        let mask: NSEvent.EventTypeMask = [.leftMouseDown, .leftMouseUp, .rightMouseDown, .rightMouseUp,
                                           .otherMouseDown, .otherMouseUp, .pressure]
        let handle: (NSEvent) -> Void = { [weak self] event in
            let isPressure = event.type == .pressure
            let stage = isPressure ? event.stage : 0
            let press: Press = switch event.type {
            case .leftMouseDown, .rightMouseDown, .otherMouseDown: .down
            case .leftMouseUp, .rightMouseUp, .otherMouseUp: .up
            default: .forceStep
            }
            MainActor.assumeIsolated {
                guard let self else { return }
                // Pressure arrives in a stream while a press is held; only a change of stage is a click.
                if isPressure {
                    guard stage != self.stage else { return }
                    self.stage = stage
                }
                onPress(press)
            }
        }
        if let global = NSEvent.addGlobalMonitorForEvents(matching: mask, handler: handle) { monitors.append(global) }
        if let local = NSEvent.addLocalMonitorForEvents(matching: mask, handler: { handle($0); return $0 }) {
            monitors.append(local)
        }
    }

    func stop() {
        monitors.forEach(NSEvent.removeMonitor)
        monitors = []
    }
}
