import Darwin
import Foundation
import TetherKitShared

struct CommandResult {
    let exitCode: Int32
    let stdout: String
    let stderr: String

    var succeeded: Bool { exitCode == 0 }
    var combined: String {
        if stderr.isEmpty { return stdout }
        if stdout.isEmpty { return stderr }
        return stdout + "\n" + stderr
    }
}

final class LogWriter {
    private let lock = NSLock()
    private let path: String
    private let formatter: DateFormatter

    init(path: String = TetherConstants.logPath) {
        self.path = path
        let fmt = DateFormatter()
        fmt.locale = Locale(identifier: "en_US_POSIX")
        fmt.dateFormat = "yyyy-MM-dd HH:mm:ss"
        self.formatter = fmt
    }

    func log(_ message: String) {
        let line = "[\(formatter.string(from: Date()))] [daemon] \(message)\n"
        writeRaw(line)
    }

    func writeRaw(_ text: String) {
        lock.lock()
        defer { lock.unlock() }

        let fm = FileManager.default
        if let attrs = try? fm.attributesOfItem(atPath: path),
           let size = attrs[.size] as? UInt64,
           size > TetherConstants.maxLogBytes {
            try? fm.removeItem(atPath: path + ".1")
            try? fm.moveItem(atPath: path, toPath: path + ".1")
        }

        let data = Data(text.utf8)
        if !fm.fileExists(atPath: path) {
            fm.createFile(atPath: path, contents: data, attributes: [.posixPermissions: 0o644])
            return
        }

        if let handle = try? FileHandle(forWritingTo: URL(fileURLWithPath: path)) {
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: data)
        }
    }
}

enum SystemTools {
    static let ipconfigPath = "/usr/sbin/ipconfig"
    static let routePath = "/sbin/route"
    static let networksetupPath = "/usr/sbin/networksetup"

    @discardableResult
    static func run(_ executable: String, _ arguments: [String], timeout: TimeInterval = 10.0) -> CommandResult {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice

        let outPipe = Pipe()
        let errPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = errPipe

        let done = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in done.signal() }

        do {
            try process.run()
        } catch {
            return CommandResult(exitCode: 127, stdout: "", stderr: error.localizedDescription)
        }

        let waitResult = done.wait(timeout: .now() + timeout)
        if waitResult == .timedOut {
            process.terminate()
            _ = done.wait(timeout: .now() + 2.0)
            if process.isRunning {
                kill(process.processIdentifier, SIGKILL)
                _ = done.wait(timeout: .now() + 1.0)
            }
            return CommandResult(exitCode: -1, stdout: "", stderr: "command timed out after \(timeout)s")
        }

        let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
        let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
        let outStr = String(data: outData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let errStr = String(data: errData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return CommandResult(exitCode: process.terminationStatus, stdout: outStr, stderr: errStr)
    }

    // MARK: - Sub-millisecond in-process interface queries (`getifaddrs`)

    static func interfaceExists(_ iface: String) -> Bool {
        guard !iface.isEmpty else { return false }
        return if_nametoindex(iface) > 0
    }

    static func isInterfaceUp(_ iface: String) -> Bool {
        guard !iface.isEmpty else { return false }
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return false }
        defer { freeifaddrs(ifaddr) }

        var ptr: UnsafeMutablePointer<ifaddrs>? = first
        while let current = ptr {
            if String(cString: current.pointee.ifa_name) == iface {
                return (Int32(current.pointee.ifa_flags) & IFF_UP) != 0
            }
            ptr = current.pointee.ifa_next
        }
        return false
    }

    static func getIPv4Address(_ iface: String) -> String {
        guard !iface.isEmpty else { return "" }
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return "" }
        defer { freeifaddrs(ifaddr) }

        var ptr: UnsafeMutablePointer<ifaddrs>? = first
        while let current = ptr {
            if String(cString: current.pointee.ifa_name) == iface,
               let addr = current.pointee.ifa_addr,
               addr.pointee.sa_family == UInt8(AF_INET) {
                var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                if getnameinfo(addr, socklen_t(addr.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 {
                    return String(cString: host)
                }
            }
            ptr = current.pointee.ifa_next
        }
        return ""
    }

    static func getGlobalIPv6Address(_ iface: String) -> String {
        guard !iface.isEmpty else { return "" }
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return "" }
        defer { freeifaddrs(ifaddr) }

        var ptr: UnsafeMutablePointer<ifaddrs>? = first
        while let current = ptr {
            if String(cString: current.pointee.ifa_name) == iface,
               let addr = current.pointee.ifa_addr,
               addr.pointee.sa_family == UInt8(AF_INET6) {
                var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                if getnameinfo(addr, socklen_t(addr.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 {
                    let candidate = String(cString: host).split(separator: "%").first.map(String.init) ?? ""
                    if TetherParsing.isGlobalIPv6(candidate) {
                        return candidate
                    }
                }
            }
            ptr = current.pointee.ifa_next
        }
        return ""
    }

    // MARK: - DHCP & routing helpers

    static func getDHCPRouter(_ iface: String) -> String {
        guard !iface.isEmpty else { return "" }
        let res = run(ipconfigPath, ["getoption", iface, "router"], timeout: 3.0)
        return res.succeeded ? res.stdout : ""
    }

    static func hasIPv6DefaultRoute(excludingInterface: String = "") -> (gateway: String, interface: String)? {
        let res = run(routePath, ["-n", "get", "-inet6", "default"], timeout: 3.0)
        guard res.succeeded, let parsed = TetherParsing.parseRouteGet(res.stdout) else { return nil }
        if !excludingInterface.isEmpty && parsed.interface == excludingInterface {
            return nil
        }
        return parsed
    }

    /// In-process `sysctl` `NET_RT_DUMP` check for `0.0.0.0/1` and `128.0.0.0/1` via `router`.
    /// Eliminates spawning `/usr/sbin/netstat` (~1,800 fork/execs/hr while connected).
    static func hasIPv4SplitRoutes(via router: String) -> Bool {
        var targetAddr = in_addr()
        guard !router.isEmpty, inet_pton(AF_INET, router, &targetAddr) == 1 else { return false }

        var mib: [Int32] = [CTL_NET, PF_ROUTE, 0, AF_INET, NET_RT_DUMP, 0]
        var length = 0
        guard sysctl(&mib, UInt32(mib.count), nil, &length, nil, 0) == 0, length > 0 else {
            return false
        }

        // Add small headroom in case a route is added between size query and read.
        let capacity = length + 4_096
        var buffer = [UInt8](repeating: 0, count: capacity)
        var actual = capacity
        guard sysctl(&mib, UInt32(mib.count), &buffer, &actual, nil, 0) == 0, actual > 0 else {
            return false
        }

        let target = targetAddr.s_addr
        let lowDst: UInt32 = 0
        let highDst: UInt32 = inet_addr("128.0.0.0")
        let splitMask: UInt32 = inet_addr("128.0.0.0")

        var hasLow = false
        var hasHigh = false

        buffer.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var offset = 0
            while offset + MemoryLayout<rt_msghdr>.size <= actual {
                let rtm = base.advanced(by: offset).assumingMemoryBound(to: rt_msghdr.self).pointee
                let msgLen = Int(rtm.rtm_msglen)
                guard msgLen >= MemoryLayout<rt_msghdr>.size, offset + msgLen <= actual else { break }

                let addrs = rtm.rtm_addrs
                let needed = RTA_DST | RTA_GATEWAY | RTA_NETMASK
                if (addrs & needed) == needed && (rtm.rtm_flags & RTF_UP) != 0 {
                    var cursor = offset + MemoryLayout<rt_msghdr>.size
                    var dst: UInt32?
                    var gw: UInt32?
                    var mask: UInt32?

                    for bitIndex in 0..<RTAX_MAX {
                        let bit = Int32(1) << bitIndex
                        guard (addrs & bit) != 0 else { continue }
                        guard cursor + 2 <= offset + msgLen else { break }
                        let saLen = Int(base.load(fromByteOffset: cursor, as: UInt8.self))
                        let saFamily = base.load(fromByteOffset: cursor + 1, as: UInt8.self)
                        // Darwin NET_RT_DUMP rounds sockaddrs to 4 bytes (minimum 4 when sa_len == 0).
                        let step = saLen > 0 ? ((saLen + 3) & ~3) : 4
                        guard cursor + step <= offset + msgLen else { break }

                        // BSD routing sockets may truncate trailing zero bytes in RTA_NETMASK
                        // (e.g. `128.0.0.0` arrives with `sa_len = 5` and `sa_family = 0`).
                        var sin = sockaddr_in()
                        let copyLen = min(saLen, MemoryLayout<sockaddr_in>.size)
                        if copyLen > 4 {
                            withUnsafeMutableBytes(of: &sin) { dstBuf in
                                dstBuf.copyMemory(from: UnsafeRawBufferPointer(start: base.advanced(by: cursor), count: copyLen))
                            }
                        }

                        if bit == RTA_NETMASK {
                            if saLen == 0 || saFamily == 0 || saFamily == UInt8(AF_INET) {
                                mask = sin.sin_addr.s_addr
                            }
                        } else if saFamily == UInt8(AF_INET) {
                            if bit == RTA_DST { dst = sin.sin_addr.s_addr }
                            if bit == RTA_GATEWAY { gw = sin.sin_addr.s_addr }
                        }
                        cursor += step
                    }

                    if gw == target && mask == splitMask {
                        if dst == lowDst { hasLow = true }
                        if dst == highDst { hasHigh = true }
                        if hasLow && hasHigh { return }
                    }
                }
                offset += msgLen
            }
        }
        return hasLow && hasHigh
    }

    static func installIPv4SplitRoutes(via router: String) -> Bool {
        deleteIPv4SplitRoutes(via: "")
        for prefix in TetherConstants.splitIPv4Prefixes {
            let res = run(routePath, ["-n", "add", "-inet", prefix, router], timeout: 5.0)
            if !res.succeeded {
                deleteIPv4SplitRoutes(via: router)
                return false
            }
        }
        return true
    }

    static func deleteIPv4SplitRoutes(via router: String) {
        for prefix in TetherConstants.splitIPv4Prefixes {
            var args = ["-n", "delete", "-inet", prefix]
            if !router.isEmpty { args.append(router) }
            _ = run(routePath, args, timeout: 3.0)
        }
    }

    static func installIPv6SplitRoutes(via gateway: String, interface iface: String) -> Bool {
        deleteIPv6SplitRoutes(via: "")
        let target = gateway.contains("%") ? gateway : (gateway.hasPrefix("fe80:") ? "\(gateway)%\(iface)" : gateway)
        for prefix in TetherConstants.splitIPv6Prefixes {
            let res = run(routePath, ["-n", "add", "-inet6", prefix, target], timeout: 5.0)
            if !res.succeeded {
                deleteIPv6SplitRoutes(via: target)
                return false
            }
        }
        return true
    }

    static func deleteIPv6SplitRoutes(via gateway: String) {
        for prefix in TetherConstants.splitIPv6Prefixes {
            var args = ["-n", "delete", "-inet6", prefix]
            if !gateway.isEmpty { args.append(gateway) }
            _ = run(routePath, args, timeout: 3.0)
        }
    }

    static func networkServiceName(forInterface iface: String) -> String? {
        let res = run(networksetupPath, ["-listnetworkserviceorder"], timeout: 5.0)
        guard res.succeeded else { return nil }
        return TetherParsing.parseNetworkServiceName(from: res.stdout, forInterface: iface)
    }

    static func setIPv6Automatic(_ serviceName: String) {
        _ = run(networksetupPath, ["-setv6automatic", serviceName], timeout: 5.0)
    }

    static func setIPv6Off(_ serviceName: String) -> Bool {
        run(networksetupPath, ["-setv6off", serviceName], timeout: 5.0).succeeded
    }
}
