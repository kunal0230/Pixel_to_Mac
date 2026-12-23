import Foundation
import Darwin

public enum BeamlineError: Error, LocalizedError, Sendable {
    case connectionFailed(String)
    case connectionClosed
    case protocolViolation(String)
    case authFailed(String)
    case rejected(String)
    case cancelled
    case ioError(String)
    case noCompatibleEndpoint(String)

    public var errorDescription: String? {
        switch self {
        case .connectionFailed(let msg): return msg
        case .connectionClosed: return "Connection closed"
        case .protocolViolation(let msg): return "Protocol error: \(msg)"
        case .authFailed(let msg): return "Authentication failed: \(msg)"
        case .rejected(let msg): return "Transfer rejected: \(msg)"
        case .cancelled: return "Transfer cancelled"
        case .ioError(let msg): return msg
        case .noCompatibleEndpoint(let msg): return msg
        }
    }
}

/// High-throughput POSIX TCP socket wrapper with IPv4/IPv6 dual-stack & link-local scope support.
public final class TcpSocket: @unchecked Sendable {
    public private(set) var fd: Int32
    private let stateLock = NSLock()
    private var closed = false
    public let remoteHost: String
    public let remotePort: UInt16
    public let interfaceName: String?

    public init(fd: Int32, remoteHost: String, remotePort: UInt16, interfaceName: String? = nil) {
        self.fd = fd
        self.remoteHost = remoteHost
        self.remotePort = remotePort
        self.interfaceName = interfaceName
        Self.tune(fd: fd, bufferBytes: BeamlineConstants.defaultSocketBufferBytes)
    }

    deinit {
        close()
    }

    public static func tune(fd: Int32, bufferBytes: Int) {
        var one: Int32 = 1
        setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(fd, SOL_SOCKET, SO_KEEPALIVE, &one, socklen_t(MemoryLayout<Int32>.size))
        var tos: Int32 = 0x10 // IPTOS_LOWDELAY / interactive throughput hint (WMM AC_VI/best-effort)
        _ = setsockopt(fd, IPPROTO_IP, IP_TOS, &tos, socklen_t(MemoryLayout<Int32>.size))
        _ = setsockopt(fd, IPPROTO_IPV6, IPV6_TCLASS, &tos, socklen_t(MemoryLayout<Int32>.size))

        // Try requested large buffer and step down gracefully if kernel rejects.
        var size = Int32(bufferBytes)
        while size >= 262_144 {
            let r1 = setsockopt(fd, SOL_SOCKET, SO_SNDBUF, &size, socklen_t(MemoryLayout<Int32>.size))
            let r2 = setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &size, socklen_t(MemoryLayout<Int32>.size))
            if r1 == 0 && r2 == 0 { break }
            size /= 2
        }
    }

    public static func connect(
        host: String,
        port: UInt16,
        interfaceName: String? = nil,
        timeoutSeconds: Double = 6.0,
        bufferBytes: Int = BeamlineConstants.defaultSocketBufferBytes
    ) throws -> TcpSocket {
        // Append IPv6 zone scope if link-local address lacks one and we know interfaceName.
        var resolvedHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
        if resolvedHost.hasPrefix("["), resolvedHost.hasSuffix("]") {
            resolvedHost = String(resolvedHost.dropFirst().dropLast())
        }
        if resolvedHost.lowercased().hasPrefix("fe80:"),
           !resolvedHost.contains("%"),
           let iface = interfaceName, !iface.isEmpty {
            resolvedHost = "\(resolvedHost)%\(iface)"
        }

        var hints = addrinfo()
        hints.ai_family = AF_UNSPEC
        hints.ai_socktype = SOCK_STREAM
        hints.ai_protocol = IPPROTO_TCP

        var resultPtr: UnsafeMutablePointer<addrinfo>?
        let portStr = String(port)
        let rc = getaddrinfo(resolvedHost, portStr, &hints, &resultPtr)
        guard rc == 0, let first = resultPtr else {
            let errText = String(cString: gai_strerror(rc))
            throw BeamlineError.connectionFailed("Cannot resolve \(resolvedHost):\(port) (\(errText))")
        }
        defer { freeaddrinfo(resultPtr) }

        var lastErrno: Int32 = 0
        var ptr: UnsafeMutablePointer<addrinfo>? = first
        while let info = ptr {
            let sock = Darwin.socket(info.pointee.ai_family, info.pointee.ai_socktype, info.pointee.ai_protocol)
            if sock < 0 {
                lastErrno = errno
                ptr = info.pointee.ai_next
                continue
            }

            Self.tune(fd: sock, bufferBytes: bufferBytes)

            // Non-blocking connect with poll timeout
            let origFlags = fcntl(sock, F_GETFL, 0)
            _ = fcntl(sock, F_SETFL, origFlags | O_NONBLOCK)

            let connRC = Darwin.connect(sock, info.pointee.ai_addr, info.pointee.ai_addrlen)
            var connected = false
            if connRC == 0 {
                connected = true
            } else if errno == EINPROGRESS {
                var pfd = pollfd(fd: sock, events: Int16(POLLOUT), revents: 0)
                let timeoutMs = Int32(max(100.0, timeoutSeconds * 1000.0))
                let pr = Darwin.poll(&pfd, 1, timeoutMs)
                if pr > 0 {
                    var soErr: Int32 = 0
                    var len = socklen_t(MemoryLayout<Int32>.size)
                    if getsockopt(sock, SOL_SOCKET, SO_ERROR, &soErr, &len) == 0 && soErr == 0 {
                        connected = true
                    } else {
                        lastErrno = soErr == 0 ? ECONNREFUSED : soErr
                    }
                } else {
                    lastErrno = pr == 0 ? ETIMEDOUT : errno
                }
            } else {
                lastErrno = errno
            }

            if connected {
                _ = fcntl(sock, F_SETFL, origFlags)
                let iface = interfaceName ?? LinkInspector.inferInterface(forRemoteHost: resolvedHost)
                return TcpSocket(fd: sock, remoteHost: resolvedHost, remotePort: port, interfaceName: iface)
            }

            Darwin.close(sock)
            ptr = info.pointee.ai_next
        }

        throw BeamlineError.connectionFailed(
            "Unable to connect to \(resolvedHost):\(port) (\(String(cString: strerror(lastErrno))))"
        )
    }

    public func close() {
        stateLock.lock()
        if closed {
            stateLock.unlock()
            return
        }
        closed = true
        let f = fd
        fd = -1
        stateLock.unlock()
        if f >= 0 {
            Darwin.shutdown(f, SHUT_RDWR)
            Darwin.close(f)
        }
    }

    public var isClosed: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return closed
    }

    private func currentFD() -> Int32 {
        stateLock.lock()
        defer { stateLock.unlock() }
        return closed ? -1 : fd
    }

    public func writeAll(_ bytes: UnsafeRawPointer, count: Int) throws {
        guard count > 0 else { return }
        let f = currentFD()
        guard f >= 0 else { throw BeamlineError.connectionClosed }
        var sent = 0
        while sent < count {
            let n = Darwin.send(f, bytes.advanced(by: sent), count - sent, 0)
            if n < 0 {
                if errno == EINTR { continue }
                throw BeamlineError.ioError("Socket send failed: \(String(cString: strerror(errno)))")
            }
            if n == 0 {
                throw BeamlineError.connectionClosed
            }
            sent += n
        }
    }

    public func writeAll(_ data: Data) throws {
        try data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress, raw.count > 0 else { return }
            try writeAll(base, count: raw.count)
        }
    }

    public func writeAll(_ bytes: [UInt8]) throws {
        try bytes.withUnsafeBytes { raw in
            guard let base = raw.baseAddress, raw.count > 0 else { return }
            try writeAll(base, count: raw.count)
        }
    }

    /// Zero-copy scatter-gather send coalescing header + payload in one kernel call.
    public func writeHeaderAndPayload(header: Data, payload: Data) throws {
        let f = currentFD()
        guard f >= 0 else { throw BeamlineError.connectionClosed }
        try header.withUnsafeBytes { hRaw in
            try payload.withUnsafeBytes { pRaw in
                var iov = [
                    iovec(iov_base: UnsafeMutableRawPointer(mutating: hRaw.baseAddress), iov_len: hRaw.count),
                    iovec(iov_base: UnsafeMutableRawPointer(mutating: pRaw.baseAddress), iov_len: pRaw.count),
                ]
                var iovIdx = 0
                while iovIdx < 2 {
                    let count = Int32(2 - iovIdx)
                    let n = iov.withUnsafeMutableBufferPointer { buf -> ssize_t in
                        Darwin.writev(f, buf.baseAddress!.advanced(by: iovIdx), count)
                    }
                    if n < 0 {
                        if errno == EINTR { continue }
                        throw BeamlineError.ioError("Socket writev failed: \(String(cString: strerror(errno)))")
                    }
                    if n == 0 {
                        throw BeamlineError.connectionClosed
                    }
                    var consumed = n
                    while iovIdx < 2 && consumed >= iov[iovIdx].iov_len {
                        consumed -= iov[iovIdx].iov_len
                        iovIdx += 1
                    }
                    if iovIdx < 2 && consumed > 0 {
                        iov[iovIdx].iov_base = iov[iovIdx].iov_base?.advanced(by: consumed)
                        iov[iovIdx].iov_len -= consumed
                    }
                }
            }
        }
    }

    /// Zero-copy macOS kernel `sendfile()` sending a chunk header + file range directly from page cache.
    public func sendfileChunk(header: Data, fileFD: Int32, fileOffset: UInt64, length: Int) throws {
        let sockFD = currentFD()
        guard sockFD >= 0 else { throw BeamlineError.connectionClosed }

        var remainingHeader = header
        var currentOffset = off_t(fileOffset)
        var remainingBytes = off_t(length)

        while remainingHeader.count > 0 || remainingBytes > 0 {
            var sentLen: off_t = remainingBytes
            let rc: Int32
            if !remainingHeader.isEmpty {
                rc = remainingHeader.withUnsafeBytes { hRaw in
                    var hdrIov = iovec(
                        iov_base: UnsafeMutableRawPointer(mutating: hRaw.baseAddress),
                        iov_len: hRaw.count
                    )
                    return withUnsafeMutablePointer(to: &hdrIov) { iovPtr in
                        var hdtr = sf_hdtr(headers: iovPtr, hdr_cnt: 1, trailers: nil, trl_cnt: 0)
                        return Darwin.sendfile(fileFD, sockFD, currentOffset, &sentLen, &hdtr, 0)
                    }
                }
            } else {
                rc = Darwin.sendfile(fileFD, sockFD, currentOffset, &sentLen, nil, 0)
            }

            if sentLen > 0 {
                let totalSent = Int64(sentLen)
                if !remainingHeader.isEmpty {
                    let hdrConsumed = Int(min(Int64(remainingHeader.count), totalSent))
                    remainingHeader.removeFirst(hdrConsumed)
                    let fileConsumed = totalSent - Int64(hdrConsumed)
                    currentOffset += off_t(fileConsumed)
                    remainingBytes -= off_t(fileConsumed)
                } else {
                    currentOffset += off_t(totalSent)
                    remainingBytes -= off_t(totalSent)
                }
            }

            if rc == -1 {
                if errno == EAGAIN || errno == EINTR { continue }
                throw BeamlineError.ioError("sendfile failed: \(String(cString: strerror(errno)))")
            }
            if sentLen == 0 && remainingBytes > 0 && remainingHeader.isEmpty {
                throw BeamlineError.connectionClosed
            }
        }
    }

    public func readExact(into buffer: UnsafeMutableRawPointer, count: Int) throws {
        guard count > 0 else { return }
        let f = currentFD()
        guard f >= 0 else { throw BeamlineError.connectionClosed }
        var received = 0
        while received < count {
            let n = Darwin.recv(f, buffer.advanced(by: received), count - received, 0)
            if n < 0 {
                if errno == EINTR { continue }
                throw BeamlineError.ioError("Socket recv failed: \(String(cString: strerror(errno)))")
            }
            if n == 0 {
                throw BeamlineError.connectionClosed
            }
            received += n
        }
    }

    public func readExact(count: Int) throws -> Data {
        guard count > 0 else { return Data() }
        var data = Data(count: count)
        try data.withUnsafeMutableBytes { raw in
            guard let base = raw.baseAddress else { return }
            try readExact(into: base, count: count)
        }
        return data
    }

    public func readUInt8() throws -> UInt8 {
        var b: UInt8 = 0
        try withUnsafeMutableBytes(of: &b) { raw in
            guard let base = raw.baseAddress else { return }
            try readExact(into: base, count: 1)
        }
        return b
    }

    // MARK: - Control Framing

    public func sendControlFrame<T: Encodable>(type: ControlFrameType, payload: T) throws {
        let json = try JSONEncoder().encode(payload)
        guard json.count <= BeamlineConstants.maxControlFrameBytes else {
            throw BeamlineError.protocolViolation("Control frame too large")
        }
        var header = Data(capacity: 5)
        header.append(type.rawValue)
        header.appendBE(UInt32(json.count))
        try writeAll(header)
        try writeAll(json)
    }

    public func receiveControlFrame() throws -> (type: ControlFrameType, payload: Data) {
        let header = try readExact(count: 5)
        guard let type = ControlFrameType(rawValue: header[header.startIndex]) else {
            throw BeamlineError.protocolViolation("Unknown control frame type \(header[header.startIndex])")
        }
        let len = Int(header.readUInt32BE(at: 1))
        guard len <= BeamlineConstants.maxControlFrameBytes else {
            throw BeamlineError.protocolViolation("Control frame exceeds max length: \(len)")
        }
        let payload = try readExact(count: len)
        return (type, payload)
    }
}

/// Dual-stack TCP server accepting both IPv4 & IPv6 clients (including Thunderbolt Bridge link-local).
public final class TcpServer: @unchecked Sendable {
    private var listenFd: Int32 = -1
    private let lock = NSLock()
    private var running = false
    public private(set) var boundPort: UInt16 = 0

    public init() {}

    deinit {
        stop()
    }

    public func start(port: UInt16) throws -> UInt16 {
        lock.lock()
        defer { lock.unlock() }
        guard !running else { return boundPort }

        // Prefer dual-stack IPv6 socket (accepts IPv4-mapped addresses too).
        var fd = Darwin.socket(AF_INET6, SOCK_STREAM, IPPROTO_TCP)
        var useIPv6 = true
        if fd < 0 {
            fd = Darwin.socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
            useIPv6 = false
        }
        guard fd >= 0 else {
            throw BeamlineError.ioError("Failed to create server socket: errno \(errno)")
        }

        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))
        if useIPv6 {
            var zero: Int32 = 0
            setsockopt(fd, IPPROTO_IPV6, IPV6_V6ONLY, &zero, socklen_t(MemoryLayout<Int32>.size))
        }

        let bindRC: Int32
        if useIPv6 {
            var addr = sockaddr_in6()
            addr.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
            addr.sin6_family = sa_family_t(AF_INET6)
            addr.sin6_port = port.bigEndian
            addr.sin6_addr = in6addr_any
            bindRC = withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in6>.size))
                }
            }
        } else {
            var addr = sockaddr_in()
            addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_port = port.bigEndian
            addr.sin_addr = in_addr(s_addr: INADDR_ANY)
            bindRC = withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
        }

        guard bindRC == 0 else {
            let err = errno
            Darwin.close(fd)
            throw BeamlineError.ioError("Failed to bind port \(port): \(String(cString: strerror(err)))")
        }

        guard Darwin.listen(fd, 64) == 0 else {
            let err = errno
            Darwin.close(fd)
            throw BeamlineError.ioError("Failed to listen on port \(port): \(String(cString: strerror(err)))")
        }

        // Read back actual port (important when port == 0 in unit tests).
        if useIPv6 {
            var addr = sockaddr_in6()
            var len = socklen_t(MemoryLayout<sockaddr_in6>.size)
            _ = withUnsafeMutablePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    getsockname(fd, $0, &len)
                }
            }
            boundPort = UInt16(bigEndian: addr.sin6_port)
        } else {
            var addr = sockaddr_in()
            var len = socklen_t(MemoryLayout<sockaddr_in>.size)
            _ = withUnsafeMutablePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    getsockname(fd, $0, &len)
                }
            }
            boundPort = UInt16(bigEndian: addr.sin_port)
        }

        listenFd = fd
        running = true
        return boundPort
    }

    public func acceptClient() -> TcpSocket? {
        lock.lock()
        let fd = listenFd
        let isRunning = running
        lock.unlock()
        guard isRunning, fd >= 0 else { return nil }

        var storage = sockaddr_storage()
        var len = socklen_t(MemoryLayout<sockaddr_storage>.size)
        let clientFd = withUnsafeMutablePointer(to: &storage) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.accept(fd, $0, &len)
            }
        }
        guard clientFd >= 0 else { return nil }

        let (host, port) = Self.extractHostPort(from: &storage, length: len)
        let iface = Self.extractLocalInterface(forSocket: clientFd)
        return TcpSocket(fd: clientFd, remoteHost: host, remotePort: port, interfaceName: iface)
    }

    public func stop() {
        lock.lock()
        guard running else {
            lock.unlock()
            return
        }
        running = false
        let fd = listenFd
        listenFd = -1
        lock.unlock()
        if fd >= 0 {
            Darwin.shutdown(fd, SHUT_RDWR)
            Darwin.close(fd)
        }
    }

    private static func extractHostPort(from storage: inout sockaddr_storage, length: socklen_t) -> (String, UInt16) {
        var hostBuf = [CChar](repeating: 0, count: Int(NI_MAXHOST))
        var servBuf = [CChar](repeating: 0, count: Int(NI_MAXSERV))
        let rc = withUnsafePointer(to: &storage) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getnameinfo(
                    $0,
                    length,
                    &hostBuf,
                    socklen_t(hostBuf.count),
                    &servBuf,
                    socklen_t(servBuf.count),
                    NI_NUMERICHOST | NI_NUMERICSERV
                )
            }
        }
        guard rc == 0 else { return ("unknown", 0) }
        var host = String(cString: hostBuf)
        if host.hasPrefix("::ffff:") {
            host = String(host.dropFirst(7))
        }
        let port = UInt16(String(cString: servBuf)) ?? 0
        return (host, port)
    }

    private static func extractLocalInterface(forSocket fd: Int32) -> String? {
        var local = sockaddr_storage()
        var len = socklen_t(MemoryLayout<sockaddr_storage>.size)
        guard withUnsafeMutablePointer(to: &local, {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getsockname(fd, $0, &len)
            }
        }) == 0 else { return nil }
        let (localHost, _) = extractHostPort(from: &local, length: len)
        return LinkInspector.interfaceName(forLocalAddress: localHost)
    }
}

/// Positional thread-safe file I/O using POSIX pread/pwrite.
public enum PositionalFileIO {
    public static func openForReading(path: String, noCache: Bool = false) throws -> Int32 {
        let fd = Darwin.open(path, O_RDONLY)
        guard fd >= 0 else {
            throw BeamlineError.ioError("Failed to open '\(path)' for reading: \(String(cString: strerror(errno)))")
        }
        if noCache {
            _ = fcntl(fd, F_NOCACHE, 1)
        }
        return fd
    }

    public static func openForWriting(path: String, preallocateSize: UInt64, noCache: Bool = false) throws -> Int32 {
        let parent = (path as NSString).deletingLastPathComponent
        try FileManager.default.createDirectory(atPath: parent, withIntermediateDirectories: true)
        let fd = Darwin.open(path, O_CREAT | O_RDWR, 0o644)
        guard fd >= 0 else {
            throw BeamlineError.ioError("Failed to open '\(path)' for writing: \(String(cString: strerror(errno)))")
        }
        if noCache {
            _ = fcntl(fd, F_NOCACHE, 1)
        }
        if preallocateSize > 0 {
            var st = stat()
            if fstat(fd, &st) == 0 && UInt64(st.st_size) < preallocateSize {
                _ = ftruncate(fd, off_t(preallocateSize))
            }
        }
        return fd
    }

    public static func preadAll(fd: Int32, offset: UInt64, length: Int) throws -> Data {
        var data = Data(count: length)
        var total = 0
        try data.withUnsafeMutableBytes { raw in
            guard let base = raw.baseAddress else { return }
            while total < length {
                let n = Darwin.pread(fd, base.advanced(by: total), length - total, off_t(offset) + off_t(total))
                if n < 0 {
                    if errno == EINTR { continue }
                    throw BeamlineError.ioError("pread failed at offset \(offset): \(String(cString: strerror(errno)))")
                }
                if n == 0 {
                    throw BeamlineError.ioError("Unexpected EOF reading at offset \(offset)")
                }
                total += n
            }
        }
        return data
    }

    public static func pwriteAll(fd: Int32, offset: UInt64, data: Data) throws {
        var total = 0
        let length = data.count
        try data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            while total < length {
                let n = Darwin.pwrite(fd, base.advanced(by: total), length - total, off_t(offset) + off_t(total))
                if n < 0 {
                    if errno == EINTR { continue }
                    throw BeamlineError.ioError("pwrite failed at offset \(offset): \(String(cString: strerror(errno)))")
                }
                total += n
            }
        }
    }
}
