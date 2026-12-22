import Foundation
import IOKit
import IOKit.serial
import PM5DesktopCore

/// Lists the USB ports of connected Proxmark devices and reports changes. It never opens a port.
@MainActor
final class USBWatcher {
    // PROXMARK_USB_IDS in PM5-Updates/update.py.
    private static let proxmarks: Set<[Int]> = [[0x9AC4, 0x4B8F], [0x2D2D, 0x504D]]

    private let onChange: @MainActor ([USBPort]) -> Void
    private var ports: [USBPort] = []
    private var notifications: IONotificationPortRef?
    private var iterators: [io_iterator_t] = []

    init(onChange: @escaping @MainActor ([USBPort]) -> Void) {
        self.onChange = onChange
    }

    func start() {
        guard notifications == nil, let notifications = IONotificationPortCreate(kIOMainPortDefault) else { return }
        self.notifications = notifications
        IONotificationPortSetDispatchQueue(notifications, .main)
        let context = Unmanaged.passUnretained(self).toOpaque()
        let callback: IOServiceMatchingCallback = { context, iterator in
            guard let context else { return }
            // The notification port and its lifetime are confined to the main queue.
            MainActor.assumeIsolated {
                let watcher = Unmanaged<USBWatcher>.fromOpaque(context).takeUnretainedValue()
                USBWatcher.drain(iterator) { _ in }
                watcher.refresh()
            }
        }
        for event in [kIOFirstMatchNotification, kIOTerminatedNotification] {
            var iterator: io_iterator_t = 0
            guard IOServiceAddMatchingNotification(notifications, event, IOServiceMatching(kIOSerialBSDServiceValue),
                                                   callback, context, &iterator) == KERN_SUCCESS else {
                stop()
                break
            }
            iterators.append(iterator)
            Self.drain(iterator) { _ in } // Arms the notification.
        }
        refresh()
    }

    func stop() {
        guard let notifications else { return }
        for iterator in iterators { IOObjectRelease(iterator) }
        iterators.removeAll()
        IONotificationPortDestroy(notifications)
        self.notifications = nil
    }

    private func refresh() {
        let found = Self.connectedPorts()
        guard found != ports else { return }
        ports = found
        onChange(found)
    }

    static func connectedPorts() -> [USBPort] {
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching(kIOSerialBSDServiceValue),
                                           &iterator) == KERN_SUCCESS else { return [] }
        defer { IOObjectRelease(iterator) }
        var ports: [USBPort] = []
        drain(iterator) { service in
            func identifier(_ key: String) -> Int? {
                IORegistryEntrySearchCFProperty(service, kIOServicePlane, key as CFString, nil,
                                                IOOptionBits(kIORegistryIterateRecursively | kIORegistryIterateParents)) as? Int
            }
            guard let vendor = identifier("idVendor"), let product = identifier("idProduct"), proxmarks.contains([vendor, product]),
                  let path = IORegistryEntryCreateCFProperty(service, kIOCalloutDeviceKey as CFString, nil, 0)?
                    .takeRetainedValue() as? String, let port = USBPort(rawValue: path) else { return }
            ports.append(port)
        }
        return ports.sorted { $0.rawValue < $1.rawValue }
    }

    private static func drain(_ iterator: io_iterator_t, _ body: (io_object_t) -> Void) {
        while true {
            let service = IOIteratorNext(iterator)
            guard service != 0 else { return }
            body(service)
            IOObjectRelease(service)
        }
    }
}
