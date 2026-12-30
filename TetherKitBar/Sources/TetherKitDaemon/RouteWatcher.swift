import Darwin
import Foundation
import SystemConfiguration

/// Instant, debounced watcher combining `SCDynamicStore` (keys + POSIX regex patterns)
/// and a raw `PF_ROUTE` (`AF_ROUTE`) socket so route or DHCP drops are detected immediately
/// instead of waiting on a blind 5-second poll.
final class RouteWatcher {
    private let queue = DispatchQueue(label: "com.tetherkit.daemon.route-watcher", qos: .utility)
    private var dynamicStore: SCDynamicStore?
    private var routeSocketFD: Int32 = -1
    private var routeReadSource: DispatchSourceRead?
    private var debounceWorkItem: DispatchWorkItem?
    private var onChange: (() -> Void)?
    private var isStarted = false

    func start(onChange: @escaping () -> Void) {
        queue.async { [weak self] in
            guard let self, !self.isStarted else { return }
            self.isStarted = true
            self.onChange = onChange
            self.startDynamicStore()
            self.startRouteSocket()
        }
    }

    func stop() {
        queue.sync {
            guard isStarted else { return }
            isStarted = false
            debounceWorkItem?.cancel()
            debounceWorkItem = nil

            if let store = dynamicStore {
                SCDynamicStoreSetDispatchQueue(store, nil)
                dynamicStore = nil
            }
            if let source = routeReadSource {
                source.cancel()
                routeReadSource = nil
            } else if routeSocketFD >= 0 {
                Darwin.close(routeSocketFD)
                routeSocketFD = -1
            }
            onChange = nil
        }
    }

    deinit {
        stop()
    }

    private func scheduleCallback() {
        debounceWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self, self.isStarted else { return }
            self.onChange?()
        }
        debounceWorkItem = item
        queue.asyncAfter(deadline: .now() + 0.25, execute: item)
    }

    private func startDynamicStore() {
        let unmanagedSelf = Unmanaged.passUnretained(self).toOpaque()
        var context = SCDynamicStoreContext(
            version: 0,
            info: unmanagedSelf,
            retain: nil,
            release: nil,
            copyDescription: nil
        )

        let callback: SCDynamicStoreCallBack = { _, _, info in
            guard let info else { return }
            let watcher = Unmanaged<RouteWatcher>.fromOpaque(info).takeUnretainedValue()
            watcher.scheduleCallback()
        }

        guard let store = SCDynamicStoreCreate(nil, "com.tetherkit.daemon.watcher" as CFString, callback, &context) else {
            return
        }

        let keys = [
            "State:/Network/Global/IPv4",
            "State:/Network/Global/IPv6",
        ] as CFArray

        // POSIX regex patterns: watch Interface/* directly (covers temporary `ipconfig set` services).
        let patterns = [
            "State:/Network/Interface/.*/IPv4",
            "State:/Network/Interface/.*/IPv6",
        ] as CFArray

        guard SCDynamicStoreSetNotificationKeys(store, keys, patterns),
              SCDynamicStoreSetDispatchQueue(store, queue) else {
            return
        }
        dynamicStore = store
    }

    private func startRouteSocket() {
        let fd = Darwin.socket(PF_ROUTE, SOCK_RAW, AF_UNSPEC)
        guard fd >= 0 else { return }
        routeSocketFD = fd

        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        source.setEventHandler { [weak self] in
            guard let self else { return }
            var buffer = [UInt8](repeating: 0, count: 2048)
            var shouldNotify = false
            // Drain all queued routing messages in one wakeup to avoid burst wakeups / drops.
            while true {
                let bytesRead = Darwin.recv(fd, &buffer, buffer.count, MSG_DONTWAIT)
                if bytesRead < MemoryLayout<rt_msghdr>.size {
                    break
                }
                let rtmType = buffer.withUnsafeBytes { raw -> Int32 in
                    guard let base = raw.baseAddress else { return -1 }
                    return Int32(base.assumingMemoryBound(to: rt_msghdr.self).pointee.rtm_type)
                }
                switch rtmType {
                case RTM_ADD, RTM_DELETE, RTM_CHANGE, RTM_IFINFO, RTM_DELADDR:
                    shouldNotify = true
                default:
                    break
                }
            }
            if shouldNotify {
                self.scheduleCallback()
            }
        }
        source.setCancelHandler { [weak self] in
            guard let self else { return }
            if self.routeSocketFD >= 0 {
                Darwin.close(self.routeSocketFD)
                self.routeSocketFD = -1
            }
        }
        source.resume()
        routeReadSource = source
    }
}
