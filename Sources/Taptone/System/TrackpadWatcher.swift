import Foundation
import IOKit

/// Tells when a multitouch device arrives or leaves: a Magic Trackpad switched on or off, or its cable going
/// in, which makes it a new device. Public IOKit; the private framework has no callback for this.
@MainActor
final class TrackpadWatcher {
    /// Only touched at the start and the end of the watcher's life.
    private nonisolated(unsafe) let port: IONotificationPortRef
    private var iterators: [io_iterator_t] = []
    private var pending: DispatchWorkItem?
    private let onChange: () -> Void

    /// `onChange` runs on the main actor, once per burst of arrivals and removals. Nil when IOKit won't notify.
    init?(onChange: @escaping () -> Void) {
        guard let port = IONotificationPortCreate(kIOMainPortDefault) else { return nil }
        self.port = port
        self.onChange = onChange
        IONotificationPortSetDispatchQueue(port, .main)
        let context = Unmanaged.passUnretained(self).toOpaque()
        for kind in [kIOFirstMatchNotification, kIOTerminatedNotification] {
            var iterator: io_iterator_t = 0
            let added = IOServiceAddMatchingNotification(port, kind, IOServiceMatching("AppleMultitouchDevice"), { context, iterator in
                TrackpadWatcher.drain(iterator)
                guard let context else { return }
                let watcher = Unmanaged<TrackpadWatcher>.fromOpaque(context).takeUnretainedValue()
                MainActor.assumeIsolated { watcher.changed() }
            }, context, &iterator)
            guard added == KERN_SUCCESS else { continue }
            // Emptying the iterator arms it; the devices already here aren't news.
            Self.drain(iterator)
            iterators.append(iterator)
        }
        // Returning nil still runs deinit, which gives the port back.
        if iterators.isEmpty { return nil }
    }

    deinit {
        iterators.forEach { IOObjectRelease($0) }
        IONotificationPortDestroy(port)
    }

    /// A cable going in is one device leaving and another arriving, and the multitouch list takes a moment
    /// to follow the registry: wait for the burst to end.
    private func changed() {
        pending?.cancel()
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated { self?.onChange() }
        }
        pending = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5, execute: work)
    }

    private nonisolated static func drain(_ iterator: io_iterator_t) {
        while case let object = IOIteratorNext(iterator), object != 0 { IOObjectRelease(object) }
    }
}
