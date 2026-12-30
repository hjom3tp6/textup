import Foundation

/// Control socket between TextUp.app and the `textup` CLI.
///
/// Unix socket, JSON lines. The client sends one request, e.g. {"cmd":"run","text":"…","mode":"correct"},
/// and reads replies until one is final:
///   {"type":"delta","text"}             streaming text (run)
///   {"type":"done","ms","warm"}         run finished              (final)
///   {"type":"ok", …data}                command succeeded         (final)
///   {"type":"error","message"}          command or run failed     (final)
///
/// Commands: ping, status, run{text,mode?,prompt?}, show{text?,mode?}, hide, toggle, settings, login,
///           reload, restart-sidecar, login-item{enable?}, quit
enum IPC {
    static var dir: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/textup")
    }
    static var socketPath: String { dir.appendingPathComponent("textup.sock").path }

    static func isFinal(_ msg: [String: Any]) -> Bool {
        ["done", "ok", "error"].contains(msg["type"] as? String ?? "")
    }

    static func encode(_ obj: [String: Any]) -> Data? {
        guard var data = try? JSONSerialization.data(withJSONObject: obj) else { return nil }
        data.append(0x0A)
        return data
    }

    static func makeAddress(_ path: String) -> sockaddr_un? {
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        guard bytes.count < MemoryLayout.size(ofValue: addr.sun_path) else { return nil }
        withUnsafeMutableBytes(of: &addr.sun_path) { buf in
            buf.copyBytes(from: bytes)
            buf[bytes.count] = 0
        }
        return addr
    }

    /// Splits a byte stream into lines.
    struct LineBuffer {
        private var data = Data()
        mutating func append(_ d: Data) { data.append(d) }
        mutating func next() -> Data? {
            guard let nl = data.firstIndex(of: 0x0A) else { return nil }
            let line = data.subdata(in: data.startIndex..<nl)
            data.removeSubrange(data.startIndex...nl)
            return line
        }
    }

    /// Blocking client connection (used by the CLI).
    final class Connection {
        private let fd: Int32
        private var lines = LineBuffer()

        /// nil when the app isn't running.
        init?(timeout: TimeInterval = 5) {
            guard var addr = IPC.makeAddress(IPC.socketPath) else { return nil }
            fd = socket(AF_UNIX, SOCK_STREAM, 0)
            guard fd >= 0 else { return nil }
            var one: Int32 = 1
            setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
            let ok = withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) == 0
                }
            }
            guard ok else { close(fd); return nil }
            setTimeout(timeout)
        }

        deinit { close(fd) }

        func setTimeout(_ seconds: TimeInterval) {
            var tv = timeval(tv_sec: Int(seconds), tv_usec: Int32((seconds - Double(Int(seconds))) * 1_000_000))
            setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        }

        func send(_ obj: [String: Any]) -> Bool {
            guard let data = IPC.encode(obj) else { return false }
            return data.withUnsafeBytes { buf in
                var off = 0
                while off < buf.count {
                    let n = Darwin.write(fd, buf.baseAddress! + off, buf.count - off)
                    if n <= 0 { return false }
                    off += n
                }
                return true
            }
        }

        /// Next reply, or nil on EOF / timeout.
        func receive() -> [String: Any]? {
            while true {
                if let line = lines.next() {
                    if let obj = try? JSONSerialization.jsonObject(with: line) as? [String: Any] { return obj }
                    continue
                }
                var buf = [UInt8](repeating: 0, count: 8192)
                let n = read(fd, &buf, buf.count)
                if n <= 0 { return nil }
                lines.append(Data(buf[0..<n]))
            }
        }
    }
}
