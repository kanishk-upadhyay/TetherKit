import Darwin
import Foundation
import TetherKitShared

enum DaemonClientError: Error, LocalizedError {
    case notInstalled
    case connectFailed(String)
    case invalidResponse

    var errorDescription: String? {
        switch self {
        case .notInstalled:
            return "Helper daemon is not installed."
        case .connectFailed(let msg):
            return "Cannot reach helper daemon: \(msg)"
        case .invalidResponse:
            return "Received an invalid response from helper daemon."
        }
    }
}

final class DaemonClient {
    let socketPath: String
    // Concurrent queue so `.stop` and `.status` are never blocked behind an in-flight `.start`.
    private let queue = DispatchQueue(label: "com.tetherkit.bar.daemon-client", qos: .userInitiated, attributes: .concurrent)

    init(socketPath: String = TetherConstants.socketPath) {
        self.socketPath = socketPath
    }

    var isDaemonInstalled: Bool {
        FileManager.default.fileExists(atPath: socketPath)
    }

    func send(_ command: DaemonCommand, timeoutSeconds: Double = 35.0) async -> Result<DaemonStatus, DaemonClientError> {
        await withCheckedContinuation { continuation in
            queue.async { [socketPath] in
                continuation.resume(returning: Self.sendSync(command, socketPath: socketPath, timeoutSeconds: timeoutSeconds))
            }
        }
    }

    private static func sendSync(_ command: DaemonCommand, socketPath: String, timeoutSeconds: Double) -> Result<DaemonStatus, DaemonClientError> {
        guard FileManager.default.fileExists(atPath: socketPath) else {
            return .failure(.notInstalled)
        }

        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            return .failure(.connectFailed(String(cString: strerror(errno))))
        }
        defer { Darwin.close(fd) }

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = Array(socketPath.utf8CString)
        guard pathBytes.count <= MemoryLayout.size(ofValue: addr.sun_path) else {
            return .failure(.connectFailed("socket path too long"))
        }
        withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
            ptr.withMemoryRebound(to: CChar.self, capacity: pathBytes.count) { dest in
                pathBytes.withUnsafeBufferPointer { src in
                    _ = memcpy(dest, src.baseAddress!, pathBytes.count)
                }
            }
        }

        let len = socklen_t(MemoryLayout<sockaddr_un>.size)
        let connectRes = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sptr in
                Darwin.connect(fd, sptr, len)
            }
        }
        guard connectRes == 0 else {
            return .failure(.connectFailed(String(cString: strerror(errno))))
        }

        let payload = Data((command.rawValue + "\n").utf8)
        let wrote = payload.withUnsafeBytes { raw -> Bool in
            guard let base = raw.baseAddress else { return false }
            var sent = 0
            while sent < payload.count {
                let n = Darwin.write(fd, base.advanced(by: sent), payload.count - sent)
                if n <= 0 { return false }
                sent += n
            }
            return true
        }
        guard wrote else {
            return .failure(.connectFailed("write failed"))
        }
        Darwin.shutdown(fd, SHUT_WR)

        var response = Data()
        var chunk = [UInt8](repeating: 0, count: 4096)
        let timeoutMs = Int32(max(1_000, timeoutSeconds * 1_000))
        var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)

        while true {
            let ready = poll(&pfd, 1, timeoutMs)
            if ready <= 0 { break }
            let n = Darwin.read(fd, &chunk, chunk.count)
            if n <= 0 { break }
            response.append(contentsOf: chunk[0..<n])
        }

        guard !response.isEmpty, let decoded = try? DaemonStatus.decode(from: response) else {
            return .failure(.invalidResponse)
        }
        return .success(decoded)
    }
}
