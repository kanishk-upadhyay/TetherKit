import Darwin
import Foundation
import TetherKitShared

@_silgen_name("launch_activate_socket")
private func launch_activate_socket(
    _ name: UnsafePointer<CChar>,
    _ fds: UnsafeMutablePointer<UnsafeMutablePointer<Int32>?>,
    _ cnt: UnsafeMutablePointer<Int>
) -> Int32

private func activateLaunchdSocket(name: String) -> Int32? {
    var fdsPtr: UnsafeMutablePointer<Int32>? = nil
    var count: Int = 0
    let err = name.withCString { cName in
        launch_activate_socket(cName, &fdsPtr, &count)
    }
    guard err == 0, let fds = fdsPtr, count >= 1 else {
        return nil
    }
    let primaryFD = fds[0]
    if count > 1 {
        for i in 1..<count {
            Darwin.close(fds[i])
        }
    }
    free(fds)
    return primaryFD
}

/// Unprivileged test helper only (refused when running as root).
private func createTestSocket(at path: String) -> Int32? {
    unlink(path)
    let fd = socket(AF_UNIX, SOCK_STREAM, 0)
    guard fd >= 0 else { return nil }
    var addr = sockaddr_un()
    addr.sun_family = sa_family_t(AF_UNIX)
    let pathBytes = Array(path.utf8CString)
    guard pathBytes.count <= MemoryLayout.size(ofValue: addr.sun_path) else {
        close(fd)
        return nil
    }
    withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
        ptr.withMemoryRebound(to: CChar.self, capacity: pathBytes.count) { dest in
            pathBytes.withUnsafeBufferPointer { src in
                _ = memcpy(dest, src.baseAddress!, pathBytes.count)
            }
        }
    }
    let len = socklen_t(MemoryLayout<sockaddr_un>.size)
    let bindRes = withUnsafePointer(to: &addr) { ptr in
        ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sptr in
            bind(fd, sptr, len)
        }
    }
    guard bindRes == 0, listen(fd, 8) == 0 else {
        close(fd)
        return nil
    }
    chmod(path, 0o600)
    return fd
}

private func readLine(from fd: Int32, timeoutMs: Int32 = 1_000) -> String? {
    var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
    var buffer = Data()
    var chunk = [UInt8](repeating: 0, count: 64)

    while buffer.count < 64 {
        let ready = poll(&pfd, 1, timeoutMs)
        if ready <= 0 { break }
        let n = Darwin.read(fd, &chunk, chunk.count)
        if n <= 0 { break }
        buffer.append(contentsOf: chunk[0..<n])
        if buffer.contains(0x0A) { break }
    }
    return String(data: buffer, encoding: .utf8)
}

private func sendJSON(to fd: Int32, status: DaemonStatus) {
    let payload = status.encodedJSONLine()
    payload.withUnsafeBytes { raw in
        guard let base = raw.baseAddress else { return }
        var sent = 0
        while sent < payload.count {
            let n = Darwin.write(fd, base.advanced(by: sent), payload.count - sent)
            if n <= 0 { break }
            sent += n
        }
    }
    Darwin.close(fd)
}

@main
enum TetherKitDaemonMain {
    static func main() {
        var testSocketPath: String? = nil
        let args = CommandLine.arguments
        if args.count == 3 && args[1] == "--test-socket" {
            guard geteuid() != 0 else {
                fputs("error: --test-socket is disabled when running as root\n", stderr)
                exit(2)
            }
            testSocketPath = args[2]
        } else if args.count > 1 {
            fputs("usage: tetherkit-daemon (launched by launchd)\n", stderr)
            exit(2)
        }

        let logPath = testSocketPath == nil ? TetherConstants.logPath : "/tmp/tetherkit-daemon-test.log"
        let logger = LogWriter(path: logPath)

        let listenFD: Int32
        if let testPath = testSocketPath {
            guard let fd = createTestSocket(at: testPath) else {
                logger.log("Fatal: failed to create test socket at \(testPath)")
                exit(1)
            }
            listenFD = fd
        } else {
            guard let fd = activateLaunchdSocket(name: TetherConstants.socketName) else {
                logger.log("Fatal: launch_activate_socket(\(TetherConstants.socketName)) failed")
                exit(1)
            }
            listenFD = fd
        }

        defer {
            Darwin.close(listenFD)
            if let testPath = testSocketPath {
                unlink(testPath)
            }
        }

        var shuttingDown = false
        let shutdownLock = NSLock()
        let markShutdown: () -> Void = {
            shutdownLock.lock()
            shuttingDown = true
            shutdownLock.unlock()
        }
        let isShuttingDown: () -> Bool = {
            shutdownLock.lock()
            defer { shutdownLock.unlock() }
            return shuttingDown
        }

        let session = SessionManager(logger: logger)

        signal(SIGPIPE, SIG_IGN)
        signal(SIGTERM, SIG_IGN)
        signal(SIGINT, SIG_IGN)

        let sigQueue = DispatchQueue(label: "com.tetherkit.daemon.signals")
        let termSource = DispatchSource.makeSignalSource(signal: SIGTERM, queue: sigQueue)
        termSource.setEventHandler {
            logger.log("Received SIGTERM; shutting down")
            markShutdown()
        }
        termSource.resume()

        let intSource = DispatchSource.makeSignalSource(signal: SIGINT, queue: sigQueue)
        intSource.setEventHandler {
            logger.log("Received SIGINT; shutting down")
            markShutdown()
        }
        intSource.resume()

        let workerQueue = DispatchQueue(label: "com.tetherkit.daemon.worker", qos: .userInitiated)

        while !isShuttingDown() {
            var pfd = pollfd(fd: listenFD, events: Int16(POLLIN), revents: 0)
            let timeoutMs: Int32 = session.isBusy ? 250 : 1_000
            let ready = poll(&pfd, 1, timeoutMs)

            if session.isRunning && session.pollSessionTransitions() {
                break
            }

            if ready == 0 {
                if !session.isBusy {
                    break
                }
                continue
            }
            if ready < 0 {
                if errno == EINTR { continue }
                break
            }

            let clientFD = accept(listenFD, nil, nil)
            if clientFD < 0 { continue }

            guard let rawCmd = readLine(from: clientFD),
                  let command = TetherParsing.parseCommand(rawCmd) else {
                sendJSON(to: clientFD, status: .failure(code: "invalid_command", message: "Unknown daemon command."))
                continue
            }

            switch command {
            case .status:
                sendJSON(to: clientFD, status: session.statusSnapshot())
            case .start:
                workerQueue.async {
                    let status = session.start(strictIPv4: false)
                    sendJSON(to: clientFD, status: status)
                    if !status.ok { markShutdown() }
                }
            case .startStrict:
                workerQueue.async {
                    let status = session.start(strictIPv4: true)
                    sendJSON(to: clientFD, status: status)
                    if !status.ok { markShutdown() }
                }
            case .stop:
                DispatchQueue.global(qos: .userInitiated).async {
                    let status = session.stop()
                    sendJSON(to: clientFD, status: status)
                    markShutdown()
                }
            }
        }

        if session.isRunning {
            _ = session.stop()
        }
    }
}
