import Foundation
import Synchronization

/// One TCP connection carrying lines. Every line is held back a random 0–40 ms of real time.
final class Wire: Sendable {
    let fd: Int32
    private let queue = DispatchQueue(label: "wire")
    init(fd: Int32) { self.fd = fd }

    func send(_ line: String) {
        queue.async { [fd] in
            usleep(.random(in: 0...40_000))
            let bytes = Array((line + "\n").utf8)
            var sent = 0
            while sent < bytes.count {
                let n = bytes[sent...].withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
                if n <= 0 { return }
                sent += n
            }
        }
    }

    /// After what has been sent.
    func close() { queue.async { [fd] in _ = shutdown(fd, SHUT_RDWR) } }

    func receive(_ handle: @escaping @Sendable ([String]) -> Void, closed: @escaping @Sendable () -> Void) {
        Thread.detachNewThread { [fd] in
            var buffer: [UInt8] = [], chunk = [UInt8](repeating: 0, count: 4096)
            while true {
                let n = read(fd, &chunk, chunk.count)
                if n <= 0 { usleep(.random(in: 0...40_000)); return closed() }
                buffer += chunk[0..<n]
                while let end = buffer.firstIndex(of: 10) {
                    handle(String(decoding: buffer[..<end], as: UTF8.self).components(separatedBy: "|"))
                    buffer.removeSubrange(...end)
                }
            }
        }
    }

    private static func address(_ port: UInt16) -> sockaddr_in {
        var a = sockaddr_in()
        a.sin_family = sa_family_t(AF_INET)
        a.sin_port = port.bigEndian
        a.sin_addr.s_addr = inet_addr("127.0.0.1")
        return a
    }

    static func connect(port: UInt16) -> Wire {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        var a = address(port)
        let result = withUnsafePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
        precondition(result == 0, "connect failed")
        return Wire(fd: fd)
    }

    /// Listens on a free port, and returns it.
    static func listen(_ accepted: @escaping @Sendable (Wire) -> Void) -> UInt16 {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        var a = address(0), size = socklen_t(MemoryLayout<sockaddr_in>.size)
        withUnsafeMutablePointer(to: &a) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                precondition(bind(fd, $0, size) == 0 && Darwin.listen(fd, 8) == 0 && getsockname(fd, $0, &size) == 0)
            }
        }
        Thread.detachNewThread {
            while true {
                let connection = accept(fd, nil, nil)
                if connection < 0 { return }
                accepted(Wire(fd: connection))
            }
        }
        return UInt16(bigEndian: a.sin_port)
    }
}
