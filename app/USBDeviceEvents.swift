import Foundation
import IOKit

/// USB arrival/removal is a hint. The existing USB helper still verifies which
/// iPhones are present and trusted before any diagnostic read.
final class USBDeviceEvents {
    private var port: IONotificationPortRef?
    private var source: CFRunLoopSource?
    private var iterators: [io_iterator_t] = []
    private var onChange: (() -> Void)?

    // Owned, scheduled and stopped on the main run loop.
    func start(onChange: @escaping () -> Void) -> Bool {
        stop()
        guard let port = IONotificationPortCreate(kIOMainPortDefault) else { return false }
        self.port = port
        self.onChange = onChange
        for event in [kIOFirstMatchNotification, kIOTerminatedNotification] {
            guard let matching = IOServiceMatching("IOUSBHostDevice") as NSMutableDictionary? else {
                stop()
                return false
            }
            matching[kIOPropertyMatchKey] = ["idVendor": 0x05ac]
            var iterator: io_iterator_t = 0
            let result = IOServiceAddMatchingNotification(port, event, matching, { context, iterator in
                let changed = USBDeviceEvents.drain(iterator)
                guard changed, let context else { return }
                Unmanaged<USBDeviceEvents>.fromOpaque(context).takeUnretainedValue().onChange?()
            }, Unmanaged.passUnretained(self).toOpaque(), &iterator)
            guard result == KERN_SUCCESS else {
                stop()
                return false
            }
            iterators.append(iterator)
            _ = Self.drain(iterator)
        }
        guard let source = IONotificationPortGetRunLoopSource(port)?.takeUnretainedValue() else {
            stop()
            return false
        }
        self.source = source
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        return true
    }

    func stop() {
        onChange = nil
        if let source { CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes) }
        source = nil
        for iterator in iterators { IOObjectRelease(iterator) }
        iterators.removeAll()
        if let port { IONotificationPortDestroy(port) }
        port = nil
    }

    deinit { stop() }

    private static func drain(_ iterator: io_iterator_t) -> Bool {
        var object = IOIteratorNext(iterator)
        let changed = object != 0
        while object != 0 {
            IOObjectRelease(object)
            object = IOIteratorNext(iterator)
        }
        return changed
    }
}
