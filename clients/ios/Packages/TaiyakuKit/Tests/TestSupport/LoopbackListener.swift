import Foundation

/// A socket listening on a port of 127.0.0.1 that the system picks. The caller closes it.
public func listenOnLoopback() throws -> (descriptor: Int32, port: UInt16) {
    let descriptor = socket(AF_INET, SOCK_STREAM, 0)
    var address = sockaddr_in()
    address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    address.sin_family = sa_family_t(AF_INET)
    address.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
    var length = socklen_t(MemoryLayout<sockaddr_in>.size)
    let isListening = withUnsafeMutablePointer(to: &address) { pointer in
        pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            bind(descriptor, $0, length) == 0
                && listen(descriptor, 32) == 0
                && getsockname(descriptor, $0, &length) == 0
        }
    }
    guard descriptor >= 0, isListening else {
        throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
    }
    return (descriptor, UInt16(bigEndian: address.sin_port))
}
