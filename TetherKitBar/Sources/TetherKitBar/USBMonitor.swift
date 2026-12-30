import Foundation
import IOKit
import IOKit.usb
import TetherKitShared

/// Unprivileged IOKit watcher matching the exact 4 RNDIS control interface signatures
/// (`IOUSBHostInterface`). Replaces both `DeviceWatcher.swift` (`tetherkit-cli --list`)
/// and the broad `IOUSBHostDevice` matcher so non-RNDIS USB devices are completely ignored.
final class USBMonitor {
    private let queue = DispatchQueue(label: "com.tetherkit.bar.usb-monitor", qos: .utility)
    private let lock = NSLock()
    private var notifyPort: IONotificationPortRef?
    private var attachIterator: io_iterator_t = 0
    private var detachIterator: io_iterator_t = 0
    private var debounceItem: DispatchWorkItem?
    private var activeInterfaces: [UInt64: RNDISDeviceInfo] = [:]
    private var onAttach: ((RNDISDeviceInfo) -> Void)?
    private var onDetach: (() -> Void)?

    /// Instant, subprocess-free snapshot of currently attached RNDIS devices.
    var connectedDevices: [RNDISDeviceInfo] {
        lock.lock()
        defer { lock.unlock() }
        return Array(activeInterfaces.values)
    }

    func start(onAttach: @escaping (RNDISDeviceInfo) -> Void, onDetach: @escaping () -> Void) {
        self.onAttach = onAttach
        self.onDetach = onDetach

        guard let port = IONotificationPortCreate(kIOMainPortDefault) else { return }
        notifyPort = port
        IONotificationPortSetDispatchQueue(port, queue)

        let unmanagedSelf = Unmanaged.passUnretained(self).toOpaque()

        if let attachDict = IOServiceMatching("IOUSBHostInterface") {
            let err = IOServiceAddMatchingNotification(
                port,
                kIOFirstMatchNotification,
                attachDict,
                { context, iterator in
                    guard let context else { return }
                    Unmanaged<USBMonitor>.fromOpaque(context).takeUnretainedValue()
                        .drain(iterator, isAttach: true, notify: true)
                },
                unmanagedSelf,
                &attachIterator
            )
            if err == KERN_SUCCESS {
                // Record already-attached RNDIS devices without triggering auto-connect.
                drain(attachIterator, isAttach: true, notify: false)
            }
        }

        if let detachDict = IOServiceMatching("IOUSBHostInterface") {
            let err = IOServiceAddMatchingNotification(
                port,
                kIOTerminatedNotification,
                detachDict,
                { context, iterator in
                    guard let context else { return }
                    Unmanaged<USBMonitor>.fromOpaque(context).takeUnretainedValue()
                        .drain(iterator, isAttach: false, notify: true)
                },
                unmanagedSelf,
                &detachIterator
            )
            if err == KERN_SUCCESS {
                drain(detachIterator, isAttach: false, notify: false)
            }
        }
    }

    func stop() {
        debounceItem?.cancel()
        debounceItem = nil
        if attachIterator != 0 {
            IOObjectRelease(attachIterator)
            attachIterator = 0
        }
        if detachIterator != 0 {
            IOObjectRelease(detachIterator)
            detachIterator = 0
        }
        if let port = notifyPort {
            IONotificationPortDestroy(port)
            notifyPort = nil
        }
        onAttach = nil
        onDetach = nil
    }

    deinit {
        stop()
    }

    private func intProperty(_ entry: io_registry_entry_t, key: String) -> Int? {
        guard let cf = IORegistryEntryCreateCFProperty(entry, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() else {
            return nil
        }
        return (cf as? NSNumber)?.intValue
    }

    private func extractRndisDevice(from service: io_object_t) -> RNDISDeviceInfo? {
        guard let cls = intProperty(service, key: "bInterfaceClass"),
              let sub = intProperty(service, key: "bInterfaceSubClass"),
              let proto = intProperty(service, key: "bInterfaceProtocol"),
              TetherParsing.isRndisControlSignature(interfaceClass: cls, subClass: sub, protocol: proto) else {
            return nil
        }

        var regID: UInt64 = 0
        IORegistryEntryGetRegistryEntryID(service, &regID)

        var vid = intProperty(service, key: "idVendor") ?? 0
        var pid = intProperty(service, key: "idProduct") ?? 0
        if vid == 0 || pid == 0 {
            var parent: io_registry_entry_t = 0
            if IORegistryEntryGetParentEntry(service, kIOServicePlane, &parent) == KERN_SUCCESS {
                defer { IOObjectRelease(parent) }
                if vid == 0 { vid = intProperty(parent, key: "idVendor") ?? 0 }
                if pid == 0 { pid = intProperty(parent, key: "idProduct") ?? 0 }
            }
        }
        let label = String(format: "%04x:%04x", vid, pid)
        return RNDISDeviceInfo(registryID: regID, vidPid: label)
    }

    private func drain(_ iterator: io_iterator_t, isAttach: Bool, notify: Bool) {
        var matchedAttach: RNDISDeviceInfo?
        var removedRndis = false

        var service = IOIteratorNext(iterator)
        while service != 0 {
            defer {
                IOObjectRelease(service)
                service = IOIteratorNext(iterator)
            }

            if isAttach {
                if let info = extractRndisDevice(from: service) {
                    lock.lock()
                    activeInterfaces[info.registryID] = info
                    lock.unlock()
                    matchedAttach = info
                }
            } else {
                var regID: UInt64 = 0
                if IORegistryEntryGetRegistryEntryID(service, &regID) == KERN_SUCCESS {
                    lock.lock()
                    if activeInterfaces.removeValue(forKey: regID) != nil {
                        removedRndis = true
                    }
                    lock.unlock()
                }
            }
        }

        guard notify else { return }
        if let info = matchedAttach {
            // Debounce 1.5s so Android USB re-enumeration (rndis <-> rndis,adb) settles first.
            debounceItem?.cancel()
            let item = DispatchWorkItem { [weak self] in
                self?.onAttach?(info)
            }
            debounceItem = item
            queue.asyncAfter(deadline: .now() + 1.5, execute: item)
        } else if removedRndis {
            debounceItem?.cancel()
            onDetach?()
        }
    }
}
