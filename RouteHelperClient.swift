import Foundation
import Dispatch
import Darwin

enum RouteHelperClientError: LocalizedError {
    case unavailable(Int32)
    case untrustedServer
    case cancelled
    case timedOut
    case messageTooLarge
    case invalidResponse
    case transport(String, Int32)
    case notPrepared(String)

    var errorDescription: String? {
        switch self {
        case .unavailable(let code):
            return "The routing helper is unavailable (\(String(cString: strerror(code)))). Open Routing Helper Setup for installation or access instructions."
        case .untrustedServer:
            return "The routing service did not authenticate as a root-owned helper. No request was sent."
        case .cancelled:
            return "Operation cancelled."
        case .timedOut:
            return "The routing helper did not respond in time. Its current routing state is unknown."
        case .messageTooLarge:
            return "The routing helper returned an oversized response."
        case .invalidResponse:
            return "The routing helper returned an invalid or incompatible response. Update the app and helper together."
        case .transport(let operation, let code):
            return "Routing helper \(operation) failed (\(String(cString: strerror(code))))."
        case .notPrepared(let message):
            return message
        }
    }
}

// Call only from a background queue. The complete transaction has one monotonic
// deadline, including connect, writes, and reads. No shell or configurable paths
// cross this interface, and the server's peer credentials are checked before
// sending even a status request.
struct RouteHelperClient {
    func request(_ action: RouteHelperAction, timeout: TimeInterval = 4,
                 cancellation: CancellationToken? = nil) throws -> RouteHelperResponse {
        if cancellation?.isCancelled == true { throw RouteHelperClientError.cancelled }
        let boundedTimeout = min(4, max(0.1, timeout))
        let deadline = DispatchTime.now().uptimeNanoseconds + UInt64(boundedTimeout * 1_000_000_000)
        let wakePipe = try CancelWakePipe(cancellation: cancellation)
        defer { wakePipe.close() }
        if cancellation?.isCancelled == true { throw RouteHelperClientError.cancelled }

        let descriptor = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard descriptor >= 0 else { throw RouteHelperClientError.transport("socket creation", errno) }
        defer { Darwin.close(descriptor) }

        guard fcntl(descriptor, F_SETFD, FD_CLOEXEC) == 0 else {
            throw RouteHelperClientError.transport("socket setup", errno)
        }
        let flags = fcntl(descriptor, F_GETFL)
        guard flags >= 0, fcntl(descriptor, F_SETFL, flags | O_NONBLOCK) == 0 else {
            throw RouteHelperClientError.transport("socket setup", errno)
        }
        var noSignal: Int32 = 1
        guard setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &noSignal,
                         socklen_t(MemoryLayout<Int32>.size)) == 0 else {
            throw RouteHelperClientError.transport("socket setup", errno)
        }

        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        let path = Array(RouteHelperLocation.socketPath.utf8CString)
        guard path.count <= MemoryLayout.size(ofValue: address.sun_path) else {
            throw RouteHelperClientError.invalidResponse
        }
        withUnsafeMutableBytes(of: &address.sun_path) { destination in
            path.withUnsafeBufferPointer { source in
                destination.baseAddress!.copyMemory(from: source.baseAddress!, byteCount: path.count)
            }
        }
        let connection = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        if connection != 0 {
            guard errno == EINPROGRESS else { throw RouteHelperClientError.unavailable(errno) }
            try wait(descriptor, events: Int16(POLLOUT), deadline: deadline,
                     cancelFD: wakePipe.readFD, cancellation: cancellation)
            var socketError: Int32 = 0
            var errorLength = socklen_t(MemoryLayout<Int32>.size)
            guard getsockopt(descriptor, SOL_SOCKET, SO_ERROR, &socketError, &errorLength) == 0 else {
                throw RouteHelperClientError.transport("connection check", errno)
            }
            guard socketError == 0 else { throw RouteHelperClientError.unavailable(socketError) }
        }

        var peerUID: uid_t = uid_t.max
        var peerGID: gid_t = gid_t.max
        guard getpeereid(descriptor, &peerUID, &peerGID) == 0, peerUID == 0 else {
            throw RouteHelperClientError.untrustedServer
        }

        var payload = try JSONEncoder().encode(RouteHelperRequest(action: action))
        payload.append(0x0a)
        guard payload.count <= RouteHelperLocation.maximumMessageBytes else {
            throw RouteHelperClientError.messageTooLarge
        }
        var offset = 0
        while offset < payload.count {
            try wait(descriptor, events: Int16(POLLOUT), deadline: deadline,
                     cancelFD: wakePipe.readFD, cancellation: cancellation)
            let written = payload.withUnsafeBytes { bytes in
                Darwin.send(descriptor, bytes.baseAddress!.advanced(by: offset), payload.count - offset, 0)
            }
            if written > 0 { offset += written; continue }
            if written < 0 && (errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK) { continue }
            throw RouteHelperClientError.transport("write", written == 0 ? EPIPE : errno)
        }

        var received = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            try wait(descriptor, events: Int16(POLLIN), deadline: deadline,
                     cancelFD: wakePipe.readFD, cancellation: cancellation)
            let count = buffer.withUnsafeMutableBytes { bytes in
                Darwin.recv(descriptor, bytes.baseAddress!, bytes.count, 0)
            }
            if count < 0 && (errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK) { continue }
            guard count > 0 else { throw RouteHelperClientError.invalidResponse }
            received.append(contentsOf: buffer.prefix(count))
            guard received.count <= RouteHelperLocation.maximumMessageBytes else {
                throw RouteHelperClientError.messageTooLarge
            }
            guard let newline = received.firstIndex(of: 0x0a) else { continue }
            // This connection carries exactly one response, never a stream.
            guard received[received.index(after: newline)...].allSatisfy({ $0 == 0x0a || $0 == 0x0d || $0 == 0x20 }) else {
                throw RouteHelperClientError.invalidResponse
            }
            let response: RouteHelperResponse
            do { response = try JSONDecoder().decode(RouteHelperResponse.self, from: received[..<newline]) }
            catch { throw RouteHelperClientError.invalidResponse }
            guard response.version == 1, (response.status?.protocolVersion ?? 1) == 1,
                  !response.ok || response.status != nil else {
                throw RouteHelperClientError.invalidResponse
            }
            return response
        }
    }

    private func wait(_ descriptor: Int32, events: Int16, deadline: UInt64,
                      cancelFD: Int32, cancellation: CancellationToken?) throws {
        while true {
            if cancellation?.isCancelled == true { throw RouteHelperClientError.cancelled }
            let now = DispatchTime.now().uptimeNanoseconds
            guard now < deadline else { throw RouteHelperClientError.timedOut }
            let milliseconds = Int32(min(UInt64(Int32.max), (deadline - now + 999_999) / 1_000_000))
            var fds: [pollfd] = [pollfd(fd: descriptor, events: events, revents: 0)]
            if cancelFD >= 0 {
                fds.append(pollfd(fd: cancelFD, events: Int16(POLLIN), revents: 0))
            }
            let result = fds.withUnsafeMutableBufferPointer { buffer in
                Darwin.poll(buffer.baseAddress, nfds_t(buffer.count), milliseconds)
            }
            if result < 0 && errno == EINTR { continue }
            if result == 0 { throw RouteHelperClientError.timedOut }
            guard result > 0 else { throw RouteHelperClientError.transport("poll", errno) }
            if fds.count > 1 && fds[1].revents != 0 {
                throw RouteHelperClientError.cancelled
            }
            if fds[0].revents & Int16(POLLNVAL) != 0 {
                throw RouteHelperClientError.transport("poll", EBADF)
            }
            if fds[0].revents & (events | Int16(POLLHUP) | Int16(POLLERR)) != 0 { return }
        }
    }
}
