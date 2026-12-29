import Darwin
import Foundation

/// Listens on the control socket (`ControlProtocol.socketURL`) and hands each
/// line to `onLine` on the main queue, in arrival order. Replies are written
/// back on the connection they came from.
///
/// A Unix domain socket with mode 0600: nothing reaches the network, and only
/// this user can connect.
final class ControlServer: @unchecked Sendable {
    typealias LineHandler = @MainActor (Data, _ reply: @escaping @MainActor (Data?) -> Void) -> Void

    enum ServerError: LocalizedError {
        case socket(String)
        case alreadyRunning

        var errorDescription: String? {
            switch self {
            case .socket(let message): return message
            case .alreadyRunning: return "Another MyDAW is already accepting external commands."
            }
        }
    }

    /// Longest accepted line: notes for a whole song fit, a runaway client
    /// does not fill memory.
    static let maximumLineLength = 32 * 1024 * 1024

    private let path: String
    private let onLine: LineHandler
    private let queue = DispatchQueue(label: "MyDAW.control.server")
    private var listenFD: Int32 = -1
    private var acceptSource: DispatchSourceRead?
    private var connections: [Int32: Connection] = [:]

    init(path: String = ControlProtocol.socketURL.path, onLine: @escaping LineHandler) {
        self.path = path
        self.onLine = onLine
    }

    var connectionCount: Int {
        queue.sync { connections.count }
    }

    func start() throws {
        try queue.sync {
            guard listenFD < 0 else { return }
            let directory = (path as NSString).deletingLastPathComponent
            try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)

            if FileManager.default.fileExists(atPath: path) {
                if Self.isListening(path) { throw ServerError.alreadyRunning }
                unlink(path)
            }

            let fd = socket(AF_UNIX, SOCK_STREAM, 0)
            guard fd >= 0 else { throw ServerError.socket("socket() failed: \(String(cString: strerror(errno)))") }
            var address = try Self.address(for: path)
            let bound = withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
                }
            }
            guard bound == 0 else {
                let message = String(cString: strerror(errno))
                close(fd)
                throw ServerError.socket("bind() failed: \(message)")
            }
            chmod(path, 0o600)
            guard listen(fd, 8) == 0 else {
                let message = String(cString: strerror(errno))
                close(fd)
                unlink(path)
                throw ServerError.socket("listen() failed: \(message)")
            }
            _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
            listenFD = fd

            let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
            source.setEventHandler { [weak self] in self?.acceptConnections() }
            source.setCancelHandler { close(fd) }
            source.resume()
            acceptSource = source
        }
    }

    func stop() {
        queue.sync {
            acceptSource?.cancel()
            acceptSource = nil
            if listenFD >= 0 {
                listenFD = -1
                unlink(path)
            }
            for connection in connections.values {
                connection.close()
            }
            connections.removeAll()
        }
    }

    // MARK: Connections

    private func acceptConnections() {
        while true {
            let fd = accept(listenFD, nil, nil)
            guard fd >= 0 else { return }
            var on: Int32 = 1
            setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
            _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
            let connection = Connection(fd: fd, queue: queue, onLine: onLine) { [weak self] in
                self?.connections.removeValue(forKey: fd)
            }
            connections[fd] = connection
            connection.start()
        }
    }

    /// One client: reads lines, writes replies (in its own order).
    private final class Connection: @unchecked Sendable {
        let fd: Int32
        private let queue: DispatchQueue
        private let onLine: LineHandler
        private let onClose: () -> Void
        private var readSource: DispatchSourceRead?
        private var buffer = Data()
        /// Bytes of `buffer` already searched for a newline, so a long line
        /// arriving in many chunks is not searched from its start each time.
        private var scannedCount = 0
        private var pendingOutput = Data()
        private var writeSource: DispatchSourceWrite?
        private var isClosed = false

        init(fd: Int32, queue: DispatchQueue, onLine: @escaping LineHandler, onClose: @escaping () -> Void) {
            self.fd = fd
            self.queue = queue
            self.onLine = onLine
            self.onClose = onClose
        }

        func start() {
            let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
            source.setEventHandler { [weak self] in self?.readAvailable() }
            readSource = source
            source.resume()
        }

        private func readAvailable() {
            var chunk = [UInt8](repeating: 0, count: 64 * 1024)
            while true {
                let count = read(fd, &chunk, chunk.count)
                if count > 0 {
                    buffer.append(chunk, count: count)
                    deliverLines()
                    if isClosed { return }
                    continue
                }
                if count == 0 || (errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR) {
                    deliverLines()
                    close()
                    return
                }
                if errno == EINTR { continue }
                break
            }
            deliverLines()
        }

        private func deliverLines() {
            while true {
                let searchStart = buffer.startIndex + scannedCount
                guard let newline = buffer[searchStart...].firstIndex(of: 0x0A) else {
                    scannedCount = buffer.count
                    if buffer.count > ControlServer.maximumLineLength { close() }
                    return
                }
                let line = buffer.subdata(in: buffer.startIndex..<newline)
                buffer = buffer.subdata(in: buffer.index(after: newline)..<buffer.endIndex)
                scannedCount = 0
                let trimmed = line.last == 0x0D ? line.dropLast() : line
                guard !trimmed.isEmpty else { continue }
                let payload = Data(trimmed)
                let onLine = self.onLine
                // The main queue keeps the order; the handler queues the
                // command synchronously.
                DispatchQueue.main.async { [weak self] in
                    onMainThread {
                        onLine(payload) { response in
                            guard let response else { return }
                            self?.send(response)
                        }
                    }
                }
            }
        }

        func send(_ response: Data) {
            queue.async { [weak self] in
                guard let self, !self.isClosed else { return }
                self.pendingOutput.append(response)
                self.pendingOutput.append(0x0A)
                self.flush()
            }
        }

        private func flush() {
            while !pendingOutput.isEmpty {
                let written = pendingOutput.withUnsafeBytes { bytes in
                    write(fd, bytes.baseAddress, bytes.count)
                }
                if written > 0 {
                    pendingOutput = Data(pendingOutput.dropFirst(written))
                    continue
                }
                if written < 0 && (errno == EAGAIN || errno == EWOULDBLOCK) {
                    // The client reads slowly: wait until it can take more.
                    if writeSource == nil {
                        let source = DispatchSource.makeWriteSource(fileDescriptor: fd, queue: queue)
                        source.setEventHandler { [weak self] in self?.flush() }
                        writeSource = source
                        source.resume()
                    }
                    return
                }
                if written < 0 && errno == EINTR { continue }
                close()
                return
            }
            writeSource?.cancel()
            writeSource = nil
        }

        func close() {
            guard !isClosed else { return }
            isClosed = true
            writeSource?.cancel()
            writeSource = nil
            let fd = self.fd
            if let readSource {
                readSource.setCancelHandler { Darwin.close(fd) }
                readSource.cancel()
            } else {
                Darwin.close(fd)
            }
            readSource = nil
            onClose()
        }
    }

    // MARK: Helpers

    private static func address(for path: String) throws -> sockaddr_un {
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        let capacity = MemoryLayout.size(ofValue: address.sun_path)
        guard bytes.count < capacity else {
            throw ServerError.socket("The socket path is too long: \(path)")
        }
        withUnsafeMutableBytes(of: &address.sun_path) { buffer in
            buffer.copyBytes(from: bytes)
            buffer[bytes.count] = 0
        }
        return address
    }

    /// Whether something accepts connections at `path` (another MyDAW).
    private static func isListening(_ path: String) -> Bool {
        guard var address = try? address(for: path) else { return false }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        return result == 0
    }
}
