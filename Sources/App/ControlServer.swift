import Foundation

/// Listens on IPC.socketPath for `textup` CLI requests. Everything runs on the main queue.
final class ControlServer {
    final class Client {
        let fd: Int32
        fileprivate var source: DispatchSourceRead?
        fileprivate var lines = IPC.LineBuffer()
        fileprivate var handled = false
        private(set) var closed = false
        /// Called once when the CLI disconnects (e.g. Ctrl-C during a run).
        var onClose: (() -> Void)?

        fileprivate init(fd: Int32) { self.fd = fd }

        func send(_ obj: [String: Any]) {
            guard !closed, let data = IPC.encode(obj) else { return }
            data.withUnsafeBytes { buf in
                var off = 0
                while off < buf.count {
                    let n = write(fd, buf.baseAddress! + off, buf.count - off)
                    if n <= 0 { break }
                    off += n
                }
            }
            if IPC.isFinal(obj) { close() }
        }

        func ok(_ data: [String: Any] = [:]) { send(data.merging(["type": "ok"]) { $1 }) }
        func fail(_ message: String) { send(["type": "error", "message": message]) }

        func close() {
            guard !closed else { return }
            closed = true
            source?.cancel() // the cancel handler closes the fd
            source = nil
            let cb = onClose
            onClose = nil
            cb?()
        }
    }

    /// Request → handler. The handler must eventually send a final reply (ok / done / error).
    var onRequest: (([String: Any], Client) -> Void)?

    private var listenFD: Int32 = -1
    private var listenSource: DispatchSourceRead?
    private var clients: [Int32: Client] = [:]

    /// Returns an error message, or nil on success.
    func start() -> String? {
        let path = IPC.socketPath
        try? FileManager.default.createDirectory(at: IPC.dir, withIntermediateDirectories: true)
        unlink(path)
        guard var addr = IPC.makeAddress(path) else { return "socket 路徑太長：\(path)" }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return "socket() 失敗：\(errno)" }
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) == 0
            }
        }
        guard bound, listen(fd, 16) == 0 else {
            close(fd)
            return "bind/listen \(path) 失敗：\(String(cString: strerror(errno)))"
        }
        chmod(path, 0o600)
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
        listenFD = fd
        let src = DispatchSource.makeReadSource(fileDescriptor: fd, queue: .main)
        src.setEventHandler { [weak self] in self?.acceptClients() }
        src.setCancelHandler { close(fd) }
        src.resume()
        listenSource = src
        return nil
    }

    func stop() {
        listenSource?.cancel()
        listenSource = nil
        for c in clients.values { c.close() }
        unlink(IPC.socketPath)
    }

    private func acceptClients() {
        while true {
            let cfd = accept(listenFD, nil, nil)
            if cfd < 0 { return }
            var one: Int32 = 1
            setsockopt(cfd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
            let client = Client(fd: cfd)
            let src = DispatchSource.makeReadSource(fileDescriptor: cfd, queue: .main)
            src.setEventHandler { [weak self, weak client] in
                guard let self, let client else { return }
                self.read(client)
            }
            src.setCancelHandler { [weak self] in
                close(cfd)
                self?.clients[cfd] = nil
            }
            client.source = src
            clients[cfd] = client
            src.resume()
        }
    }

    private func read(_ c: Client) {
        var buf = [UInt8](repeating: 0, count: 65536)
        let n = Darwin.read(c.fd, &buf, buf.count)
        if n <= 0 { return c.close() }
        // One request per connection; anything after it is ignored. EOF still closes (and cancels).
        guard !c.handled else { return }
        c.lines.append(Data(buf[0..<n]))
        guard let line = c.lines.next() else { return }
        c.handled = true
        guard let req = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else {
            return c.fail("看不懂的請求")
        }
        onRequest?(req, c)
    }
}
