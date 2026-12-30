import CTetherKit
import Foundation
import TetherKitShared

private func cString<T>(_ value: T) -> String {
    withUnsafeBytes(of: value) { raw in
        let bytes = raw.prefix { $0 != 0 }
        return String(decoding: bytes, as: UTF8.self)
    }
}

final class SessionManager {
    private let cliVersion: String
    private let logger: LogWriter
    private let routeWatcher = RouteWatcher()

    private let lock = NSLock()
    // Protects `sessionHandle` across status reads vs `tk_session_destroy` to prevent UAF.
    // Safe against deadlock because libtetherkit's C API invokes no host callbacks.
    private let handleLock = NSLock()
    private var sessionHandle: OpaquePointer?
    private var state: SessionState = .stopped
    private var lastRunState: Int32 = Int32(TK_RUN_IDLE.rawValue)
    private var iface = ""
    private var ipAddress = ""
    private var router = ""
    private var ipv6Mode: IPv6Mode = .none
    private var ipv6Gateway = ""
    private var pausedIPv6Service = ""
    private var splitRoutesActive = false
    private var strictIPv4 = false
    private var startedAt: TimeInterval = 0
    private var errorCode = ""
    private var errorMessage = ""
    private var stoppingExplicitly = false
    private var isSelfHealing = false
    private var reconnectInFlight = false
    private var usingManagedService = false
    private var ignoreWatcherUntil: Date = .distantPast

    init(logger: LogWriter) {
        self.logger = logger
        tk_set_language(Int32(TK_LANGUAGE_ENGLISH.rawValue))
        // `launchd` redirects stderr straight to /var/log/tetherkit.log, so leave
        // in-memory log capture off to avoid writing every library line twice.
        tk_enable_log_capture(false)

        var ver = tk_version_info_t()
        tk_version(&ver)
        self.cliVersion = cString(ver.text)
    }

    deinit {
        _ = stop()
    }

    var isRunning: Bool {
        lock.lock()
        defer { lock.unlock() }
        return sessionHandle != nil
    }

    var isBusy: Bool {
        lock.lock()
        defer { lock.unlock() }
        return sessionHandle != nil || state == .starting
    }

    // MARK: - Status snapshot

    func statusSnapshot() -> DaemonStatus {
        lock.lock()
        var currentState = state
        var currentIface = iface
        let currentRouter = router
        let currentIPv6 = ipv6Mode
        let strict = strictIPv4
        let startTs = startedAt
        let errCode = errorCode
        let errMsg = errorMessage
        lock.unlock()

        handleLock.lock()
        let activeHandle = sessionHandle
        var rawRunState: Int32 = -1
        if let activeHandle {
            var snap = tk_session_status_t()
            if tk_session_status_get(activeHandle, &snap) == TK_OK {
                let sysIf = cString(snap.system_interface)
                if !sysIf.isEmpty { currentIface = sysIf }
                rawRunState = snap.run_state
            }
        }
        handleLock.unlock()

        if activeHandle != nil {
            if rawRunState == Int32(TK_RUN_RECONNECTING.rawValue) {
                currentState = .reconnecting
            } else if rawRunState == Int32(TK_RUN_FAILED.rawValue) {
                currentState = .error
            }
        }

        let liveIP: String
        let liveRoutes: Bool
        if activeHandle != nil && !currentIface.isEmpty {
            let queried = SystemTools.getIPv4Address(currentIface)
            liveIP = TetherParsing.isRoutableIPv4(queried) ? queried : ""
            liveRoutes = !liveIP.isEmpty && SystemTools.hasIPv4SplitRoutes(via: currentRouter)
            lock.lock()
            ipAddress = liveIP
            splitRoutesActive = liveRoutes
            lock.unlock()
        } else {
            liveIP = ""
            liveRoutes = false
        }

        return DaemonStatus(
            ok: currentState != .error,
            state: currentState,
            interfaceName: activeHandle != nil ? currentIface : "",
            ipAddress: liveIP,
            router: activeHandle != nil ? currentRouter : "",
            ipv6Mode: activeHandle != nil ? currentIPv6 : .none,
            splitRoutesActive: activeHandle != nil && liveRoutes,
            strictIPv4: strict,
            pid: activeHandle != nil ? getpid() : 0,
            cliVersion: cliVersion,
            startedAt: activeHandle != nil ? startTs : 0,
            errorCode: errCode,
            errorMessage: errMsg
        )
    }

    func start(strictIPv4: Bool) -> DaemonStatus {
        if isRunning {
            return statusSnapshot()
        }

        resetFieldsForStart(strictIPv4: strictIPv4)
        lock.lock()
        stoppingExplicitly = false
        state = .starting
        lock.unlock()

        // 1. Environment & orphan cleanup (zero-cost in-process C API + SCPreferences)
        ManagedNetworkService.remove(for: nil)
        var removedOrphans: Int = 0
        var orphanErr = tk_error_t()
        if tk_cleanup_orphan_interfaces(&removedOrphans, &orphanErr) == TK_OK && removedOrphans > 0 {
            logger.log("Cleaned up \(removedOrphans) orphan feth interface(s)")
        }

        var env = tk_environment_t()
        _ = tk_check_environment(&env)
        if !env.sysctls_ok {
            let detail = cString(env.sysctl_detail)
            let msg = detail.isEmpty ? "System feth sysctl configuration is invalid." : detail
            logger.log("Environment check failed: \(msg)")
            recordError(code: "env_invalid", message: msg)
            return DaemonStatus.failure(code: "env_invalid", message: msg, cliVersion: cliVersion)
        }

        // 2. Single-source-of-truth device preflight
        var deviceCount: Int = 0
        var listErr = tk_error_t()
        _ = tk_list_devices(nil, 0, &deviceCount, false, &listErr)
        if deviceCount == 0 {
            let msg = "No USB-tethered Android device found. Enable USB Tethering on your phone."
            logger.log("Preflight failed: \(msg)")
            recordError(code: "no_device", message: msg)
            return DaemonStatus.failure(code: "no_device", message: msg, cliVersion: cliVersion)
        }

        // 3. Create & start libtetherkit session
        var config = tk_session_config_t()
        tk_session_config_init(&config)
        config.tx_transfer_count = 16
        var err = tk_error_t()
        guard let handle = tk_session_create(&config, &err) else {
            let msg = cString(err.message)
            logger.log("tk_session_create failed: \(msg)")
            recordError(code: "create_failed", message: msg.isEmpty ? "Failed to create TetherKit session." : msg)
            return DaemonStatus.failure(code: "create_failed", message: msg, cliVersion: cliVersion)
        }

        if tk_session_start(handle, &err) != TK_OK {
            let msg = cString(err.message)
            tk_session_destroy(handle)
            logger.log("tk_session_start failed: \(msg)")
            recordError(code: "start_failed", message: msg.isEmpty ? "Failed to start TetherKit session." : msg)
            return DaemonStatus.failure(code: "start_failed", message: msg, cliVersion: cliVersion)
        }

        handleLock.lock()
        lock.lock()
        sessionHandle = handle
        lastRunState = Int32(TK_RUN_STARTING.rawValue)
        lock.unlock()
        handleLock.unlock()

        logger.log("libtetherkit session started (\(cliVersion), strictIPv4=\(strictIPv4))")

        // 4. Wait up to 15s for TK_RUN_RUNNING + system_interface (fail fast on unplug or Cancel)
        let deadline = Date().addingTimeInterval(15.0)
        var detectedIface = ""
        var fatalCode = "startup_failed"
        var fatalMessage = ""

        while Date() < deadline {
            lock.lock()
            let cancelled = stoppingExplicitly
            lock.unlock()
            if cancelled {
                return stop()
            }

            handleLock.lock()
            var snap = tk_session_status_t()
            let gotStatus = (sessionHandle != nil) && (tk_session_status_get(handle, &snap) == TK_OK)
            handleLock.unlock()

            if gotStatus {
                let sysIf = cString(snap.system_interface)
                if snap.run_state == Int32(TK_RUN_RUNNING.rawValue) && !sysIf.isEmpty {
                    detectedIface = sysIf
                    break
                }
                if snap.run_state == Int32(TK_RUN_RECONNECTING.rawValue) {
                    fatalCode = "device_unplugged"
                    fatalMessage = "Phone was unplugged while connecting."
                    break
                }
                if snap.run_state == Int32(TK_RUN_FAILED.rawValue) {
                    fatalMessage = cString(snap.fatal)
                    break
                }
            }
            usleep(150_000)
        }

        guard !detectedIface.isEmpty else {
            let msg = fatalMessage.isEmpty ? "Timed out waiting for USB tether interface." : fatalMessage
            logger.log("Startup failed: \(msg)")
            _ = stop()
            recordError(code: fatalCode, message: msg)
            return DaemonStatus.failure(code: fatalCode, message: msg, cliVersion: cliVersion)
        }

        lock.lock()
        iface = detectedIface
        lock.unlock()

        // 5. Configure DHCP + IPv4 split routes + smart IPv6 (we own routing; never touch `default`)
        if let netErr = configureNetwork(interfaceName: detectedIface, strictIPv4: strictIPv4, isReconnect: false) {
            lock.lock()
            let wasCancelled = stoppingExplicitly
            lock.unlock()
            if wasCancelled {
                logger.log("Connect canceled cleanly during network setup")
                return stop()
            }
            logger.log("Network config failed: \(netErr.message)")
            _ = stop()
            recordError(code: netErr.code, message: netErr.message)
            return DaemonStatus.failure(code: netErr.code, message: netErr.message, cliVersion: cliVersion)
        }

        lock.lock()
        if stoppingExplicitly {
            lock.unlock()
            return stop()
        }
        state = .connected
        lastRunState = Int32(TK_RUN_RUNNING.rawValue)
        startedAt = Date().timeIntervalSince1970
        errorCode = ""
        errorMessage = ""
        lock.unlock()

        // 6. Start instant SCDynamicStore + PF_ROUTE watcher (250ms debounce)
        routeWatcher.start { [weak self] in
            self?.checkHealthAndSelfHeal()
        }

        return statusSnapshot()
    }

    func stop() -> DaemonStatus {
        routeWatcher.stop()

        lock.lock()
        stoppingExplicitly = true
        lock.unlock()

        teardownNetwork(clearInterface: true)

        handleLock.lock()
        lock.lock()
        let handle = sessionHandle
        sessionHandle = nil
        lock.unlock()
        if let handle {
            logger.log("Stopping libtetherkit session")
            _ = tk_session_stop(handle)
            tk_session_destroy(handle)
        }
        handleLock.unlock()

        lock.lock()
        state = .stopped
        lastRunState = Int32(TK_RUN_STOPPED.rawValue)
        iface = ""
        ipAddress = ""
        router = ""
        ipv6Mode = .none
        ipv6Gateway = ""
        splitRoutesActive = false
        startedAt = 0
        errorCode = ""
        errorMessage = ""
        lock.unlock()

        return statusSnapshot()
    }

    /// Called periodically by main loop (~250ms) to drain logs and handle typed state transitions.
    /// Returns true if the session failed fatally and the daemon should shut down.
    func pollSessionTransitions() -> Bool {
        lock.lock()
        if stoppingExplicitly {
            lock.unlock()
            return false
        }
        let prev = lastRunState
        let currentIface = iface
        let strict = strictIPv4
        let inReconnect = reconnectInFlight
        lock.unlock()

        handleLock.lock()
        var snap = tk_session_status_t()
        let gotStatus = (sessionHandle != nil) && (tk_session_status_get(sessionHandle!, &snap) == TK_OK)
        handleLock.unlock()
        guard gotStatus else { return false }
        let next = snap.run_state

        if next == Int32(TK_RUN_RECONNECTING.rawValue) && prev != next {
            logger.log("libtetherkit entered TK_RUN_RECONNECTING — releasing split routes & restoring IPv6")
            lock.lock()
            lastRunState = next
            state = .reconnecting
            lock.unlock()
            teardownNetwork(clearInterface: false)
        } else if next == Int32(TK_RUN_RUNNING.rawValue) && prev == Int32(TK_RUN_RECONNECTING.rawValue) && !inReconnect {
            logger.log("libtetherkit reconnected (TK_RUN_RUNNING) — re-applying DHCP & split routes")
            lock.lock()
            reconnectInFlight = true
            lock.unlock()
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                guard let self else { return }
                let targetIface = currentIface.isEmpty ? cString(snap.system_interface) : currentIface
                let err = self.configureNetwork(interfaceName: targetIface, strictIPv4: strict, isReconnect: true)
                self.lock.lock()
                self.reconnectInFlight = false
                if err == nil && !self.stoppingExplicitly {
                    self.lastRunState = Int32(TK_RUN_RUNNING.rawValue)
                    self.state = .connected
                }
                self.lock.unlock()
            }
        } else if next == Int32(TK_RUN_FAILED.rawValue) {
            let reason = cString(snap.fatal)
            let msg = reason.isEmpty ? "USB tether session failed." : reason
            logger.log("libtetherkit fatal: \(msg)")
            _ = stop()
            recordError(code: "session_failed", message: msg)
            return true
        }

        return false
    }

    func checkHealthAndSelfHeal() {
        lock.lock()
        let suppressed = Date() < ignoreWatcherUntil
        let shouldCheck = (!suppressed && state == .connected && !iface.isEmpty && !isSelfHealing && !stoppingExplicitly)
        let currentIface = iface
        let currentRouter = router
        let strict = strictIPv4
        if shouldCheck { isSelfHealing = true }
        lock.unlock()
        guard shouldCheck else { return }

        defer {
            lock.lock()
            isSelfHealing = false
            lock.unlock()
        }

        // Bail out immediately if USB already disconnected or session is reconnecting.
        guard isSessionRunStateRunning() else { return }

        let liveIP = SystemTools.getIPv4Address(currentIface)
        let ipOK = SystemTools.isInterfaceUp(currentIface) && TetherParsing.isRoutableIPv4(liveIP)
        let routesOK = ipOK && SystemTools.hasIPv4SplitRoutes(via: currentRouter)
        if ipOK && routesOK { return }

        logger.log("RouteWatcher: \(currentIface) lost \(ipOK ? "split routes" : "IPv4 lease/UP"); self-healing…")
        if let err = configureNetwork(interfaceName: currentIface, strictIPv4: strict, isReconnect: true) {
            logger.log("RouteWatcher self-heal failed: \(err.message)")
        }
    }

    // MARK: - Internal helpers

    private func resetFieldsForStart(strictIPv4: Bool) {
        lock.lock()
        defer { lock.unlock() }
        iface = ""
        ipAddress = ""
        router = ""
        ipv6Mode = .none
        ipv6Gateway = ""
        pausedIPv6Service = ""
        splitRoutesActive = false
        usingManagedService = false
        ignoreWatcherUntil = .distantPast
        self.strictIPv4 = strictIPv4
        startedAt = 0
        errorCode = ""
        errorMessage = ""
    }

    private func isSessionRunStateRunning() -> Bool {
        handleLock.lock()
        defer { handleLock.unlock() }
        guard let handle = sessionHandle else { return false }
        var snap = tk_session_status_t()
        guard tk_session_status_get(handle, &snap) == TK_OK else { return false }
        return snap.run_state == Int32(TK_RUN_RUNNING.rawValue)
    }

    private func recordError(code: String, message: String) {
        lock.lock()
        defer { lock.unlock() }
        state = .error
        errorCode = code
        errorMessage = message
    }

    private func configureNetwork(interfaceName: String, strictIPv4: Bool, isReconnect: Bool) -> (code: String, message: String)? {
        var ip = SystemTools.getIPv4Address(interfaceName)
        let reuseLease = isReconnect && SystemTools.isInterfaceUp(interfaceName) && TetherParsing.isRoutableIPv4(ip)

        if !reuseLease {
            lock.lock()
            let alreadyManaged = usingManagedService
            ignoreWatcherUntil = Date().addingTimeInterval(0.5)
            lock.unlock()

            if !isReconnect && !alreadyManaged {
                if ManagedNetworkService.registerDHCP(for: interfaceName) {
                    lock.lock()
                    usingManagedService = true
                    lock.unlock()
                    logger.log("Registered SCPreferences DHCP service TetherKit (\(interfaceName))")
                } else {
                    logger.log("SCPreferences service registration unavailable; falling back to ipconfig set DHCP")
                    let dhcp = SystemTools.run(SystemTools.ipconfigPath, ["set", interfaceName, "DHCP"], timeout: 10.0)
                    if !dhcp.succeeded {
                        return ("dhcp_failed", "Failed to start DHCP on \(interfaceName): \(dhcp.combined)")
                    }
                }
            } else if !alreadyManaged {
                let dhcp = SystemTools.run(SystemTools.ipconfigPath, ["set", interfaceName, "DHCP"], timeout: 10.0)
                if !dhcp.succeeded {
                    return ("dhcp_failed", "Failed to start DHCP on \(interfaceName): \(dhcp.combined)")
                }
            }

            ip = ""
            for attempt in 0..<48 {
                lock.lock()
                let cancelled = stoppingExplicitly
                lock.unlock()
                if cancelled || !isRunning {
                    return ("canceled", cancelled ? "Connection canceled." : "Phone disconnected during DHCP setup.")
                }
                if !isSessionRunStateRunning() {
                    return ("device_unplugged", "Phone was unplugged while connecting.")
                }
                if attempt == 20 {
                    logger.log("No DHCP reply yet on \(interfaceName); retrying ipconfig set DHCP")
                    _ = SystemTools.run(SystemTools.ipconfigPath, ["set", interfaceName, "DHCP"], timeout: 10.0)
                }
                let candidate = SystemTools.getIPv4Address(interfaceName)
                if TetherParsing.isRoutableIPv4(candidate) {
                    ip = candidate
                    break
                }
                usleep(250_000)
            }

            guard !ip.isEmpty else {
                return ("dhcp_timeout", "Timed out waiting for a DHCP IP address from your phone.")
            }
        } else {
            logger.log("Reusing live DHCP lease \(ip) on \(interfaceName)")
        }

        let gw = SystemTools.getDHCPRouter(interfaceName)
        guard !gw.isEmpty else {
            return ("no_router", "DHCP lease on \(interfaceName) did not provide a gateway address.")
        }

        lock.lock()
        let cancelledBeforeRoutes = stoppingExplicitly
        lock.unlock()
        if cancelledBeforeRoutes || !isRunning {
            return ("driver_exited", "Connection canceled.")
        }

        lock.lock()
        ignoreWatcherUntil = Date().addingTimeInterval(0.5)
        lock.unlock()
        if !SystemTools.installIPv4SplitRoutes(via: gw) {
            return ("route_failed", "Failed to install IPv4 split routes via \(gw).")
        }

        var mode: IPv6Mode = .none
        var activeV6GW = ""
        var pausedService = ""

        if let existingV6 = SystemTools.hasIPv6DefaultRoute(excludingInterface: interfaceName) {
            let fethV6 = SystemTools.getGlobalIPv6Address(interfaceName)
            if !fethV6.isEmpty, let fethV6Route = SystemTools.hasIPv6DefaultRoute(), fethV6Route.interface == interfaceName {
                if SystemTools.installIPv6SplitRoutes(via: fethV6Route.gateway, interface: interfaceName) {
                    mode = .routed
                    activeV6GW = fethV6Route.gateway
                    logger.log("IPv6 split routes active via \(fethV6Route.gateway) (\(interfaceName))")
                } else {
                    mode = .bypassed
                }
            } else if strictIPv4, let service = SystemTools.networkServiceName(forInterface: existingV6.interface) {
                lock.lock()
                let cancelledBeforeV6 = stoppingExplicitly
                lock.unlock()
                if !cancelledBeforeV6 && SystemTools.setIPv6Off(service) {
                    mode = .paused
                    pausedService = service
                    logger.log("Strict IPv4: paused IPv6 on \(service) (\(existingV6.interface))")
                } else {
                    mode = .bypassed
                }
            } else {
                mode = .bypassed
                logger.log("Note: IPv6 remains on \(existingV6.interface) (phone is IPv4-only)")
            }
        }

        lock.lock()
        let cancelledAfterConfig = stoppingExplicitly
        if !cancelledAfterConfig {
            ipAddress = ip
            router = gw
            splitRoutesActive = true
            ipv6Mode = mode
            ipv6Gateway = activeV6GW
            pausedIPv6Service = pausedService
        }
        lock.unlock()

        if cancelledAfterConfig {
            SystemTools.deleteIPv4SplitRoutes(via: gw)
            if mode == .routed { SystemTools.deleteIPv6SplitRoutes(via: activeV6GW) }
            if !pausedService.isEmpty { SystemTools.setIPv6Automatic(pausedService) }
            return ("driver_exited", "Connection canceled.")
        }

        logger.log("Connected \(interfaceName) IP=\(ip) Gateway=\(gw) IPv6=\(mode.rawValue) (split routes active; default untouched)")
        return nil
    }

    private func teardownNetwork(clearInterface: Bool) {
        lock.lock()
        let hadSplitRoutes = splitRoutesActive
        let currentRouter = router
        let currentIface = iface
        let currentV6GW = ipv6Gateway
        let currentV6Mode = ipv6Mode
        let pausedService = pausedIPv6Service

        splitRoutesActive = false
        ipv6Gateway = ""
        ipv6Mode = .none
        pausedIPv6Service = ""
        if clearInterface {
            usingManagedService = false
            ipAddress = ""
            router = ""
        }
        lock.unlock()

        if hadSplitRoutes {
            logger.log("Removing IPv4 split routes")
            SystemTools.deleteIPv4SplitRoutes(via: currentRouter)
        }
        if currentV6Mode == .routed {
            logger.log("Removing IPv6 split routes")
            SystemTools.deleteIPv6SplitRoutes(via: currentV6GW)
        }
        if !pausedService.isEmpty {
            logger.log("Restoring IPv6 on \(pausedService)")
            SystemTools.setIPv6Automatic(pausedService)
        }
        if clearInterface && !currentIface.isEmpty {
            ManagedNetworkService.remove(for: currentIface)
            if SystemTools.interfaceExists(currentIface) {
                logger.log("Clearing IP configuration on \(currentIface)")
                _ = SystemTools.run(SystemTools.ipconfigPath, ["set", currentIface, "NONE"], timeout: 5.0)
            }
        }
    }
}
