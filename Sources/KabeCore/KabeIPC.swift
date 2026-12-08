import Darwin
import Foundation

// MARK: - Codable Conformance for PerformanceMetrics

extension PerformanceMetrics: Codable {
    private enum CodingKeys: String, CodingKey {
        case fps
        case frameTimeMsP50
        case frameTimeMsP95
        case cpuUsagePercent
        case memoryMB
        case activePlaybackState
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            fps: try container.decodeIfPresent(Double.self, forKey: .fps) ?? 0,
            frameTimeMsP50: try container.decodeIfPresent(Double.self, forKey: .frameTimeMsP50) ?? 0,
            frameTimeMsP95: try container.decodeIfPresent(Double.self, forKey: .frameTimeMsP95) ?? 0,
            cpuUsagePercent: try container.decodeIfPresent(Double.self, forKey: .cpuUsagePercent) ?? 0,
            memoryMB: try container.decodeIfPresent(Double.self, forKey: .memoryMB) ?? 0,
            activePlaybackState: try container.decodeIfPresent(PlaybackState.self, forKey: .activePlaybackState) ?? .stopped
        )
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(fps, forKey: .fps)
        try container.encode(frameTimeMsP50, forKey: .frameTimeMsP50)
        try container.encode(frameTimeMsP95, forKey: .frameTimeMsP95)
        try container.encode(cpuUsagePercent, forKey: .cpuUsagePercent)
        try container.encode(memoryMB, forKey: .memoryMB)
        try container.encode(activePlaybackState, forKey: .activePlaybackState)
    }
}

/// Alias matching runtime IPC nomenclature while keeping direct compatibility with `PerformanceMetrics`.
public typealias RuntimeMetrics = PerformanceMetrics

// MARK: - IPC Constants & Errors

public enum KabeIPC {
    /// Maximum allowed UTF-8 JSON frame payload size (4 MiB).
    public static let maxFrameSize: Int = 4 * 1024 * 1024

    /// Default Unix domain socket path: `~/Library/Application Support/Kabe/kabe-ipc.sock`.
    public static func defaultSocketURL(
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> URL {
        var url = homeDirectory
        url.appendPathComponent("Library", isDirectory: true)
        url.appendPathComponent("Application Support", isDirectory: true)
        url.appendPathComponent("Kabe", isDirectory: true)
        url.appendPathComponent("kabe-ipc.sock", isDirectory: false)
        return url.standardizedFileURL
    }

    public static func defaultSocketPath(
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> String {
        defaultSocketURL(homeDirectory: homeDirectory).path(percentEncoded: false)
    }
}

public enum KabeIPCError: Error, Sendable, LocalizedError, Equatable {
    case socketPathTooLong(path: String, maxBytes: Int)
    case serverUnavailable(String)
    case bindFailed(path: String, errno: Int32)
    case listenFailed(errno: Int32)
    case connectFailed(path: String, errno: Int32)
    case ioFailed(operation: String, errno: Int32)
    case timeout(TimeInterval)
    case frameTooLarge(Int)
    case invalidFrame(String)
    case unexpectedEOF
    case encodingFailed(String)
    case decodingFailed(String)
    case serverStopped

    public var errorDescription: String? {
        switch self {
        case .socketPathTooLong(let path, let maxBytes):
            return "IPC socket path exceeds \(maxBytes) bytes: \(path)"
        case .serverUnavailable(let path):
            return "Kabe IPC server is unreachable at \(path)"
        case .bindFailed(let path, let code):
            return "Failed to bind IPC socket at \(path): \(String(cString: strerror(code))) (errno \(code))"
        case .listenFailed(let code):
            return "Failed to listen on IPC socket: \(String(cString: strerror(code))) (errno \(code))"
        case .connectFailed(let path, let code):
            return "Failed to connect to IPC socket at \(path): \(String(cString: strerror(code))) (errno \(code))"
        case .ioFailed(let operation, let code):
            return "IPC \(operation) failed: \(String(cString: strerror(code))) (errno \(code))"
        case .timeout(let seconds):
            return "IPC operation timed out after \(String(format: "%.2f", seconds))s"
        case .frameTooLarge(let size):
            return "IPC frame size \(size) exceeds maximum \(KabeIPC.maxFrameSize) bytes"
        case .invalidFrame(let reason):
            return "Invalid IPC frame: \(reason)"
        case .unexpectedEOF:
            return "IPC peer closed connection unexpectedly"
        case .encodingFailed(let reason):
            return "IPC encoding failed: \(reason)"
        case .decodingFailed(let reason):
            return "IPC decoding failed: \(reason)"
        case .serverStopped:
            return "IPC server is stopped"
        }
    }
}

// MARK: - Protocol Models

/// Display assignment mode carried over IPC.
/// Raw values align directly with `KabeDesktop.DisplayAssignmentMode` (`independent`, `span`, `clone`)
/// and also decode `"mirror"` as `.clone` for compatibility with `WallpaperDisplayMode`.
public enum KabeIPCDisplayAssignmentMode: String, Codable, CaseIterable, Sendable, Equatable {
    case independent
    case span
    case clone

    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        let raw = try container.decode(String.self).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch raw {
        case "independent":
            self = .independent
        case "span":
            self = .span
        case "clone", "mirror":
            self = .clone
        default:
            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: "Unknown display assignment mode: \(raw)"
            )
        }
    }
}

public struct KabeIPCDisplayInfo: Codable, Sendable, Equatable, Identifiable {
    public var id: UInt32
    public var name: String
    public var width: Int
    public var height: Int
    public var scaleFactor: Double
    public var isMain: Bool

    public init(
        id: UInt32,
        name: String,
        width: Int,
        height: Int,
        scaleFactor: Double,
        isMain: Bool
    ) {
        self.id = id
        self.name = name
        self.width = width
        self.height = height
        self.scaleFactor = scaleFactor
        self.isMain = isMain
    }
}

public struct KabeIPCWallpaperSnapshot: Codable, Sendable, Equatable {
    public var activeWallpaperIDs: [UInt32: String]
    public var displays: [KabeIPCDisplayInfo]
    public var assignmentMode: KabeIPCDisplayAssignmentMode
    public var powerPolicy: PowerPolicy
    public var isPaused: Bool
    public var isMuted: Bool
    public var metrics: RuntimeMetrics
    public var assetsPath: String?
    public var daemonPID: Int32

    public init(
        activeWallpaperIDs: [UInt32: String] = [:],
        displays: [KabeIPCDisplayInfo] = [],
        assignmentMode: KabeIPCDisplayAssignmentMode = .independent,
        powerPolicy: PowerPolicy = .balanced,
        isPaused: Bool = false,
        isMuted: Bool = false,
        metrics: RuntimeMetrics = .zero,
        assetsPath: String? = nil,
        daemonPID: Int32 = getpid()
    ) {
        self.activeWallpaperIDs = activeWallpaperIDs
        self.displays = displays
        self.assignmentMode = assignmentMode
        self.powerPolicy = powerPolicy
        self.isPaused = isPaused
        self.isMuted = isMuted
        self.metrics = metrics
        self.assetsPath = assetsPath
        self.daemonPID = daemonPID
    }
}

public enum KabeIPCRequest: Codable, Sendable, Equatable {
    case ping
    case getSnapshot
    case applyWallpaper(wallpaperDirectoryPath: String, wallpaperID: String, displayID: UInt32?)
    case stopWallpaper(displayID: UInt32?)
    case setDisplayAssignmentMode(KabeIPCDisplayAssignmentMode)
    case updateUserProperties(wallpaperID: String, values: [String: UserPropertyValue], displayID: UInt32?)
    case updatePowerPolicy(PowerPolicy)
    case setPaused(Bool)
    case setMuted(Bool)
    case setAssetsPath(String?)
    case openMainWindow
}

public enum KabeIPCResponse: Codable, Sendable, Equatable {
    case ok
    case pong(pid: Int32)
    case snapshot(KabeIPCWallpaperSnapshot)
    case cancelled
    case error(String)
}

// MARK: - Low-Level Unix Socket Framing Helpers

private struct SocketFileIdentity: Equatable {
    let device: dev_t
    let inode: ino_t
}

private enum UnixSocketTransport {
    static func monotonicNow() -> Double {
        var ts = timespec()
        clock_gettime(CLOCK_MONOTONIC, &ts)
        return Double(ts.tv_sec) + Double(ts.tv_nsec) / 1_000_000_000.0
    }

    static func makeSockAddr(path: String) throws -> (addr: sockaddr_un, length: socklen_t) {
        var addr = sockaddr_un()
        let maxPathBuffer = MemoryLayout.size(ofValue: addr.sun_path)
        let utf8 = Array(path.utf8)
        guard !utf8.isEmpty, utf8.count < maxPathBuffer else {
            throw KabeIPCError.socketPathTooLong(path: path, maxBytes: maxPathBuffer - 1)
        }
        addr.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &addr.sun_path) { rawBuffer in
            rawBuffer.initializeMemory(as: UInt8.self, repeating: 0)
            for (index, byte) in utf8.enumerated() {
                rawBuffer[index] = byte
            }
        }
        let pathOffset = MemoryLayout<sockaddr_un>.offset(of: \.sun_path) ?? 2
        let length = socklen_t(pathOffset + utf8.count + 1)
        addr.sun_len = UInt8(min(Int(UInt8.max), Int(length)))
        return (addr, length)
    }

    static func configureNoSigPipe(_ fd: Int32) {
        var one: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
    }

    static func setNonBlocking(_ fd: Int32) throws {
        let flags = fcntl(fd, F_GETFL, 0)
        guard flags >= 0 else {
            throw KabeIPCError.ioFailed(operation: "fcntl(F_GETFL)", errno: errno)
        }
        guard fcntl(fd, F_SETFL, flags | O_NONBLOCK) == 0 else {
            throw KabeIPCError.ioFailed(operation: "fcntl(F_SETFL)", errno: errno)
        }
    }

    static func fileIdentity(at path: String) -> SocketFileIdentity? {
        var st = stat()
        guard lstat(path, &st) == 0 else { return nil }
        return SocketFileIdentity(device: st.st_dev, inode: st.st_ino)
    }

    static func connect(path: String, timeout: TimeInterval) throws -> Int32 {
        let (addrStorage, addrLength) = try makeSockAddr(path: path)
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw KabeIPCError.ioFailed(operation: "socket", errno: errno)
        }
        configureNoSigPipe(fd)
        do {
            try setNonBlocking(fd)
        } catch {
            Darwin.close(fd)
            throw error
        }

        let deadline = monotonicNow() + max(0.01, timeout)
        var addr = addrStorage
        let connectResult: Int32 = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.connect(fd, sockPtr, addrLength)
            }
        }

        if connectResult == 0 {
            return fd
        }

        let initialErrno = errno
        if initialErrno == EINPROGRESS || initialErrno == EAGAIN || initialErrno == EWOULDBLOCK {
            while true {
                let remaining = deadline - monotonicNow()
                if remaining <= 0 {
                    Darwin.close(fd)
                    throw KabeIPCError.timeout(timeout)
                }
                var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
                let timeoutMs = Int32(max(1, min(Double(Int32.max), (remaining * 1000.0).rounded(.up))))
                let ready = Darwin.poll(&pfd, 1, timeoutMs)
                if ready < 0 {
                    if errno == EINTR { continue }
                    let err = errno
                    Darwin.close(fd)
                    throw KabeIPCError.connectFailed(path: path, errno: err)
                }
                if ready == 0 {
                    Darwin.close(fd)
                    throw KabeIPCError.timeout(timeout)
                }
                var socketError: Int32 = 0
                var len = socklen_t(MemoryLayout<Int32>.size)
                guard getsockopt(fd, SOL_SOCKET, SO_ERROR, &socketError, &len) == 0 else {
                    let err = errno
                    Darwin.close(fd)
                    throw KabeIPCError.connectFailed(path: path, errno: err)
                }
                if socketError != 0 {
                    Darwin.close(fd)
                    throw mapConnectError(path: path, code: socketError)
                }
                return fd
            }
        }

        Darwin.close(fd)
        throw mapConnectError(path: path, code: initialErrno)
    }

    private static func mapConnectError(path: String, code: Int32) -> KabeIPCError {
        if code == ENOENT || code == ECONNREFUSED {
            return .serverUnavailable(path)
        }
        return .connectFailed(path: path, errno: code)
    }

    static func writeFrame(_ payload: Data, to fd: Int32, deadline: Double, timeout: TimeInterval) throws {
        guard !payload.isEmpty else {
            throw KabeIPCError.invalidFrame("Cannot send empty frame")
        }
        guard payload.count <= KabeIPC.maxFrameSize else {
            throw KabeIPCError.frameTooLarge(payload.count)
        }
        var header = UInt32(payload.count).bigEndian
        var frame = Data(capacity: 4 + payload.count)
        withUnsafeBytes(of: &header) { frame.append(contentsOf: $0) }
        frame.append(payload)
        try writeAll(frame, to: fd, deadline: deadline, timeout: timeout)
    }

    /// Reads one length-prefixed frame.
    /// If `allowCleanEOF` is true and the peer closes before sending any header bytes, returns `nil`.
    static func readFrame(
        from fd: Int32,
        deadline: Double,
        timeout: TimeInterval,
        allowCleanEOF: Bool
    ) throws -> Data? {
        guard let headerData = try readExact(
            count: 4,
            from: fd,
            deadline: deadline,
            timeout: timeout,
            allowCleanEOFAtStart: allowCleanEOF
        ) else {
            return nil
        }

        let length = headerData.withUnsafeBytes { raw -> Int in
            let bigEndian = raw.loadUnaligned(as: UInt32.self)
            return Int(UInt32(bigEndian: bigEndian))
        }
        guard length > 0 else {
            throw KabeIPCError.invalidFrame("Zero-length frame")
        }
        guard length <= KabeIPC.maxFrameSize else {
            throw KabeIPCError.frameTooLarge(length)
        }
        guard let payload = try readExact(
            count: length,
            from: fd,
            deadline: deadline,
            timeout: timeout,
            allowCleanEOFAtStart: false
        ) else {
            throw KabeIPCError.unexpectedEOF
        }
        return payload
    }

    private static func writeAll(_ data: Data, to fd: Int32, deadline: Double, timeout: TimeInterval) throws {
        try data.withUnsafeBytes { rawBuffer in
            guard let base = rawBuffer.baseAddress else { return }
            var totalWritten = 0
            let totalCount = rawBuffer.count
            while totalWritten < totalCount {
                let remaining = deadline - monotonicNow()
                if remaining <= 0 {
                    throw KabeIPCError.timeout(timeout)
                }
                let written = Darwin.write(fd, base.advanced(by: totalWritten), totalCount - totalWritten)
                if written > 0 {
                    totalWritten += written
                    continue
                }
                if written == 0 {
                    throw KabeIPCError.unexpectedEOF
                }
                let err = errno
                if err == EINTR { continue }
                if err == EAGAIN || err == EWOULDBLOCK {
                    try waitForSocket(fd: fd, events: Int16(POLLOUT), deadline: deadline, timeout: timeout)
                    continue
                }
                throw KabeIPCError.ioFailed(operation: "write", errno: err)
            }
        }
    }

    private static func readExact(
        count: Int,
        from fd: Int32,
        deadline: Double,
        timeout: TimeInterval,
        allowCleanEOFAtStart: Bool
    ) throws -> Data? {
        var buffer = Data(count: count)
        var totalRead = 0
        while totalRead < count {
            let remaining = deadline - monotonicNow()
            if remaining <= 0 {
                throw KabeIPCError.timeout(timeout)
            }
            let bytesRead: Int = buffer.withUnsafeMutableBytes { rawBuffer in
                guard let base = rawBuffer.baseAddress else { return -1 }
                return Darwin.read(fd, base.advanced(by: totalRead), count - totalRead)
            }
            if bytesRead > 0 {
                totalRead += bytesRead
                continue
            }
            if bytesRead == 0 {
                if totalRead == 0 && allowCleanEOFAtStart {
                    return nil
                }
                throw KabeIPCError.unexpectedEOF
            }
            let err = errno
            if err == EINTR { continue }
            if err == EAGAIN || err == EWOULDBLOCK {
                try waitForSocket(fd: fd, events: Int16(POLLIN), deadline: deadline, timeout: timeout)
                continue
            }
            throw KabeIPCError.ioFailed(operation: "read", errno: err)
        }
        return buffer
    }

    private static func waitForSocket(fd: Int32, events: Int16, deadline: Double, timeout: TimeInterval) throws {
        while true {
            let remaining = deadline - monotonicNow()
            if remaining <= 0 {
                throw KabeIPCError.timeout(timeout)
            }
            var pfd = pollfd(fd: fd, events: events, revents: 0)
            let timeoutMs = Int32(max(1, min(Double(Int32.max), (remaining * 1000.0).rounded(.up))))
            let ready = Darwin.poll(&pfd, 1, timeoutMs)
            if ready < 0 {
                if errno == EINTR { continue }
                throw KabeIPCError.ioFailed(operation: "poll", errno: errno)
            }
            if ready == 0 {
                throw KabeIPCError.timeout(timeout)
            }
            if (pfd.revents & Int16(POLLNVAL)) != 0 {
                throw KabeIPCError.ioFailed(operation: "poll", errno: EBADF)
            }
            return
        }
    }
}

// MARK: - KabeIPCServer

/// Local Unix-domain-socket JSON-RPC server with a non-blocking accept loop and concurrent client dispatch.
public final class KabeIPCServer: @unchecked Sendable {
    public typealias RequestHandler = @Sendable (KabeIPCRequest) async -> KabeIPCResponse

    public let socketURL: URL
    public var socketPath: String { socketURL.path(percentEncoded: false) }

    private let handler: RequestHandler
    private let clientIOTimeout: TimeInterval
    private let acceptQueue: DispatchQueue
    private let lock = NSLock()

    private var running = false
    private var listenFD: Int32 = -1
    private var wakePipeReadFD: Int32 = -1
    private var wakePipeWriteFD: Int32 = -1
    private var activeClientFDs: Set<Int32> = []
    private var ownedSocketIdentity: SocketFileIdentity?
    private var acceptLoopFinished: DispatchSemaphore?

    public init(
        socketURL: URL = KabeIPC.defaultSocketURL(),
        clientIOTimeout: TimeInterval = 10.0,
        handler: @escaping RequestHandler
    ) {
        self.socketURL = socketURL.standardizedFileURL
        self.clientIOTimeout = max(0.5, clientIOTimeout)
        self.handler = handler
        self.acceptQueue = DispatchQueue(
            label: "dev.blueberrycongee.kabe.ipc.server",
            qos: .userInitiated
        )
    }

    public convenience init(
        socketPath: String,
        clientIOTimeout: TimeInterval = 10.0,
        handler: @escaping RequestHandler
    ) {
        self.init(
            socketURL: URL(fileURLWithPath: socketPath),
            clientIOTimeout: clientIOTimeout,
            handler: handler
        )
    }

    deinit {
        stop()
    }

    public var isRunning: Bool {
        lock.lock()
        defer { lock.unlock() }
        return running
    }

    public func start() throws {
        lock.lock()
        if running {
            lock.unlock()
            return
        }
        lock.unlock()

        let path = socketPath
        let (addrStorage, addrLength) = try UnixSocketTransport.makeSockAddr(path: path)

        try FileManager.default.createDirectory(
            at: socketURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )

        // Remove stale socket file if no live server is currently listening on it.
        if UnixSocketTransport.fileIdentity(at: path) != nil {
            if let probeFD = try? UnixSocketTransport.connect(path: path, timeout: 0.15) {
                Darwin.close(probeFD)
                throw KabeIPCError.bindFailed(path: path, errno: EADDRINUSE)
            }
            _ = Darwin.unlink(path)
        }

        let serverFD = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard serverFD >= 0 else {
            throw KabeIPCError.ioFailed(operation: "socket", errno: errno)
        }
        UnixSocketTransport.configureNoSigPipe(serverFD)

        do {
            try UnixSocketTransport.setNonBlocking(serverFD)
            var addr = addrStorage
            let bindResult: Int32 = withUnsafePointer(to: &addr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                    Darwin.bind(serverFD, sockPtr, addrLength)
                }
            }
            guard bindResult == 0 else {
                throw KabeIPCError.bindFailed(path: path, errno: errno)
            }
            _ = Darwin.chmod(path, mode_t(0o600))
            guard Darwin.listen(serverFD, SOMAXCONN) == 0 else {
                throw KabeIPCError.listenFailed(errno: errno)
            }
        } catch {
            Darwin.close(serverFD)
            _ = Darwin.unlink(path)
            throw error
        }

        var pipeFDs: [Int32] = [-1, -1]
        guard Darwin.pipe(&pipeFDs) == 0 else {
            let err = errno
            Darwin.close(serverFD)
            _ = Darwin.unlink(path)
            throw KabeIPCError.ioFailed(operation: "pipe", errno: err)
        }
        let wakeReadFD = pipeFDs[0]
        let wakeWriteFD = pipeFDs[1]
        _ = try? UnixSocketTransport.setNonBlocking(wakeReadFD)
        _ = try? UnixSocketTransport.setNonBlocking(wakeWriteFD)

        let identity = UnixSocketTransport.fileIdentity(at: path)
        let loopFinished = DispatchSemaphore(value: 0)

        lock.lock()
        if running {
            lock.unlock()
            Darwin.close(serverFD)
            Darwin.close(wakeReadFD)
            Darwin.close(wakeWriteFD)
            return
        }
        listenFD = serverFD
        wakePipeReadFD = wakeReadFD
        wakePipeWriteFD = wakeWriteFD
        ownedSocketIdentity = identity
        acceptLoopFinished = loopFinished
        running = true
        lock.unlock()

        acceptQueue.async { [weak self] in
            defer { loopFinished.signal() }
            self?.runAcceptLoop(listenFD: serverFD, wakeReadFD: wakeReadFD)
        }
    }

    public func stop() {
        lock.lock()
        let wasRunning = running
        running = false
        let wakeWrite = wakePipeWriteFD
        wakePipeWriteFD = -1
        let clientsToWake = Array(activeClientFDs)
        let loopFinished = acceptLoopFinished
        acceptLoopFinished = nil
        lock.unlock()

        if wakeWrite >= 0 {
            var byte: UInt8 = 1
            _ = Darwin.write(wakeWrite, &byte, 1)
            Darwin.close(wakeWrite)
        }

        for clientFD in clientsToWake {
            _ = Darwin.shutdown(clientFD, SHUT_RDWR)
        }

        if wasRunning, let loopFinished {
            _ = loopFinished.wait(timeout: .now() + .seconds(2))
        }

        lock.lock()
        let serverFD = listenFD
        listenFD = -1
        let wakeRead = wakePipeReadFD
        wakePipeReadFD = -1
        let ownedIdentity = ownedSocketIdentity
        ownedSocketIdentity = nil
        lock.unlock()

        if serverFD >= 0 {
            Darwin.close(serverFD)
        }
        if wakeRead >= 0 {
            Darwin.close(wakeRead)
        }

        if let ownedIdentity {
            let path = socketPath
            if UnixSocketTransport.fileIdentity(at: path) == ownedIdentity {
                _ = Darwin.unlink(path)
            }
        }
    }

    private func runAcceptLoop(listenFD: Int32, wakeReadFD: Int32) {
        while isRunning {
            var fds = [
                pollfd(fd: listenFD, events: Int16(POLLIN), revents: 0),
                pollfd(fd: wakeReadFD, events: Int16(POLLIN), revents: 0),
            ]
            let ready = Darwin.poll(&fds, 2, -1)
            if ready < 0 {
                if errno == EINTR { continue }
                break
            }
            if (fds[1].revents & Int16(POLLIN | POLLHUP | POLLERR | POLLNVAL)) != 0 {
                break
            }
            if (fds[0].revents & Int16(POLLERR | POLLNVAL)) != 0 {
                break
            }
            if (fds[0].revents & Int16(POLLIN)) != 0 {
                drainPendingConnections(listenFD: listenFD)
            }
        }
    }

    private func drainPendingConnections(listenFD: Int32) {
        while isRunning {
            var clientAddr = sockaddr_un()
            var clientLen = socklen_t(MemoryLayout<sockaddr_un>.size)
            let clientFD: Int32 = withUnsafeMutablePointer(to: &clientAddr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                    Darwin.accept(listenFD, sockPtr, &clientLen)
                }
            }
            if clientFD < 0 {
                let err = errno
                if err == EINTR { continue }
                if err == EAGAIN || err == EWOULDBLOCK { break }
                break
            }

            UnixSocketTransport.configureNoSigPipe(clientFD)
            if (try? UnixSocketTransport.setNonBlocking(clientFD)) == nil {
                Darwin.close(clientFD)
                continue
            }

            registerClientFD(clientFD)
            let handler = self.handler
            let ioTimeout = self.clientIOTimeout
            Task.detached(priority: .userInitiated) { [weak self] in
                defer {
                    self?.unregisterClientFD(clientFD)
                    Darwin.close(clientFD)
                }
                await Self.serveClient(
                    fd: clientFD,
                    ioTimeout: ioTimeout,
                    handler: handler
                )
            }
        }
    }

    private func registerClientFD(_ fd: Int32) {
        lock.lock()
        activeClientFDs.insert(fd)
        lock.unlock()
    }

    private func unregisterClientFD(_ fd: Int32) {
        lock.lock()
        activeClientFDs.remove(fd)
        lock.unlock()
    }

    private static func serveClient(
        fd: Int32,
        ioTimeout: TimeInterval,
        handler: RequestHandler
    ) async {
        let decoder = JSONDecoder()
        let encoder = JSONEncoder()

        while !Task.isCancelled {
            let readDeadline = UnixSocketTransport.monotonicNow() + ioTimeout
            let requestData: Data?
            do {
                requestData = try UnixSocketTransport.readFrame(
                    from: fd,
                    deadline: readDeadline,
                    timeout: ioTimeout,
                    allowCleanEOF: true
                )
            } catch {
                return
            }

            guard let requestData else {
                // Peer closed cleanly between frames.
                return
            }

            let response: KabeIPCResponse
            do {
                let request = try decoder.decode(KabeIPCRequest.self, from: requestData)
                response = await handler(request)
            } catch {
                response = .error("Invalid IPC request: \(error.localizedDescription)")
            }

            let responseData: Data
            do {
                responseData = try encoder.encode(response)
            } catch {
                let fallback = KabeIPCResponse.error("Failed to encode IPC response: \(error.localizedDescription)")
                guard let fallbackData = try? encoder.encode(fallback) else { return }
                responseData = fallbackData
            }

            let writeDeadline = UnixSocketTransport.monotonicNow() + ioTimeout
            do {
                try UnixSocketTransport.writeFrame(
                    responseData,
                    to: fd,
                    deadline: writeDeadline,
                    timeout: ioTimeout
                )
            } catch {
                return
            }
        }
    }
}

// MARK: - KabeIPCClient

/// Local Unix-domain-socket JSON-RPC client for communicating with a running Kabe daemon/app instance.
public struct KabeIPCClient: Sendable {
    public let socketURL: URL
    public var socketPath: String { socketURL.path(percentEncoded: false) }

    public init(socketURL: URL = KabeIPC.defaultSocketURL()) {
        self.socketURL = socketURL.standardizedFileURL
    }

    public init(socketPath: String) {
        self.init(socketURL: URL(fileURLWithPath: socketPath))
    }

    /// Synchronously checks whether a Kabe IPC server is listening on the configured socket path.
    public func isServerReachable(timeout: TimeInterval = 0.5) -> Bool {
        guard let fd = try? UnixSocketTransport.connect(path: socketPath, timeout: max(0.05, timeout)) else {
            return false
        }
        Darwin.close(fd)
        return true
    }

    /// Sends one request over a fresh local Unix socket connection and awaits the decoded response.
    public func send(_ request: KabeIPCRequest, timeout: TimeInterval = 3.0) async throws -> KabeIPCResponse {
        let effectiveTimeout = max(0.05, timeout)
        let path = socketPath

        let payload: Data
        do {
            payload = try JSONEncoder().encode(request)
        } catch {
            throw KabeIPCError.encodingFailed(error.localizedDescription)
        }

        let responseData: Data = try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let deadline = UnixSocketTransport.monotonicNow() + effectiveTimeout
                do {
                    let fd = try UnixSocketTransport.connect(path: path, timeout: effectiveTimeout)
                    defer { Darwin.close(fd) }

                    try UnixSocketTransport.writeFrame(
                        payload,
                        to: fd,
                        deadline: deadline,
                        timeout: effectiveTimeout
                    )
                    guard let data = try UnixSocketTransport.readFrame(
                        from: fd,
                        deadline: deadline,
                        timeout: effectiveTimeout,
                        allowCleanEOF: false
                    ) else {
                        throw KabeIPCError.unexpectedEOF
                    }
                    continuation.resume(returning: data)
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }

        do {
            return try JSONDecoder().decode(KabeIPCResponse.self, from: responseData)
        } catch {
            throw KabeIPCError.decodingFailed(error.localizedDescription)
        }
    }
}
