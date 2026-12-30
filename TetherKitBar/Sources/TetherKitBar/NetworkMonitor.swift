import Darwin
import Foundation
import SystemConfiguration

struct NetworkSample {
    let primaryInterface: String?
    let downBytesPerSec: UInt64
    let upBytesPerSec: UInt64
}

final class NetworkMonitor {
    private let dynamicStore = SCDynamicStoreCreate(nil, "TetherKitBar" as CFString, nil, nil)
    private var sysctlBuffer: [UInt8] = []
    private var lastSampleTime: Date?
    private var lastInterface: String?
    private var lastRxBytes: UInt64 = 0
    private var lastTxBytes: UInt64 = 0

    func getPrimaryInterface() -> String? {
        guard let store = dynamicStore,
              let dict = SCDynamicStoreCopyValue(store, "State:/Network/Global/IPv4" as CFString) as? [String: Any],
              let iface = dict["PrimaryInterface"] as? String else {
            return nil
        }
        return iface
    }

    func getIPv4Address(for interfaceName: String) -> String? {
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let firstAddr = ifaddr else { return nil }
        defer { freeifaddrs(ifaddr) }

        var ptr: UnsafeMutablePointer<ifaddrs>? = firstAddr
        while let current = ptr {
            let name = String(cString: current.pointee.ifa_name)
            if name == interfaceName,
               let addr = current.pointee.ifa_addr,
               addr.pointee.sa_family == UInt8(AF_INET) {
                var hostname = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                if getnameinfo(addr, socklen_t(addr.pointee.sa_len), &hostname, socklen_t(hostname.count), nil, 0, NI_NUMERICHOST) == 0 {
                    return String(cString: hostname)
                }
            }
            ptr = current.pointee.ifa_next
        }
        return nil
    }

    /// Reads 64-bit byte counters via `sysctl` (`NET_RT_IFLIST2` / `if_msghdr2`)
    /// so session totals do not wrap at 4 GB like `ifaddrs`'s 32-bit `if_data`.
    func getInterfaceBytes64(_ interfaceName: String) -> (rx: UInt64, tx: UInt64)? {
        let targetIndex = if_nametoindex(interfaceName)
        guard targetIndex > 0 else { return nil }

        var mib: [Int32] = [CTL_NET, PF_ROUTE, 0, 0, NET_RT_IFLIST2, 0]
        var length = sysctlBuffer.count

        // Reuse the buffer across 1s ticks (0 heap allocations in steady state).
        if length == 0 {
            guard sysctl(&mib, UInt32(mib.count), nil, &length, nil, 0) == 0, length > 0 else {
                return nil
            }
            sysctlBuffer = [UInt8](repeating: 0, count: length + length / 4)
            length = sysctlBuffer.count
        }

        if sysctl(&mib, UInt32(mib.count), &sysctlBuffer, &length, nil, 0) != 0 {
            guard errno == ENOMEM else { return nil }
            length = 0
            guard sysctl(&mib, UInt32(mib.count), nil, &length, nil, 0) == 0, length > 0 else {
                return nil
            }
            sysctlBuffer = [UInt8](repeating: 0, count: length + length / 4)
            length = sysctlBuffer.count
            guard sysctl(&mib, UInt32(mib.count), &sysctlBuffer, &length, nil, 0) == 0 else {
                return nil
            }
        }

        return sysctlBuffer.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return nil }
            var offset = 0
            while offset + MemoryLayout<if_msghdr>.size <= length {
                let hdr = base.advanced(by: offset).assumingMemoryBound(to: if_msghdr.self).pointee
                let msgLen = Int(hdr.ifm_msglen)
                guard msgLen > 0, offset + msgLen <= length else { break }

                if hdr.ifm_type == RTM_IFINFO2 && msgLen >= MemoryLayout<if_msghdr2>.size {
                    let hdr2 = base.advanced(by: offset).assumingMemoryBound(to: if_msghdr2.self).pointee
                    if UInt32(hdr2.ifm_index) == targetIndex {
                        return (hdr2.ifm_data.ifi_ibytes, hdr2.ifm_data.ifi_obytes)
                    }
                }
                offset += msgLen
            }
            return nil
        }
    }

    func sample(preferredInterface: String? = nil) -> (sample: NetworkSample, deltaRx: UInt64, deltaTx: UInt64) {
        let now = Date()
        let primary = getPrimaryInterface()
        let activeIface: String?
        if let pref = preferredInterface, !pref.isEmpty {
            activeIface = pref
        } else {
            activeIface = primary
        }

        var down: UInt64 = 0
        var up: UInt64 = 0
        var dRx: UInt64 = 0
        var dTx: UInt64 = 0

        if let iface = activeIface, let bytes = getInterfaceBytes64(iface) {
            if let prevTime = lastSampleTime, lastInterface == iface {
                let dt = now.timeIntervalSince(prevTime)
                if dt > 0.1 && dt < 5.0 && bytes.rx >= lastRxBytes && bytes.tx >= lastTxBytes {
                    dRx = bytes.rx - lastRxBytes
                    dTx = bytes.tx - lastTxBytes
                    down = UInt64(Double(dRx) / dt)
                    up = UInt64(Double(dTx) / dt)
                }
            }
            lastInterface = iface
            lastRxBytes = bytes.rx
            lastTxBytes = bytes.tx
        } else {
            lastInterface = nil
            lastRxBytes = 0
            lastTxBytes = 0
        }
        lastSampleTime = now

        return (
            NetworkSample(primaryInterface: primary, downBytesPerSec: down, upBytesPerSec: up),
            dRx,
            dTx
        )
    }

    func resetBaseline() {
        lastSampleTime = nil
        lastInterface = nil
        lastRxBytes = 0
        lastTxBytes = 0
    }
}
