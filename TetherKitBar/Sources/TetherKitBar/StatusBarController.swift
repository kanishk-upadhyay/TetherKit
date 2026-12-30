import AppKit
import Foundation
import TetherKitShared

enum SpeedDisplayMode: String {
    case full
    case compact
    case twoLine
    case hidden
}

enum ActionPhase {
    case idle
    case connecting
    case stopping
}

enum UIState {
    case notInstalled
    case noDevice
    case ready(device: RNDISDeviceInfo)
    case connecting
    case connected(DaemonStatus)
    case reconnecting
    case error(message: String)
}

@MainActor
final class StatusBarController: NSObject, NSMenuDelegate {
    private var statusItem: NSStatusItem!
    private let menu = NSMenu()

    private let daemonClient = DaemonClient()
    private let networkMonitor = NetworkMonitor()
    private let usbMonitor = USBMonitor()

    private var timer: Timer?
    private var isMenuOpen = false
    private var actionPhase: ActionPhase = .idle
    private var connectGeneration: UInt64 = 0
    private var isScreenAsleep = false
    private var isSystemSleeping = false
    private var suppressedAutoConnectUntilDetach = false
    private var lastStatus = DaemonStatus()
    private var uiState: UIState = .noDevice

    private var sessionRxBytes: UInt64 = 0
    private var sessionTxBytes: UInt64 = 0
    private var currentDownSpeed: UInt64 = 0
    private var currentUpSpeed: UInt64 = 0
    private var hasNetwork = false
    private var lastIconKind = ""
    private var tickCounter = 0

    // Preferences
    private let speedModeKey = "SpeedDisplayMode"
    private let strictIPv4Key = "StrictIPv4PauseWiFiIPv6"
    private let autoConnectKey = "AutoConnectOnPlugIn"

    private var speedMode: SpeedDisplayMode {
        get { SpeedDisplayMode(rawValue: UserDefaults.standard.string(forKey: speedModeKey) ?? "full") ?? .full }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: speedModeKey) }
    }

    private var strictIPv4: Bool {
        get { UserDefaults.standard.bool(forKey: strictIPv4Key) }
        set { UserDefaults.standard.set(newValue, forKey: strictIPv4Key) }
    }

    private var autoConnectOnPlugIn: Bool {
        get { UserDefaults.standard.bool(forKey: autoConnectKey) }
        set { UserDefaults.standard.set(newValue, forKey: autoConnectKey) }
    }

    // Menu Items
    private let statusHeaderItem = NSMenuItem(title: "Checking…", action: nil, keyEquivalent: "")
    private let subStatusItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    private let actionItem = NSMenuItem(title: "Connect", action: #selector(handlePrimaryAction), keyEquivalent: "")
    private let autoConnectItem = NSMenuItem(title: "Auto-Connect on Plug-In", action: #selector(toggleAutoConnect), keyEquivalent: "")
    private let strictIPv4Item = NSMenuItem(title: "Route All Traffic (Pause Wi-Fi IPv6)", action: #selector(toggleStrictIPv4), keyEquivalent: "")
    private let launchAtLoginItem = NSMenuItem(title: "Launch at Login", action: #selector(toggleLaunchAtLogin), keyEquivalent: "")

    // Speed submenu
    private let speedFullItem = NSMenuItem(title: "Full (↓ 1.2 MB/s ↑ 120 KB/s)", action: #selector(selectSpeedFull), keyEquivalent: "")
    private let speedCompactItem = NSMenuItem(title: "Compact (↓1.2M ↑120K)", action: #selector(selectSpeedCompact), keyEquivalent: "")
    private let speedTwoLineItem = NSMenuItem(title: "Two-Line Fixed Width (↑/↓)", action: #selector(selectSpeedTwoLine), keyEquivalent: "")
    private let speedHiddenItem = NSMenuItem(title: "Hidden (Icon Only)", action: #selector(selectSpeedHidden), keyEquivalent: "")

    // Details submenu
    private let detailIfaceItem = NSMenuItem(title: "Interface: —", action: nil, keyEquivalent: "")
    private let detailIPItem = NSMenuItem(title: "IP: —", action: nil, keyEquivalent: "")
    private let detailRouterItem = NSMenuItem(title: "Router: —", action: nil, keyEquivalent: "")
    private let detailIPv6Item = NSMenuItem(title: "IPv6: —", action: nil, keyEquivalent: "")
    private let detailCLIItem = NSMenuItem(title: "Driver: —", action: nil, keyEquivalent: "")
    private let copyIPItem = NSMenuItem(title: "Copy IP Address", action: #selector(copyIPAddress), keyEquivalent: "")

    func start() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = statusItem.button {
            button.font = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium)
            button.imagePosition = speedMode == .hidden ? .imageOnly : .imageLeading
            button.title = speedMode == .hidden ? "" : " ↓ 0 KB/s ↑ 0 KB/s"
        }

        buildMenu()
        registerPowerObservers()
        startUSBWatcher()
        Task { await refreshState() }
        syncTimerState()
    }

    /// Starts or invalidates the 1s timer so idle + hidden / sleep produces literally 0 wakeups/hr.
    private func syncTimerState() {
        let activeSession = (lastStatus.state == .connected || lastStatus.state == .reconnecting || lastStatus.state == .starting)
        let shouldRun = !isScreenAsleep && !isSystemSleeping && (speedMode != .hidden || activeSession || isMenuOpen)

        if shouldRun && timer == nil {
            let t = Timer(timeInterval: 1.0, target: self, selector: #selector(onTick), userInfo: nil, repeats: true)
            t.tolerance = 0.2
            RunLoop.main.add(t, forMode: .common)
            timer = t
        } else if !shouldRun, let t = timer {
            t.invalidate()
            timer = nil
        }
    }

    private func registerPowerObservers() {
        let nc = NSWorkspace.shared.notificationCenter
        nc.addObserver(forName: NSWorkspace.screensDidSleepNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                self?.isScreenAsleep = true
                self?.syncTimerState()
            }
        }
        nc.addObserver(forName: NSWorkspace.screensDidWakeNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                self?.isScreenAsleep = false
                self?.networkMonitor.resetBaseline()
                self?.syncTimerState()
            }
        }
        nc.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                self?.isSystemSleeping = true
                self?.syncTimerState()
            }
        }
        nc.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                self?.isSystemSleeping = false
                self?.networkMonitor.resetBaseline()
                self?.syncTimerState()
                await self?.refreshState()
            }
        }
    }

    private func startUSBWatcher() {
        usbMonitor.start(
            onAttach: { [weak self] dev in
                Task { @MainActor in
                    guard let self else { return }
                    if self.lastStatus.state == .stopped && self.actionPhase == .idle {
                        self.uiState = self.daemonClient.isDaemonInstalled ? .ready(device: dev) : .notInstalled
                        self.updateStatusButton()
                        if self.isMenuOpen { self.updateMenuUI() }
                    }
                    guard self.autoConnectOnPlugIn,
                          !self.suppressedAutoConnectUntilDetach,
                          self.actionPhase == .idle,
                          self.lastStatus.state != .connected,
                          self.lastStatus.state != .starting,
                          self.daemonClient.isDaemonInstalled else {
                        return
                    }
                    self.connect(isAutoConnect: true)
                }
            },
            onDetach: { [weak self] in
                Task { @MainActor in
                    guard let self else { return }
                    self.suppressedAutoConnectUntilDetach = false
                    if self.lastStatus.state == .stopped && self.actionPhase == .idle {
                        self.uiState = self.usbMonitor.connectedDevices.first.map { .ready(device: $0) } ?? .noDevice
                        self.updateStatusButton()
                        if self.isMenuOpen { self.updateMenuUI() }
                    }
                }
            }
        )
    }

    private func buildMenu() {
        menu.delegate = self
        menu.autoenablesItems = false

        statusHeaderItem.isEnabled = false
        subStatusItem.isEnabled = false
        actionItem.target = self
        autoConnectItem.target = self
        strictIPv4Item.target = self
        launchAtLoginItem.target = self

        let speedMenu = NSMenu(title: "Menu Bar Speed")
        for item in [speedFullItem, speedCompactItem, speedTwoLineItem, speedHiddenItem] {
            item.target = self
            speedMenu.addItem(item)
        }
        let speedRoot = NSMenuItem(title: "Menu Bar Speed", action: nil, keyEquivalent: "")
        speedRoot.submenu = speedMenu

        let detailsMenu = NSMenu(title: "Details")
        for item in [detailIfaceItem, detailIPItem, detailRouterItem, detailIPv6Item, detailCLIItem] {
            item.isEnabled = false
            detailsMenu.addItem(item)
        }
        detailsMenu.addItem(.separator())
        copyIPItem.target = self
        detailsMenu.addItem(copyIPItem)
        let detailsRoot = NSMenuItem(title: "Details", action: nil, keyEquivalent: "")
        detailsRoot.submenu = detailsMenu

        let openLogItem = NSMenuItem(title: "Open Log", action: #selector(openLog), keyEquivalent: "")
        openLogItem.target = self

        let quitItem = NSMenuItem(title: "Quit TetherKit Bar", action: #selector(quitApp), keyEquivalent: "q")
        quitItem.target = self

        menu.addItem(statusHeaderItem)
        menu.addItem(subStatusItem)
        menu.addItem(.separator())
        menu.addItem(actionItem)
        menu.addItem(.separator())
        menu.addItem(speedRoot)
        menu.addItem(detailsRoot)
        menu.addItem(autoConnectItem)
        menu.addItem(strictIPv4Item)
        menu.addItem(launchAtLoginItem)
        menu.addItem(.separator())
        menu.addItem(openLogItem)
        menu.addItem(quitItem)

        statusItem.menu = menu
    }

    // MARK: - NSMenuDelegate

    func menuWillOpen(_ menu: NSMenu) {
        isMenuOpen = true
        syncTimerState()
        updateMenuUI()
        Task { await refreshState() }
    }

    func menuDidClose(_ menu: NSMenu) {
        isMenuOpen = false
        syncTimerState()
    }

    // MARK: - Timer & State Refresh

    @objc private func onTick() {
        tickCounter += 1

        let tetherIface = (lastStatus.state == .connected && !lastStatus.interfaceName.isEmpty) ? lastStatus.interfaceName : nil
        let (sample, dRx, dTx) = networkMonitor.sample(preferredInterface: tetherIface)
        currentDownSpeed = sample.downBytesPerSec
        currentUpSpeed = sample.upBytesPerSec
        hasNetwork = (sample.primaryInterface != nil) || (tetherIface != nil)

        if lastStatus.state == .connected {
            sessionRxBytes += dRx
            sessionTxBytes += dTx
        }
        updateStatusButton()

        if lastStatus.state == .connected || lastStatus.state == .reconnecting || lastStatus.state == .starting {
            if tickCounter % 2 == 0 {
                Task { await refreshState() }
            }
        }
        if isMenuOpen {
            updateMenuUI()
        }
    }

    private func refreshState() async {
        guard actionPhase == .idle else { return }

        guard daemonClient.isDaemonInstalled else {
            lastStatus = DaemonStatus()
            uiState = .notInstalled
            syncTimerState()
            updateStatusButton()
            if isMenuOpen { updateMenuUI() }
            return
        }

        let result = await daemonClient.send(.status, timeoutSeconds: 4.0)
        switch result {
        case .success(let status):
            let wasConnected = (lastStatus.state == .connected)
            lastStatus = status

            if status.state == .connected && !wasConnected {
                sessionRxBytes = 0
                sessionTxBytes = 0
                networkMonitor.resetBaseline()
            }

            switch status.state {
            case .connected:
                uiState = .connected(status)
            case .starting:
                uiState = .connecting
            case .reconnecting:
                uiState = .reconnecting
            case .error:
                uiState = .error(message: status.errorMessage.isEmpty ? "Connection failed." : status.errorMessage)
            case .stopped:
                uiState = usbMonitor.connectedDevices.first.map { .ready(device: $0) } ?? .noDevice
            }

        case .failure(.notInstalled):
            uiState = .notInstalled

        case .failure:
            uiState = usbMonitor.connectedDevices.first.map { .ready(device: $0) } ?? .noDevice
        }

        syncTimerState()
        updateStatusButton()
        if isMenuOpen { updateMenuUI() }
    }

    // MARK: - Actions

    @objc private func handlePrimaryAction() {
        switch uiState {
        case .notInstalled:
            openInstallInstructions()
        case .ready, .error:
            connect()
        case .connected, .reconnecting, .connecting:
            disconnect()
        case .noDevice:
            Task { await refreshState() }
        }
    }

    private func connect(isAutoConnect: Bool = false) {
        guard actionPhase == .idle else { return }
        if !isAutoConnect {
            suppressedAutoConnectUntilDetach = false
        }
        connectGeneration &+= 1
        let gen = connectGeneration
        actionPhase = .connecting
        uiState = .connecting
        sessionRxBytes = 0
        sessionTxBytes = 0
        networkMonitor.resetBaseline()
        syncTimerState()
        updateStatusButton()
        updateMenuUI()

        let command: DaemonCommand = strictIPv4 ? .startStrict : .start
        Task {
            let result = await daemonClient.send(command, timeoutSeconds: 35.0)
            // Ignore stale result if the user canceled or started another connect in the meantime.
            guard gen == connectGeneration && actionPhase == .connecting else { return }
            actionPhase = .idle

            switch result {
            case .success(let status):
                lastStatus = status
                if status.ok && status.state == .connected {
                    uiState = .connected(status)
                    if isAutoConnect {
                        let ipText = status.ipAddress.isEmpty ? status.interfaceName : status.ipAddress
                        Notifier.post(title: "USB Tether Connected", body: "Active on \(ipText)")
                    }
                } else if status.state == .stopped || status.errorCode == "canceled" {
                    uiState = usbMonitor.connectedDevices.first.map { .ready(device: $0) } ?? .noDevice
                } else if status.errorCode == "device_unplugged" || status.errorCode == "no_device" {
                    uiState = usbMonitor.connectedDevices.first.map { .ready(device: $0) } ?? .noDevice
                } else {
                    uiState = .error(message: status.errorMessage.isEmpty ? "Connection failed." : status.errorMessage)
                }
            case .failure(let err):
                uiState = .error(message: err.localizedDescription)
            }
            syncTimerState()
            updateStatusButton()
            if isMenuOpen { updateMenuUI() }
        }
    }

    private func disconnect() {
        guard actionPhase != .stopping else { return }
        connectGeneration &+= 1
        suppressedAutoConnectUntilDetach = true
        actionPhase = .stopping
        updateStatusButton()
        updateMenuUI()

        Task {
            _ = await daemonClient.send(.stop, timeoutSeconds: 15.0)
            actionPhase = .idle
            lastStatus = DaemonStatus()
            networkMonitor.resetBaseline()
            await refreshState()
        }
    }

    private func openInstallInstructions() {
        let candidates = [
            Bundle.main.bundleURL.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Scripts/install.sh").path,
            FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Code/contributions/TetherKitBar/Scripts/install.sh").path,
        ]
        if let scriptPath = candidates.first(where: { FileManager.default.fileExists(atPath: $0) }) {
            NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: scriptPath)])
            let pasteboard = NSPasteboard.general
            pasteboard.clearContents()
            pasteboard.setString("bash \"\(scriptPath)\"", forType: .string)
        } else {
            NSSound.beep()
        }
    }

    @objc private func selectSpeedFull() {
        speedMode = .full
        syncTimerState()
        updateStatusButton()
        updateMenuUI()
    }

    @objc private func selectSpeedCompact() {
        speedMode = .compact
        syncTimerState()
        updateStatusButton()
        updateMenuUI()
    }

    @objc private func selectSpeedTwoLine() {
        speedMode = .twoLine
        syncTimerState()
        updateStatusButton()
        updateMenuUI()
    }

    @objc private func selectSpeedHidden() {
        speedMode = .hidden
        syncTimerState()
        updateStatusButton()
        updateMenuUI()
    }

    @objc private func toggleAutoConnect() {
        autoConnectOnPlugIn.toggle()
        if autoConnectOnPlugIn {
            Notifier.requestAuthorizationIfNeeded()
        }
        updateMenuUI()
    }

    @objc private func toggleStrictIPv4() {
        strictIPv4.toggle()
        updateMenuUI()
    }

    @objc private func toggleLaunchAtLogin() {
        _ = LoginItem.toggle()
        updateMenuUI()
    }

    @objc private func copyIPAddress() {
        let ip = lastStatus.ipAddress
        guard !ip.isEmpty else { return }
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(ip, forType: .string)
    }

    @objc private func openLog() {
        let url = URL(fileURLWithPath: TetherConstants.logPath)
        if FileManager.default.fileExists(atPath: url.path) {
            NSWorkspace.shared.open(url)
        } else {
            NSSound.beep()
        }
    }

    @objc private func quitApp() {
        NSApp.terminate(nil)
    }

    // MARK: - UI Rendering

    private func updateStatusButton() {
        guard let button = statusItem.button else { return }

        let isTransitional: Bool
        switch uiState {
        case .connecting, .reconnecting: isTransitional = true
        default: isTransitional = false
        }

        if speedMode == .twoLine && !isTransitional && hasNetwork {
            statusItem.length = 68
            let upText = "↑ \(TetherParsing.formatSpeed(currentUpSpeed, compact: true))"
            let downText = "↓ \(TetherParsing.formatSpeed(currentDownSpeed, compact: true))"
            let style = NSMutableParagraphStyle()
            style.alignment = .right
            style.minimumLineHeight = 9.5
            style.maximumLineHeight = 9.5
            style.lineSpacing = 0
            let attrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.monospacedDigitSystemFont(ofSize: 9.5, weight: .regular),
                .paragraphStyle: style,
                .baselineOffset: -4.0,
            ]
            button.imagePosition = .imageLeading
            button.attributedTitle = NSAttributedString(string: "\(upText)\n\(downText)", attributes: attrs)
        } else {
            statusItem.length = NSStatusItem.variableLength
            let title: String
            switch uiState {
            case .connecting:
                title = " Connecting…"
            case .reconnecting:
                title = " Reconnecting…"
            default:
                switch speedMode {
                case .hidden:
                    title = ""
                case .compact, .twoLine:
                    title = hasNetwork
                        ? " ↓\(TetherParsing.formatSpeed(currentDownSpeed, compact: true)) ↑\(TetherParsing.formatSpeed(currentUpSpeed, compact: true))"
                        : " Offline"
                case .full:
                    title = hasNetwork
                        ? " ↓ \(TetherParsing.formatSpeed(currentDownSpeed, compact: false)) ↑ \(TetherParsing.formatSpeed(currentUpSpeed, compact: false))"
                        : " Offline"
                }
            }

            let pos: NSControl.ImagePosition = title.isEmpty ? .imageOnly : .imageLeading
            if button.imagePosition != pos { button.imagePosition = pos }
            if button.title != title { button.title = title }
        }

        let kind: String
        switch uiState {
        case .connected: kind = "connected"
        case .reconnecting, .connecting: kind = "reconnecting"
        case .error: kind = "error"
        default: kind = hasNetwork ? "network" : "offline"
        }

        guard kind != lastIconKind else { return }
        lastIconKind = kind

        let symbolConfig: (name: String, description: String, color: NSColor?)
        switch kind {
        case "connected": symbolConfig = ("cable.connector", "USB Tether Connected", .systemGreen)
        case "reconnecting": symbolConfig = ("arrow.triangle.2.circlepath", "Reconnecting", .systemOrange)
        case "error": symbolConfig = ("exclamationmark.triangle", "Error", .systemRed)
        case "offline": symbolConfig = ("network.slash", "Offline", nil)
        default: symbolConfig = ("network", "Network", nil)
        }

        let base = NSImage.SymbolConfiguration(pointSize: 13, weight: symbolConfig.color == nil ? .regular : .medium)
        let cfg = symbolConfig.color.map { base.applying(.init(paletteColors: [$0])) } ?? base
        if let img = NSImage(systemSymbolName: symbolConfig.name, accessibilityDescription: symbolConfig.description)?.withSymbolConfiguration(cfg) {
            img.isTemplate = (symbolConfig.color == nil)
            button.image = img
        }
    }

    private func updateMenuUI() {
        switch uiState {
        case .notInstalled:
            statusHeaderItem.title = "○ Helper Daemon Not Installed"
            subStatusItem.title = "Run Scripts/install.sh once to set up"
            subStatusItem.isHidden = false
            actionItem.title = "Show install.sh (Copies Command)"
            actionItem.isEnabled = true

        case .noDevice:
            statusHeaderItem.title = "○ No Phone Detected"
            subStatusItem.title = "Enable USB Tethering on your phone"
            subStatusItem.isHidden = false
            actionItem.title = "Check Again"
            actionItem.isEnabled = true

        case .ready(let dev):
            statusHeaderItem.title = "○ USB Tether · Ready"
            subStatusItem.title = "Device \(dev.vidPid) detected"
            subStatusItem.isHidden = false
            actionItem.title = "Connect"
            actionItem.isEnabled = (actionPhase == .idle)

        case .connecting:
            statusHeaderItem.title = "◐ Connecting…"
            subStatusItem.title = "Configuring USB link & DHCP"
            subStatusItem.isHidden = false
            actionItem.title = "Cancel"
            actionItem.isEnabled = (actionPhase != .stopping)

        case .connected(let status):
            statusHeaderItem.title = "● USB Tether · Connected"
            let uptime = status.startedAt > 0 ? "  ·  \(TetherParsing.formatDuration(Date().timeIntervalSince1970 - status.startedAt))" : ""
            if let primary = networkMonitor.getPrimaryInterface(), primary.hasPrefix("utun") {
                subStatusItem.title = "VPN (\(primary)) may override USB routes"
            } else if !status.splitRoutesActive || status.ipAddress.isEmpty {
                subStatusItem.title = "Recovering IP / routes…"
            } else {
                subStatusItem.title = "Down \(TetherParsing.formatTotalBytes(sessionRxBytes))  ·  Up \(TetherParsing.formatTotalBytes(sessionTxBytes))\(uptime)"
            }
            subStatusItem.isHidden = false
            actionItem.title = actionPhase == .stopping ? "Disconnecting…" : "Disconnect"
            actionItem.isEnabled = (actionPhase != .stopping)

        case .reconnecting:
            statusHeaderItem.title = "↻ Reconnecting…"
            subStatusItem.title = "Waiting for phone · Wi-Fi active"
            subStatusItem.isHidden = false
            actionItem.title = actionPhase == .stopping ? "Canceling…" : "Cancel Reconnect"
            actionItem.isEnabled = (actionPhase != .stopping)

        case .error(let message):
            statusHeaderItem.title = "⚠ Connection Error"
            subStatusItem.title = String(message.prefix(64))
            subStatusItem.isHidden = false
            actionItem.title = "Retry Connect"
            actionItem.isEnabled = (actionPhase == .idle)
        }

        speedFullItem.state = speedMode == .full ? .on : .off
        speedCompactItem.state = speedMode == .compact ? .on : .off
        speedTwoLineItem.state = speedMode == .twoLine ? .on : .off
        speedHiddenItem.state = speedMode == .hidden ? .on : .off

        if lastStatus.state == .connected {
            detailIfaceItem.title = "Interface: \(lastStatus.interfaceName)"
            detailIPItem.title = "IP: \(lastStatus.ipAddress)"
            detailRouterItem.title = "Router: \(lastStatus.router)"
            let v6Label: String
            switch lastStatus.ipv6Mode {
            case .routed: v6Label = "Routed over USB"
            case .paused: v6Label = "Paused on Wi-Fi"
            case .bypassed: v6Label = "Wi-Fi (phone is IPv4-only)"
            case .none: v6Label = "Not active"
            }
            detailIPv6Item.title = "IPv6: \(v6Label)"
            copyIPItem.isEnabled = !lastStatus.ipAddress.isEmpty
        } else {
            let pIface = networkMonitor.getPrimaryInterface() ?? "—"
            let pIP = pIface == "—" ? "—" : (networkMonitor.getIPv4Address(for: pIface) ?? "—")
            detailIfaceItem.title = "Active Interface: \(pIface)"
            detailIPItem.title = "IP: \(pIP)"
            detailRouterItem.title = "Router: —"
            detailIPv6Item.title = "IPv6: —"
            copyIPItem.isEnabled = false
        }
        detailCLIItem.title = lastStatus.cliVersion.isEmpty ? "Driver: —" : "Driver: \(lastStatus.cliVersion)"

        autoConnectItem.state = autoConnectOnPlugIn ? .on : .off
        if lastStatus.state == .connected && strictIPv4 != lastStatus.strictIPv4 {
            strictIPv4Item.title = "Route All Traffic (Reconnect to Apply)"
        } else {
            strictIPv4Item.title = "Route All Traffic (Pause Wi-Fi IPv6)"
        }
        strictIPv4Item.state = strictIPv4 ? .on : .off
        launchAtLoginItem.state = LoginItem.isEnabled ? .on : .off
    }
}
