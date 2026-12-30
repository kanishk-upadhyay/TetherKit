import Foundation

public enum TetherConstants {
    public static let daemonLabel = "com.tetherkit.daemon"
    public static let socketName = "TetherKitSocket"
    public static let socketPath = "/var/run/tetherkit.sock"
    public static let daemonInstallPath = "/usr/local/libexec/tetherkit-daemon"
    public static let plistPath = "/Library/LaunchDaemons/com.tetherkit.daemon.plist"
    public static let logPath = "/var/log/tetherkit.log"
    public static let ctlInstallPath = "/usr/local/bin/tetherkit-ctl"
    public static let appBundleID = "com.tetherkit.bar"
    public static let maxLogBytes: UInt64 = 5 * 1024 * 1024
    public static let splitIPv4Prefixes = ["0.0.0.0/1", "128.0.0.0/1"]
    public static let splitIPv6Prefixes = ["::/1", "8000::/1"]
}

/// Strictly fixed literal commands accepted by tetherkit-daemon.
/// No arbitrary flags or paths are ever accepted from clients.
public enum DaemonCommand: String, CaseIterable, Sendable {
    case start = "start"
    case startStrict = "start-strict"
    case stop = "stop"
    case status = "status"
}

public enum SessionState: String, Codable, Sendable {
    case stopped
    case starting
    case connected
    case reconnecting
    case error
}

public enum IPv6Mode: String, Codable, Sendable {
    case none
    case routed
    case paused
    case bypassed
}

public struct DaemonStatus: Codable, Equatable, Sendable {
    public var ok: Bool
    public var state: SessionState
    public var interfaceName: String
    public var ipAddress: String
    public var router: String
    public var ipv6Mode: IPv6Mode
    public var splitRoutesActive: Bool
    public var strictIPv4: Bool
    public var pid: Int32
    public var cliVersion: String
    public var startedAt: TimeInterval
    public var errorCode: String
    public var errorMessage: String

    public init(
        ok: Bool = true,
        state: SessionState = .stopped,
        interfaceName: String = "",
        ipAddress: String = "",
        router: String = "",
        ipv6Mode: IPv6Mode = .none,
        splitRoutesActive: Bool = false,
        strictIPv4: Bool = false,
        pid: Int32 = 0,
        cliVersion: String = "",
        startedAt: TimeInterval = 0,
        errorCode: String = "",
        errorMessage: String = ""
    ) {
        self.ok = ok
        self.state = state
        self.interfaceName = interfaceName
        self.ipAddress = ipAddress
        self.router = router
        self.ipv6Mode = ipv6Mode
        self.splitRoutesActive = splitRoutesActive
        self.strictIPv4 = strictIPv4
        self.pid = pid
        self.cliVersion = cliVersion
        self.startedAt = startedAt
        self.errorCode = errorCode
        self.errorMessage = errorMessage
    }

    public static func failure(code: String, message: String, cliVersion: String = "") -> DaemonStatus {
        DaemonStatus(
            ok: false,
            state: .error,
            cliVersion: cliVersion,
            errorCode: code,
            errorMessage: message
        )
    }

    public func encodedJSONLine() -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        var data = (try? encoder.encode(self)) ?? Data("{\"ok\":false,\"state\":\"error\",\"errorCode\":\"encode_failed\"}".utf8)
        data.append(0x0A)
        return data
    }

    public static func decode(from data: Data) throws -> DaemonStatus {
        try JSONDecoder().decode(DaemonStatus.self, from: data)
    }
}
