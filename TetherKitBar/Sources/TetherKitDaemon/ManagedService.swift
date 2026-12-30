import Foundation
import SystemConfiguration

// SPI present since macOS 10.5: builds an SCNetworkInterface for a virtual BSD
// interface (like `feth0`) that has no IOKit node. Used by upstream PR #4 so
// NetworkExtension VPNs recognize feth as a real Setup: network service.
@_silgen_name("_SCNetworkInterfaceCreateWithBSDName")
private func _SCNetworkInterfaceCreateWithBSDName(
    _ allocator: CFAllocator?,
    _ bsdName: CFString,
    _ options: UInt32
) -> SCNetworkInterface?

enum ManagedNetworkService {
    private static let namePrefix = "TetherKit ("
    private static let ownerTag = "com.tetherkit.daemon"

    private static func serviceName(for iface: String) -> String {
        "\(namePrefix)\(iface))"
    }

    private static func isOwnedService(_ service: SCNetworkService, matchingInterface iface: String? = nil) -> Bool {
        let name = (SCNetworkServiceGetName(service) as String?) ?? ""
        guard name.hasPrefix(namePrefix) else { return false }
        if let iface {
            return name == serviceName(for: iface)
        }
        return true
    }

    private static func withLockedPrefs(_ body: (SCPreferences, SCNetworkSet) -> Bool) -> Bool {
        guard let prefs = SCPreferencesCreate(nil, ownerTag as CFString, nil),
              SCPreferencesLock(prefs, true) else {
            return false
        }
        defer { SCPreferencesUnlock(prefs) }
        guard let netSet = SCNetworkSetCopyCurrent(prefs) else {
            return false
        }
        guard body(prefs, netSet) else {
            return false
        }
        return SCPreferencesCommitChanges(prefs) && SCPreferencesApplyChanges(prefs)
    }

    private static func removeMatching(in prefs: SCPreferences, from netSet: SCNetworkSet, iface: String?) -> Bool {
        guard let services = SCNetworkServiceCopyAll(prefs) as? [SCNetworkService] else {
            return false
        }
        var removed = false
        for svc in services where isOwnedService(svc, matchingInterface: iface) {
            SCNetworkSetRemoveService(netSet, svc)
            SCNetworkServiceRemove(svc)
            removed = true
        }
        return removed
    }

    /// Registers a tagged DHCP `SCNetworkService` for `fethN` so `nw_path` and
    /// NetworkExtension VPN providers see it as a real system service.
    @discardableResult
    static func registerDHCP(for iface: String) -> Bool {
        withLockedPrefs { prefs, netSet in
            _ = removeMatching(in: prefs, from: netSet, iface: iface)

            guard let scIface = _SCNetworkInterfaceCreateWithBSDName(nil, iface as CFString, 0),
                  let service = SCNetworkServiceCreate(prefs, scIface) else {
                return false
            }

            SCNetworkServiceSetName(service, serviceName(for: iface) as CFString)
            guard SCNetworkServiceEstablishDefaultConfiguration(service),
                  let ipv4 = SCNetworkServiceCopyProtocol(service, kSCNetworkProtocolTypeIPv4) else {
                return false
            }

            let config = [kSCPropNetIPv4ConfigMethod as String: kSCValNetIPv4ConfigMethodDHCP as String] as CFDictionary
            return SCNetworkProtocolSetConfiguration(ipv4, config) && SCNetworkSetAddService(netSet, service)
        }
    }

    /// Removes our tagged service for `iface` (or all orphaned TetherKit services when `iface == nil`).
    static func remove(for iface: String? = nil) {
        _ = withLockedPrefs { prefs, netSet in
            removeMatching(in: prefs, from: netSet, iface: iface)
        }
    }
}
