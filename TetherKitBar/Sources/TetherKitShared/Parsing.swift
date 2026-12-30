import Foundation

public struct RNDISDeviceInfo: Equatable, Hashable, Sendable {
    public let registryID: UInt64
    public let vidPid: String

    public init(registryID: UInt64, vidPid: String) {
        self.registryID = registryID
        self.vidPid = vidPid
    }
}

public enum TetherParsing {
    private static let serviceOrderRegex = try! NSRegularExpression(pattern: #"\(Hardware Port:\s*([^,]+),\s*Device:\s*([^)]+)\)"#)

    /// Matches the 4 known RNDIS control interface `(class, subclass, protocol)` tuples
    /// from TetherKit's `include/tetherkit/rndis/protocol.h`.
    public static func isRndisControlSignature(interfaceClass: Int, subClass: Int, protocol ifaceProtocol: Int) -> Bool {
        switch (interfaceClass, subClass, ifaceProtocol) {
        case (0xE0, 0x01, 0x03), // Wireless Controller / RF / RNDIS (Android USB Tethering)
             (0x02, 0x02, 0xFF), // Microsoft RNDIS (CDC ACM / vendor-specific)
             (0xEF, 0x01, 0x01), // ActiveSync RNDIS
             (0xEF, 0x04, 0x01): // Novatel / Verizon RNDIS
            return true
        default:
            return false
        }
    }

    /// Returns true only for routable IPv4 addresses: rejects empty, link-local
    /// `169.254.0.0/16`, and RFC 7335 `192.0.0.0/29` (transient Android 464XLAT leases).
    public static func isRoutableIPv4(_ address: String) -> Bool {
        let trimmed = address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.hasPrefix("169.254.") else { return false }
        let parts = trimmed.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return false }
        var octets: [Int] = []
        octets.reserveCapacity(4)
        for part in parts {
            guard let octet = Int(part), octet >= 0, octet <= 255 else { return false }
            octets.append(octet)
        }
        if octets[0] == 192 && octets[1] == 0 && octets[2] == 0 && octets[3] <= 7 {
            return false
        }
        return true
    }

    /// Returns true for non-link-local, non-loopback IPv6 addresses (e.g. `2xxx::/3` global unicast).
    public static func isGlobalIPv6(_ address: String) -> Bool {
        let trimmed = address.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmed.isEmpty,
              !trimmed.hasPrefix("fe80:"),
              !trimmed.hasPrefix("fc"),
              !trimmed.hasPrefix("fd"),
              trimmed != "::",
              trimmed != "::1" else {
            return false
        }
        return trimmed.contains(":")
    }

    /// Maps a BSD interface name (e.g. `en0`) to its macOS Network Service name (e.g. `Wi-Fi`)
    /// from `networksetup -listnetworkserviceorder`.
    public static func parseNetworkServiceName(from output: String, forInterface iface: String) -> String? {
        for line in output.split(whereSeparator: \.isNewline) {
            let s = String(line)
            let range = NSRange(s.startIndex..., in: s)
            guard let match = serviceOrderRegex.firstMatch(in: s, range: range),
                  let portR = Range(match.range(at: 1), in: s),
                  let devR = Range(match.range(at: 2), in: s) else {
                continue
            }
            if String(s[devR]).trimmingCharacters(in: .whitespaces) == iface {
                return String(s[portR]).trimmingCharacters(in: .whitespaces)
            }
        }
        return nil
    }

    /// Extracts gateway and interface from `route -n get -inet6 default` or `route -n get default`.
    public static func parseRouteGet(_ output: String) -> (gateway: String, interface: String)? {
        var gateway = ""
        var iface = ""
        for raw in output.split(whereSeparator: \.isNewline) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("gateway:") {
                gateway = line.dropFirst("gateway:".count).trimmingCharacters(in: .whitespaces)
            } else if line.hasPrefix("interface:") {
                iface = line.dropFirst("interface:".count).trimmingCharacters(in: .whitespaces)
            }
        }
        guard !iface.isEmpty else { return nil }
        return (gateway, iface)
    }

    /// Parses a single-line command sent over the daemon UNIX socket.
    public static func parseCommand(_ raw: String) -> DaemonCommand? {
        DaemonCommand(rawValue: raw.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    // MARK: - Formatting helpers

    public static func formatSpeed(_ bytesPerSec: UInt64, compact: Bool) -> String {
        if compact {
            if bytesPerSec == 0 { return "0K" }
            if bytesPerSec < 1_024 { return "\(bytesPerSec)B" }
            if bytesPerSec < 1_048_576 { return "\(bytesPerSec / 1_024)K" }
            if bytesPerSec < 1_073_741_824 {
                return String(format: "%.1fM", Double(bytesPerSec) / 1_048_576.0)
            }
            return String(format: "%.1fG", Double(bytesPerSec) / 1_073_741_824.0)
        } else {
            if bytesPerSec == 0 { return "0 KB/s" }
            if bytesPerSec < 1_024 { return "\(bytesPerSec) B/s" }
            if bytesPerSec < 1_048_576 { return "\(bytesPerSec / 1_024) KB/s" }
            if bytesPerSec < 1_073_741_824 {
                return String(format: "%.1f MB/s", Double(bytesPerSec) / 1_048_576.0)
            }
            return String(format: "%.2f GB/s", Double(bytesPerSec) / 1_073_741_824.0)
        }
    }

    public static func formatTotalBytes(_ bytes: UInt64) -> String {
        if bytes < 1_024 { return "\(bytes) B" }
        if bytes < 1_048_576 { return String(format: "%.1f KB", Double(bytes) / 1_024.0) }
        if bytes < 1_073_741_824 { return String(format: "%.1f MB", Double(bytes) / 1_048_576.0) }
        return String(format: "%.2f GB", Double(bytes) / 1_073_741_824.0)
    }

    public static func formatDuration(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds))
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        if h > 0 { return String(format: "%dh %02dm", h, m) }
        if m > 0 { return String(format: "%dm %02ds", m, s) }
        return "\(s)s"
    }
}
