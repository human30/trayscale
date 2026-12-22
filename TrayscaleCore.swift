import Foundation
import Dispatch
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

// MARK: - Configuration and diagnostics

struct RuntimeConfiguration {
    let tailscalePath: String
    let socketPath: String

    static func load() throws -> RuntimeConfiguration {
        let environment = ProcessInfo.processInfo.environment
        let bundle = Bundle.main
        let candidates = ["/opt/homebrew/bin/tailscale", "/usr/local/bin/tailscale"]
        func executable(_ path: String) -> Bool {
            var info = stat()
            return stat(path, &info) == 0 && info.st_mode & S_IFMT == S_IFREG
                && FileManager.default.isExecutableFile(atPath: path)
        }
        let binary = environment["TRAYSCALE_TAILSCALE_BINARY"]
            ?? environment["TT_TAILSCALE_BINARY"]
            ?? (bundle.object(forInfoDictionaryKey: "TSTailscaleBinary") as? String)
            ?? candidates.first(where: executable)
            ?? "/opt/homebrew/bin/tailscale"
        let socket = environment["TRAYSCALE_TAILSCALE_SOCKET"]
            ?? environment["TT_TAILSCALE_SOCKET"]
            ?? (bundle.object(forInfoDictionaryKey: "TSSocketPath") as? String)
            ?? "/var/run/tailscaled.socket"

        guard binary.hasPrefix("/"), !binary.contains("\0"), executable(binary) else {
            throw TailscaleClientError.configuration("Configured Tailscale CLI executable could not be found. Please check your installation settings.")
        }
        // The socket need not exist yet: starting tailscaled later must recover.
        // Darwin's sockaddr_un.sun_path has room for 104 bytes including NUL.
        guard socket.hasPrefix("/"), !socket.contains("\0"), socket.utf8.count < 104 else {
            throw TailscaleClientError.configuration("Tailscale socket must be an absolute path shorter than 104 bytes.")
        }
        guard FileManager.default.isExecutableFile(atPath: "/usr/bin/curl") else {
            throw TailscaleClientError.configuration("macOS system curl executable could not be found.")
        }
        return RuntimeConfiguration(tailscalePath: binary, socketPath: socket)
    }
}

private func diagnosticText(_ text: String, limit: Int = 700) -> String {
    var filtered = ""
    for scalar in text.unicodeScalars {
        if !CharacterSet.controlCharacters.contains(scalar) || scalar.value == 10 || scalar.value == 9 {
            filtered.unicodeScalars.append(scalar)
        }
    }
    let clean = filtered.trimmingCharacters(in: .whitespacesAndNewlines)
    return clean.count > limit ? String(clean.prefix(limit)) + "…" : clean
}

enum TailscaleClientError: LocalizedError {
    case configuration(String)
    case cancelled
    case timedOut
    case untrustedPeer
    case transport(String)
    case commandFailed(CommandResult)
    case httpStatus(Int, String)
    case invalidResponse(String)

    var errorDescription: String? {
        switch self {
        case .configuration(let message), .invalidResponse(let message), .transport(let message): return message
        case .cancelled: return "Operation cancelled."
        case .timedOut: return "Request to Tailscale LocalAPI timed out."
        case .untrustedPeer: return "Tailscale daemon socket did not authenticate as a root-owned process."
        case .commandFailed(let result): return result.failureMessage
        case .httpStatus(let status, let message):
            let detail = diagnosticText(message)
            if status == 403 {
                return "Access denied to Tailscale LocalAPI (HTTP 403). Check the tailscaled operator setting and socket permissions."
                    + (detail.isEmpty ? "" : "\n" + detail)
            }
            return "Tailscale LocalAPI error (HTTP \(status))" + (detail.isEmpty ? "" : ": " + detail)
        }
    }
}

func isCancellationError(_ error: Error) -> Bool {
    if case TailscaleClientError.cancelled = error { return true }
    if case TailscaleClientError.commandFailed(let result) = error { return result.cancelled }
    return false
}

func isTimeoutError(_ error: Error) -> Bool {
    if case TailscaleClientError.timedOut = error { return true }
    if case TailscaleClientError.commandFailed(let result) = error { return result.isTransientTimeout }
    return false
}

// MARK: - Bounded, cancellable subprocess execution

// State is protected by lock. Callbacks only signal their command's semaphore
// and are dispatched outside the lock so cancellation is reentrant.
final class CancellationToken: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    private var callbacks: [UUID: @Sendable () -> Void] = [:]

    func cancel() {
        lock.lock()
        guard !cancelled else { lock.unlock(); return }
        cancelled = true
        let pending = Array(callbacks.values)
        callbacks.removeAll()
        lock.unlock()
        for callback in pending { callback() }
    }

    var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }

    func register(_ callback: @escaping @Sendable () -> Void) -> UUID {
        let identifier = UUID()
        lock.lock()
        let callNow = cancelled
        if !callNow { callbacks[identifier] = callback }
        lock.unlock()
        if callNow { callback() }
        return identifier
    }

    func unregister(_ identifier: UUID) {
        lock.lock()
        callbacks.removeValue(forKey: identifier)
        lock.unlock()
    }

    // Waits for up to `duration` seconds, returning false immediately if cancelled.
    @discardableResult
    func wait(for duration: TimeInterval) -> Bool {
        if isCancelled { return false }
        guard duration > 0 else { return !isCancelled }
        let gate = DispatchSemaphore(value: 0)
        let reg = register { gate.signal() }
        defer { unregister(reg) }
        _ = gate.wait(timeout: .now() + duration)
        return !isCancelled
    }
}

// Lock-protected non-blocking self-pipe for instant poll() wakeup on cancellation.
// Safe across concurrent cancel() and close() without FD reuse races.
final class CancelWakePipe: @unchecked Sendable {
    private let lock = NSLock()
    private let token: CancellationToken?
    private var registration: UUID?
    private var rfd: Int32 = -1
    private var wfd: Int32 = -1

    var readFD: Int32 {
        lock.lock()
        defer { lock.unlock() }
        return rfd
    }

    init(cancellation: CancellationToken?) throws {
        self.token = cancellation
        guard let cancellation else { return }
        var fds: [Int32] = [-1, -1]
        guard pipe(&fds) == 0 else {
            throw TailscaleClientError.transport("Failed to create cancellation pipe (\(String(cString: strerror(errno)))).")
        }
        for fd in fds {
            let flags = fcntl(fd, F_GETFL)
            guard fcntl(fd, F_SETFD, FD_CLOEXEC) == 0,
                  flags >= 0, fcntl(fd, F_SETFL, flags | O_NONBLOCK) == 0 else {
                _ = closeFD(fds[0]); _ = closeFD(fds[1])
                throw TailscaleClientError.transport("Failed to configure cancellation pipe.")
            }
        }
        rfd = fds[0]
        wfd = fds[1]
        registration = cancellation.register { [weak self] in
            self?.wake()
        }
    }

    private func wake() {
        lock.lock()
        let fd = wfd
        if fd >= 0 {
            var byte: UInt8 = 1
            _ = write(fd, &byte, 1)
        }
        lock.unlock()
    }

    func close() {
        if let token, let reg = registration {
            token.unregister(reg)
            registration = nil
        }
        lock.lock()
        let r = rfd
        let w = wfd
        rfd = -1
        wfd = -1
        lock.unlock()
        if w >= 0 { _ = closeFD(w) }
        if r >= 0 { _ = closeFD(r) }
    }

    deinit { close() }
}

private func closeFD(_ fd: Int32) -> Int32 {
    #if canImport(Darwin)
    return Darwin.close(fd)
    #else
    return Glibc.close(fd)
    #endif
}

struct CommandResult {
    let exitCode: Int32
    let stdout: String
    let stderr: String
    let timedOut: Bool
    let cancelled: Bool
    let outputTruncated: Bool

    // Truncating diagnostic output does not undo a successful external action.
    // JSON consumers additionally reject outputTruncated before decoding.
    var succeeded: Bool { exitCode == 0 && !timedOut && !cancelled }
    // curl exit code 28 is CURLE_OPERATION_TIMEDOUT.
    var isTransientTimeout: Bool { timedOut || exitCode == 28 }

    var failureMessage: String {
        if cancelled { return "Operation cancelled." }
        if timedOut { return "Command timed out and was terminated." }
        let detail = diagnosticText(stderr)
        if !detail.isEmpty { return detail + (outputTruncated ? "\n(output truncated)" : "") }
        return "Tailscale command failed with exit code \(exitCode)."
    }
}

private final class PipeCollector {
    // Shared concurrent queue avoids allocating two DispatchQueues + UUIDs per
    // subprocess. DispatchSource guarantees serial delivery per source.
    private static let sharedQueue = DispatchQueue(label: "local.trayscale.pipe", qos: .utility, attributes: .concurrent)
    private let handle: FileHandle
    private let limit: Int
    private let streaming: ((Data) -> Void)?
    private let lock = NSLock()
    private var retained = Data()
    private var wasTruncated = false
    private var source: DispatchSourceRead?
    let finished = DispatchSemaphore(value: 0)

    init(handle: FileHandle, limit: Int, streaming: ((Data) -> Void)? = nil) throws {
        self.handle = handle
        self.limit = limit
        self.streaming = streaming
        let fd = handle.fileDescriptor
        let flags = fcntl(fd, F_GETFL)
        guard flags >= 0, fcntl(fd, F_SETFL, flags | O_NONBLOCK) >= 0 else {
            throw TailscaleClientError.invalidResponse("Failed to prepare process output pipe.")
        }
        let reader = DispatchSource.makeReadSource(fileDescriptor: fd, queue: Self.sharedQueue)
        source = reader
        reader.setEventHandler { [weak self] in self?.readAvailable() }
        let completion = finished
        reader.setCancelHandler {
            try? handle.close()
            completion.signal()
        }
        reader.resume()
    }

    private func readAvailable() {
        var bytes = [UInt8](repeating: 0, count: 16_384)
        // Bound a handler turn so cancellation cannot be starved by a writer.
        for _ in 0..<64 {
            let count = read(handle.fileDescriptor, &bytes, bytes.count)
            if count > 0 {
                let chunk = Data(bytes[0..<count])
                if let streaming = streaming {
                    // Watch streams are consumed incrementally, never retained.
                    streaming(chunk)
                } else {
                    lock.lock()
                    retained.append(chunk)
                    if retained.count > limit {
                        retained.removeFirst(retained.count - limit)
                        wasTruncated = true
                    }
                    lock.unlock()
                }
            } else if count == 0 {
                source?.cancel()
                return
            } else if errno == EINTR {
                continue
            } else if errno == EAGAIN || errno == EWOULDBLOCK {
                return
            } else {
                lock.lock()
                wasTruncated = true
                lock.unlock()
                source?.cancel()
                return
            }
        }
    }

    func cancel() { source?.cancel() }

    func markTruncated() {
        lock.lock()
        wasTruncated = true
        lock.unlock()
    }

    func snapshot() -> (Data, Bool) {
        lock.lock()
        defer { lock.unlock() }
        return (retained, wasTruncated)
    }
}

// The registry and shutdown gate share one lock. A run owns its process,
// collectors and cancellation token independently of all other commands.
final class ProcessExecutor: @unchecked Sendable {
    static let shared = ProcessExecutor()
    private let environment: [String: String]?

    init(environment: [String: String]? = nil) { self.environment = environment }
    private final class ActiveCommand {
        let cancellation = CancellationToken()
        let process = Process()
        let finished = DispatchGroup()
        init() { finished.enter() }
    }
    private let lock = NSLock()
    private var active: [UUID: ActiveCommand] = [:]
    private var acceptingCommands = true

    private func activeCommands() -> [ActiveCommand] {
        lock.lock()
        defer { lock.unlock() }
        return Array(active.values)
    }

    private func cancel(_ commands: [ActiveCommand]) {
        for command in commands {
            command.cancellation.cancel()
            // Signal immediately as well as waking the owner. Application exit
            // must not depend on another queue getting one last scheduling turn.
            if command.process.isRunning { command.process.terminate() }
        }
    }

    func cancelAll() {
        cancel(activeCommands())
    }

    // Use only when terminating the app; normal UI actions use cancelAll().
    func cancelAllAndWait(timeout: TimeInterval = 2.5) {
        lock.lock()
        acceptingCommands = false
        let commands = Array(active.values)
        lock.unlock()
        cancel(commands)
        let deadline = DispatchTime.now() + max(0, timeout)
        for command in commands {
            _ = command.finished.wait(timeout: deadline)
        }
        for command in commands where command.process.isRunning {
            _ = kill(command.process.processIdentifier, SIGKILL)
        }
        let reapDeadline = DispatchTime.now() + 0.25
        for command in commands { _ = command.finished.wait(timeout: reapDeadline) }
    }

    func run(executable: String, arguments: [String], timeout: TimeInterval?,
             cancellation: CancellationToken? = nil,
             stdoutChunk: ((Data) -> Void)? = nil) -> CommandResult {
        let identifier = UUID()
        let command = ActiveCommand()
        let process = command.process
        let internalCancellation = command.cancellation
        lock.lock()
        guard acceptingCommands else {
            lock.unlock()
            command.finished.leave()
            return CommandResult(exitCode: -1, stdout: "", stderr: "", timedOut: false,
                                 cancelled: true, outputTruncated: false)
        }
        active[identifier] = command
        lock.unlock()
        defer {
            lock.lock()
            active.removeValue(forKey: identifier)
            lock.unlock()
            command.finished.leave()
        }
        if cancellation?.isCancelled == true || internalCancellation.isCancelled {
            return CommandResult(exitCode: -1, stdout: "", stderr: "", timedOut: false,
                                 cancelled: true, outputTruncated: false)
        }

        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        if let environment { process.environment = environment }
        process.standardInput = FileHandle.nullDevice
        let outPipe = Pipe()
        let errPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = errPipe
        let wake = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in wake.signal() }
        let externalRegistration = cancellation?.register { wake.signal() }
        let internalRegistration = internalCancellation.register { wake.signal() }
        defer {
            if let identifier = externalRegistration { cancellation?.unregister(identifier) }
            internalCancellation.unregister(internalRegistration)
        }
        var output: PipeCollector?
        var errors: PipeCollector?
        do {
            output = try PipeCollector(handle: outPipe.fileHandleForReading,
                                       limit: 2 * 1_024 * 1_024, streaming: stdoutChunk)
            errors = try PipeCollector(handle: errPipe.fileHandleForReading, limit: 256 * 1_024)
            try process.run()
        } catch {
            output?.cancel()
            errors?.cancel()
            try? outPipe.fileHandleForWriting.close()
            try? errPipe.fileHandleForWriting.close()
            return CommandResult(exitCode: -1, stdout: "", stderr: error.localizedDescription,
                                 timedOut: false, cancelled: false, outputTruncated: false)
        }
        // Foundation normally closes these on launch; explicit close is safe and
        // also prevents an inherited parent write handle from holding EOF open.
        try? outPipe.fileHandleForWriting.close()
        try? errPipe.fileHandleForWriting.close()

        let started = ProcessInfo.processInfo.systemUptime
        var terminationStarted: TimeInterval?
        var timedOut = false
        var cancelled = false
        var didExit = false
        var killed = false
        while true {
            if !process.isRunning {
                didExit = true
                break
            }
            let now = ProcessInfo.processInfo.systemUptime
            if terminationStarted == nil {
                if cancellation?.isCancelled == true || internalCancellation.isCancelled {
                    cancelled = true
                    terminationStarted = now
                } else if let timeout = timeout, now - started >= timeout {
                    timedOut = true
                    terminationStarted = now
                }
                if terminationStarted != nil, process.isRunning { process.terminate() }
            }
            if let stoppingAt = terminationStarted {
                if now - stoppingAt >= 1.0 && !killed {
                    killed = true
                    if process.isRunning { _ = kill(process.processIdentifier, SIGKILL) }
                }
                // Even inherited pipe writers or a wedged child must not hold
                // this synchronous worker forever after cancellation.
                if now - stoppingAt >= 2.5 { break }
                let nextDeadline = stoppingAt + (killed ? 2.5 : 1.0)
                _ = wake.wait(timeout: .now() + max(0, nextDeadline - now))
            } else if let timeout = timeout {
                _ = wake.wait(timeout: .now() + max(0, started + timeout - now))
            } else {
                // Long-lived watch and long-poll requests are idle until an
                // actual cancellation, timeout, or child-exit notification.
                wake.wait()
            }
        }
        cancelled = cancelled || cancellation?.isCancelled == true || internalCancellation.isCancelled

        // A child can exit while a descendant still owns its pipe. Give normal
        // output a bounded drain window, then close through the dispatch source.
        let drainDeadline = DispatchTime.now() + 1.0
        for collector in [output, errors].compactMap({ $0 }) {
            if collector.finished.wait(timeout: drainDeadline) != .success {
                collector.markTruncated()
                collector.cancel()
                _ = collector.finished.wait(timeout: .now() + 0.25)
            }
        }
        let out = output?.snapshot() ?? (Data(), false)
        let err = errors?.snapshot() ?? (Data(), false)
        return CommandResult(exitCode: didExit ? process.terminationStatus : -1,
                             stdout: String(decoding: out.0, as: UTF8.self),
                             stderr: String(decoding: err.0, as: UTF8.self),
                             timedOut: timedOut, cancelled: cancelled,
                             outputTruncated: out.1 || err.1)
    }
}

// MARK: - IP and formatting utilities

enum TailscaleNetworkHelpers {
    static func canonicalIP(_ value: String) -> String? {
        guard !value.isEmpty, value.utf8.count <= 64, !value.utf8.contains(0),
              value.rangeOfCharacter(from: .whitespacesAndNewlines) == nil else { return nil }
        var storage = [UInt8](repeating: 0, count: 16)
        let af = value.contains(":") ? AF_INET6 : AF_INET
        let ok = value.withCString { src in
            storage.withUnsafeMutableBytes { inet_pton(af, src, $0.baseAddress!) == 1 }
        }
        guard ok else { return nil }
        var out = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
        let formatted = storage.withUnsafeBytes {
            inet_ntop(af, $0.baseAddress!, &out, socklen_t(out.count))
        }
        guard formatted != nil else { return nil }
        return String(cString: out)
    }

    static func isValidIP(_ value: String) -> Bool {
        canonicalIP(value) != nil
    }

    static func extractHost(from endpoint: String) -> String? {
        let trimmed = endpoint.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        func validPort(_ suffix: Substring) -> Bool {
            guard suffix.first == ":" else { return false }
            let digits = suffix.dropFirst()
            return digits.utf8.allSatisfy { (48...57).contains($0) } && UInt16(digits) != nil
        }
        if trimmed.hasPrefix("[") {
            guard let close = trimmed.firstIndex(of: "]") else { return nil }
            let suffix = trimmed[trimmed.index(after: close)...]
            guard suffix.isEmpty || validPort(suffix) else { return nil }
            let host = String(trimmed[trimmed.index(after: trimmed.startIndex)..<close])
            return host.contains(":") && isValidIP(host) ? host : nil
        }
        if isValidIP(trimmed) { return trimmed }
        guard let colon = trimmed.firstIndex(of: ":"), validPort(trimmed[colon...]) else { return nil }
        let host = String(trimmed[..<colon])
        return isValidIP(host) ? host : nil
    }

    static func isPublicIP(_ ip: String) -> Bool {
        guard !ip.utf8.contains(0) else { return false }
        var bytes = [UInt8](repeating: 0, count: 16)
        if !ip.contains(":") {
            let ok = ip.withCString { src in
                bytes.withUnsafeMutableBytes { inet_pton(AF_INET, src, $0.baseAddress!) == 1 }
            }
            guard ok else { return false }
            let a = bytes[0], b = bytes[1]
            if a == 0 || a == 10 || a == 127 { return false }
            if a == 100 && (b >= 64 && b <= 127) { return false } // CGNAT / Tailscale
            if a == 169 && b == 254 { return false } // link-local
            if a == 172 && (b >= 16 && b <= 31) { return false } // RFC1918
            // IANA IPv4 Special-Purpose Address Registry. Only the PCP and
            // TURN anycast addresses in the protocol assignments are global.
            if a == 192 && b == 0 && bytes[2] == 0 { return bytes[3] == 9 || bytes[3] == 10 }
            if a == 192 && b == 0 && bytes[2] == 2 { return false } // RFC5737 TEST-NET-1
            if a == 192 && b == 88 && bytes[2] == 99 { return false } // deprecated 6to4 relay
            if a == 192 && b == 168 { return false } // RFC1918
            if a == 198 && (b == 18 || b == 19) { return false } // RFC2544 benchmark
            if a == 198 && b == 51 && bytes[2] == 100 { return false } // RFC5737 TEST-NET-2
            if a == 203 && b == 0 && bytes[2] == 113 { return false } // RFC5737 TEST-NET-3
            if a >= 224 { return false } // multicast / reserved
            return true
        }
        let ok = ip.withCString { src in
            bytes.withUnsafeMutableBytes { inet_pton(AF_INET6, src, $0.baseAddress!) == 1 }
        }
        guard ok else { return false }
        // Only global unicast (2000::/3) is treated as public IPv6.
        guard (bytes[0] & 0xe0) == 0x20 else { return false }
        // IANA IPv6 Special-Purpose non-globally-reachable allocations inside 2000::/3:
        // RFC3849 documentation (2001:db8::/32)
        if bytes[0] == 0x20 && bytes[1] == 0x01 && bytes[2] == 0x0d && bytes[3] == 0xb8 { return false }
        // RFC9637 documentation (3fff::/20)
        if bytes[0] == 0x3f && bytes[1] == 0xff && (bytes[2] & 0xf0) == 0x00 { return false }
        // RFC5180 benchmarking (2001:2::/48)
        if bytes[0] == 0x20 && bytes[1] == 0x01 && bytes[2] == 0x00 && bytes[3] == 0x02 && bytes[4] == 0x00 && bytes[5] == 0x00 { return false }
        // RFC4843 ORCHID (2001:10::/28) and RFC7343 ORCHIDv2 (2001:20::/28)
        if bytes[0] == 0x20 && bytes[1] == 0x01 && bytes[2] == 0x00 && ((bytes[3] & 0xf0) == 0x10 || (bytes[3] & 0xf0) == 0x20) { return false }
        return true
    }

    static func formatBytes(_ count: Int64) -> String {
        let value = Double(max(0, count))
        let units = ["B", "KB", "MB", "GB", "TB"]
        var scaled = value
        var idx = 0
        while scaled >= 1024 && idx < units.count - 1 {
            scaled /= 1024
            idx += 1
        }
        if idx == 0 { return "\(Int64(scaled)) B" }
        return String(format: scaled >= 100 ? "%.0f %@" : "%.1f %@", scaled, units[idx])
    }

    static func isValidProfileID(_ value: String) -> Bool {
        !value.isEmpty && !value.hasPrefix("-") && value.utf8.count <= 32 && value.utf8.allSatisfy {
            (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 45 || $0 == 95
        }
    }
}

// MARK: - Tailscale JSON models

struct PeerLocation: Decodable {
    let country: String?
    let city: String?
    enum CodingKeys: String, CodingKey { case country = "Country", city = "City" }
}

struct PeerInfo: Decodable {
    let id: String?
    let hostName: String
    let dnsName: String?
    let os: String?
    let tailscaleIPs: [String]?
    let curAddr: String?
    let addrs: [String]?
    let relay: String?
    let userID: Int64?
    let online: Bool?
    let active: Bool?
    let rxBytes: Int64?
    let txBytes: Int64?
    let lastSeen: String?
    let tags: [String]?
    let exitNode: Bool?
    let exitNodeOption: Bool?
    let offersIPv4Default: Bool
    let offersIPv6Default: Bool
    let location: PeerLocation?
    let taildropTarget: Int?

    enum CodingKeys: String, CodingKey {
        case id = "ID", hostName = "HostName", dnsName = "DNSName", os = "OS"
        case tailscaleIPs = "TailscaleIPs", curAddr = "CurAddr", addrs = "Addrs", relay = "Relay"
        case userID = "UserID", online = "Online", active = "Active"
        case rxBytes = "RxBytes", txBytes = "TxBytes", lastSeen = "LastSeen", tags = "Tags"
        case exitNode = "ExitNode", exitNodeOption = "ExitNodeOption"
        case allowedIPs = "AllowedIPs"
        case location = "Location", taildropTarget = "TaildropTarget"
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decodeIfPresent(String.self, forKey: .id)
        hostName = try values.decodeIfPresent(String.self, forKey: .hostName) ?? "Unnamed Device"
        dnsName = try values.decodeIfPresent(String.self, forKey: .dnsName)
        os = try values.decodeIfPresent(String.self, forKey: .os)
        tailscaleIPs = try values.decodeIfPresent([String].self, forKey: .tailscaleIPs)
        curAddr = try values.decodeIfPresent(String.self, forKey: .curAddr)
        addrs = try values.decodeIfPresent([String].self, forKey: .addrs)
        relay = try values.decodeIfPresent(String.self, forKey: .relay)
        userID = try values.decodeIfPresent(Int64.self, forKey: .userID)
        online = try values.decodeIfPresent(Bool.self, forKey: .online)
        active = try values.decodeIfPresent(Bool.self, forKey: .active)
        rxBytes = try values.decodeIfPresent(Int64.self, forKey: .rxBytes)
        txBytes = try values.decodeIfPresent(Int64.self, forKey: .txBytes)
        lastSeen = try values.decodeIfPresent(String.self, forKey: .lastSeen)
        tags = try values.decodeIfPresent([String].self, forKey: .tags)
        exitNode = try values.decodeIfPresent(Bool.self, forKey: .exitNode)
        exitNodeOption = try values.decodeIfPresent(Bool.self, forKey: .exitNodeOption)
        let allowed = (try? values.decode([String].self, forKey: .allowedIPs)) ?? []
        offersIPv4Default = exitNodeOption == true && allowed.contains("0.0.0.0/0")
        offersIPv6Default = exitNodeOption == true && allowed.contains("::/0")
        location = try values.decodeIfPresent(PeerLocation.self, forKey: .location)
        taildropTarget = try values.decodeIfPresent(Int.self, forKey: .taildropTarget)
    }

    var hostname: String { hostName }
    var ips: [String]? { tailscaleIPs }
    var displayName: String {
        if let dnsName = dnsName, let first = dnsName.split(separator: ".").first, !first.isEmpty {
            return String(first)
        }
        return hostName
    }
    var primaryAddress: String? { ipv4Address ?? ipv6Address }
    var ipv4Address: String? { tailscaleIPs?.first { !$0.contains(":") && TailscaleNetworkHelpers.isValidIP($0) } }
    var ipv6Address: String? { tailscaleIPs?.first { $0.contains(":") && TailscaleNetworkHelpers.isValidIP($0) } }
    var magicDNSName: String? {
        guard let raw = dnsName?.trimmingCharacters(in: CharacterSet(charactersIn: ".")), !raw.isEmpty else { return nil }
        return raw
    }
    var publicIP: String? {
        if let cur = curAddr, let host = TailscaleNetworkHelpers.extractHost(from: cur),
           TailscaleNetworkHelpers.isPublicIP(host) {
            return host
        }
        for candidate in addrs ?? [] {
            if let host = TailscaleNetworkHelpers.extractHost(from: candidate),
               TailscaleNetworkHelpers.isPublicIP(host) {
                return host
            }
        }
        return nil
    }
    var connectionSummary: String {
        let osPrefix = os.map { $0.isEmpty ? "" : "\($0) · " } ?? ""
        if online == false { return "\(osPrefix)Offline" }
        if let cur = curAddr, !cur.isEmpty { return "\(osPrefix)Direct (\(cur))" }
        if online == true {
            if let r = relay, !r.isEmpty { return "\(osPrefix)DERP (\(r))" }
            return "\(osPrefix)Online"
        }
        return "\(osPrefix)Offline"
    }
    var trafficSummary: String? {
        let rx = rxBytes ?? 0
        let tx = txBytes ?? 0
        guard rx > 0 || tx > 0 else { return nil }
        return "Rx \(TailscaleNetworkHelpers.formatBytes(rx)) · Tx \(TailscaleNetworkHelpers.formatBytes(tx))"
    }
    var isSSHCapable: Bool {
        guard online == true else { return false }
        let lowered = (os ?? "").lowercased()
        return !["ios", "android", "tvos", "watchos"].contains(lowered)
    }
    var sshTarget: String? {
        if let dns = magicDNSName, dns.utf8.count <= 253, !dns.hasPrefix("-"), !dns.hasPrefix("."), !dns.hasSuffix(".") {
            let labels = dns.split(separator: ".", omittingEmptySubsequences: false)
            let validLabels = !labels.isEmpty && labels.allSatisfy { label in
                !label.isEmpty && label.utf8.count <= 63 && !label.hasPrefix("-") && !label.hasSuffix("-") &&
                label.utf8.allSatisfy {
                    (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 45
                }
            }
            if validLabels { return dns }
        }
        return primaryAddress
    }
    var sshURL: URL? {
        guard isSSHCapable, let host = sshTarget else { return nil }
        var components = URLComponents()
        components.scheme = "ssh"
        components.host = host.contains(":") ? "[\(host)]" : host
        return components.url
    }
    var transferTarget: TransferTarget? {
        primaryAddress.map { TransferTarget(name: displayName, address: $0, peerID: id) }
    }
    var sendUnavailableReason: String? {
        taildropUnavailableReason ?? (primaryAddress == nil ? "No usable Tailscale address." : nil)
    }
    var exitNodeLabel: String {
        if let country = location?.country, let city = location?.city {
            return "\(displayName) (\(country), \(city))"
        }
        return displayName
    }
    var taildropUnavailableReason: String? {
        switch taildropTarget {
        // Older clients omit the field. Offline peers remain selectable because
        // the official CLI probes reachability instead of trusting stale status.
        case nil, 1, 5: return nil
        case 0: return "Unable to determine Taildrop availability."
        case 2: return "Network information is not ready yet."
        case 3: return "Tailscale is not connected."
        case 4: return "Taildrop file sharing is not allowed."
        case 6: return "Unable to find this device's info."
        case 7: return "This device does not support receiving via Taildrop."
        case 8: return "This device's file transfer API is unavailable."
        case 9: return "This device does not belong to your account."
        default: return "This device is currently unavailable as a Taildrop target."
        }
    }
}

struct TransferTarget: Equatable {
    let name: String
    let address: String
    let peerID: String?

    var cliDestination: String {
        address.contains(":") ? "[\(address)]:" : "\(address):"
    }

    func matches(_ peer: PeerInfo) -> Bool {
        guard let peerAddr = peer.primaryAddress,
              let canonicalPeer = TailscaleNetworkHelpers.canonicalIP(peerAddr),
              let canonicalTarget = TailscaleNetworkHelpers.canonicalIP(address),
              canonicalPeer == canonicalTarget, peerID == peer.id else { return false }
        return peerID?.isEmpty == false || name == peer.displayName
    }
}

struct TailnetInfo: Decodable {
    let name: String?
    let magicDNSSuffix: String?
    enum CodingKeys: String, CodingKey {
        case name = "Name", magicDNSSuffix = "MagicDNSSuffix"
    }
}

struct TailscaleStatus: Decodable {
    let backendState: String
    let selfNode: PeerInfo?
    let peer: [String: PeerInfo]?
    let authURL: String?
    let health: [String]?
    let magicDNSSuffix: String?
    let currentTailnet: TailnetInfo?
    enum CodingKeys: String, CodingKey {
        case backendState = "BackendState", selfNode = "Self", peer = "Peer", authURL = "AuthURL"
        case health = "Health", magicDNSSuffix = "MagicDNSSuffix", currentTailnet = "CurrentTailnet"
    }

    func containsRecipient(_ target: TransferTarget) -> Bool {
        guard backendState == "Running", let owner = selfNode?.userID, owner != 0,
              let canonicalTarget = TailscaleNetworkHelpers.canonicalIP(target.address),
              let peers = peer else { return false }
        let addressOwners = peers.values.filter { peer in
            peer.ips?.contains { TailscaleNetworkHelpers.canonicalIP($0) == canonicalTarget } == true
        }
        guard addressOwners.count == 1, let candidate = addressOwners.first else { return false }
        return candidate.userID == owner && target.matches(candidate) && candidate.sendUnavailableReason == nil
    }
}

// Accessed on the menu's main thread. An event or a completed command can
// invalidate a running status read. Keep all completion handlers for the one
// follow-up read, without polling for the worker to become available.
struct StatusRefreshQueue {
    private(set) var inFlight = false
    private var invalidated = false
    private var completions: [() -> Void] = []

    mutating func begin(completion: (() -> Void)? = nil) -> Bool {
        if let completion { completions.append(completion) }
        if inFlight {
            if completion != nil { invalidated = true }
            return false
        }
        inFlight = true
        invalidated = false
        return true
    }

    mutating func invalidate() {
        if inFlight { invalidated = true }
    }

    mutating func finish() -> [() -> Void]? {
        inFlight = false
        guard !invalidated else { return nil }
        defer { completions.removeAll() }
        return completions
    }
}

struct OptBool: Decodable, Equatable {
    let boolValue: Bool?

    init(_ boolValue: Bool?) { self.boolValue = boolValue }

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            boolValue = nil
        } else if let value = try? container.decode(Bool.self) {
            boolValue = value
        } else if let text = try? container.decode(String.self) {
            switch text.lowercased() {
            case "true": boolValue = true
            case "false": boolValue = false
            default: boolValue = nil
            }
        } else {
            boolValue = nil
        }
    }
}

struct AppConnectorPreferences: Decodable, Equatable {
    let advertise: Bool?
    enum CodingKeys: String, CodingKey { case advertise = "Advertise" }
}

struct AutoUpdatePreferences: Decodable, Equatable {
    let check: Bool?
    let apply: OptBool?
    enum CodingKeys: String, CodingKey { case check = "Check", apply = "Apply" }
}

struct DaemonPreferences: Decodable {
    let wantRunning: Bool?
    let corpDNS: Bool?
    let routeAll: Bool?
    let exitNodeAllowLANAccess: Bool?
    let exitNodeID: String?
    let exitNodeIP: String?
    let autoExitNode: String?
    let advertiseRoutes: [String]?
    let shieldsUp: Bool?
    let runSSH: Bool?
    let runWebClient: Bool?
    let hostname: String?
    let profileName: String?
    let operatorUser: String?
    let postureChecking: Bool?
    let appConnector: AppConnectorPreferences?
    let autoUpdate: AutoUpdatePreferences?
    let relayServerPort: UInt16?
    let relayServerStaticEndpoints: [String]?

    enum CodingKeys: String, CodingKey {
        case wantRunning = "WantRunning", corpDNS = "CorpDNS", routeAll = "RouteAll"
        case exitNodeAllowLANAccess = "ExitNodeAllowLANAccess"
        case exitNodeID = "ExitNodeID", exitNodeIP = "ExitNodeIP", autoExitNode = "AutoExitNode"
        case advertiseRoutes = "AdvertiseRoutes"
        case shieldsUp = "ShieldsUp", runSSH = "RunSSH", runWebClient = "RunWebClient"
        case hostname = "Hostname", profileName = "ProfileName", operatorUser = "OperatorUser"
        case postureChecking = "PostureChecking", appConnector = "AppConnector"
        case autoUpdate = "AutoUpdate", relayServerPort = "RelayServerPort"
        case relayServerStaticEndpoints = "RelayServerStaticEndpoints"
    }

    var advertisesExitNode: Bool {
        advertiseRoutes?.contains("0.0.0.0/0") == true || advertiseRoutes?.contains("::/0") == true
    }

    var advertisedSubnetRoutes: [String] {
        (advertiseRoutes ?? []).filter { $0 != "0.0.0.0/0" && $0 != "::/0" }
    }

    var advertisesAppConnector: Bool {
        appConnector?.advertise == true
    }

    var autoUpdateCheck: Bool? { autoUpdate?.check }
    var autoUpdateApply: Bool? { autoUpdate?.apply?.boolValue }

    var hasExitNode: Bool {
        if let id = exitNodeID, !id.isEmpty { return true }
        if let auto = autoExitNode, !auto.isEmpty { return true }
        guard let ip = exitNodeIP else { return false }
        return !ip.isEmpty && ip != "0.0.0.0" && ip != "::" && ip != "invalid IP"
    }
}

enum ServeProtocol: String, CaseIterable, Equatable {
    case https
    case http
    case tcp
    case tlsTerminatedTCP = "tls-terminated-tcp"

    var cliFlagName: String {
        switch self {
        case .https: return "--https"
        case .http: return "--http"
        case .tcp: return "--tcp"
        case .tlsTerminatedTCP: return "--tls-terminated-tcp"
        }
    }

    var displayName: String {
        switch self {
        case .https: return "HTTPS"
        case .http: return "HTTP"
        case .tcp: return "TCP"
        case .tlsTerminatedTCP: return "TLS-Terminated TCP"
        }
    }

    var supportsMountPath: Bool {
        self == .https || self == .http
    }

    var allowedInFunnel: Bool {
        self != .http
    }
}

struct ServeTCPPortHandler: Decodable, Equatable {
    let https: Bool?
    let http: Bool?
    let tcpForward: String?
    let terminateTLS: String?
    let proxyProtocol: Int?

    enum CodingKeys: String, CodingKey {
        case https = "HTTPS", http = "HTTP", tcpForward = "TCPForward"
        case terminateTLS = "TerminateTLS", proxyProtocol = "ProxyProtocol"
    }
}

struct ServeHTTPHandler: Decodable, Equatable {
    let path: String?
    let proxy: String?
    let text: String?
    let redirect: String?

    enum CodingKeys: String, CodingKey {
        case path = "Path", proxy = "Proxy", text = "Text", redirect = "Redirect"
    }

    var targetDescription: String {
        if let proxy, !proxy.isEmpty { return proxy }
        if let path, !path.isEmpty { return path }
        if let text, !text.isEmpty { return "text:\(text)" }
        if let redirect, !redirect.isEmpty { return "redirect:\(redirect)" }
        return "(configured)"
    }
}

struct ServeWebServerConfig: Decodable, Equatable {
    let handlers: [String: ServeHTTPHandler]?
    enum CodingKeys: String, CodingKey { case handlers = "Handlers" }
}

struct ServeServiceConfig: Decodable, Equatable {
    let tcp: [String: ServeTCPPortHandler]?
    let web: [String: ServeWebServerConfig]?
    let tun: Bool?
    enum CodingKeys: String, CodingKey { case tcp = "TCP", web = "Web", tun = "Tun" }
}

struct ServeEntry: Equatable {
    let protocolKind: ServeProtocol
    let host: String
    let port: UInt16
    let mountPath: String?
    let target: String
    let isFunnel: Bool
    let isForeground: Bool
    let proxyProtocol: Int?
    let serviceName: String?

    var urlString: String {
        let hostPart = host.isEmpty ? "localhost" : host
        switch protocolKind {
        case .https:
            let portSuffix = port == 443 ? "" : ":\(port)"
            let path = normalizedMountPath
            return "https://\(hostPart)\(portSuffix)\(path)"
        case .http:
            let portSuffix = port == 80 ? "" : ":\(port)"
            let path = normalizedMountPath
            return "http://\(hostPart)\(portSuffix)\(path)"
        case .tcp, .tlsTerminatedTCP:
            return "\(hostPart):\(port)"
        }
    }

    var browsableURL: URL? {
        guard protocolKind == .https || protocolKind == .http, !host.isEmpty else { return nil }
        guard let url = URL(string: urlString),
              let scheme = url.scheme?.lowercased(),
              (scheme == "https" || scheme == "http"),
              url.host != nil else { return nil }
        return url
    }

    var normalizedMountPath: String {
        guard let mountPath, !mountPath.isEmpty else { return "/" }
        return mountPath.hasPrefix("/") ? mountPath : "/\(mountPath)"
    }

    var menuTitle: String {
        let scope = isFunnel ? "Funnel" : "Serve"
        let fg = isForeground ? " · CLI" : ""
        let svc = serviceName.map { " [\($0)]" } ?? ""
        let pathPart = protocolKind.supportsMountPath ? normalizedMountPath : ""
        return "[\(scope)\(fg)]\(svc) \(protocolKind.displayName) :\(port)\(pathPart) -> \(target)"
    }

    var turnOffArguments: [String] {
        var args = [isFunnel ? "funnel" : "serve", "--yes"]
        if let serviceName, !serviceName.isEmpty {
            args.append("--service=\(serviceName)")
        }
        args.append("\(protocolKind.cliFlagName)=\(port)")
        if protocolKind.supportsMountPath {
            let path = normalizedMountPath
            if path != "/" {
                args.append("--set-path=\(path)")
            }
        }
        args.append("off")
        return args
    }
}

struct ServeConfig: Decodable, Equatable {
    let tcp: [String: ServeTCPPortHandler]?
    let web: [String: ServeWebServerConfig]?
    let allowFunnel: [String: Bool]?
    let services: [String: ServeServiceConfig]?
    let foreground: [String: ServeConfig]?

    enum CodingKeys: String, CodingKey {
        case tcp = "TCP", web = "Web", allowFunnel = "AllowFunnel"
        case services = "Services", foreground = "Foreground"
    }

    func entries(defaultHost: String? = nil) -> [ServeEntry] {
        var collected: [ServeEntry] = []
        collectEntries(into: &collected, defaultHost: defaultHost, isForeground: false, serviceName: nil)
        if let services {
            for (svcName, svc) in services.sorted(by: { $0.key < $1.key }) {
                let synthetic = ServeConfig(tcp: svc.tcp, web: svc.web, allowFunnel: nil, services: nil, foreground: nil)
                synthetic.collectEntries(into: &collected, defaultHost: defaultHost, isForeground: false, serviceName: svcName)
            }
        }
        if let foreground {
            for (_, fgConfig) in foreground.sorted(by: { $0.key < $1.key }) {
                fgConfig.collectEntries(into: &collected, defaultHost: defaultHost, isForeground: true, serviceName: nil)
            }
        }
        return collected.sorted { lhs, rhs in
            if lhs.isFunnel != rhs.isFunnel { return lhs.isFunnel }
            if lhs.isForeground != rhs.isForeground { return !lhs.isForeground }
            if lhs.port != rhs.port { return lhs.port < rhs.port }
            if lhs.host != rhs.host { return lhs.host < rhs.host }
            return (lhs.mountPath ?? "") < (rhs.mountPath ?? "")
        }
    }

    var hasBackgroundEntries: Bool {
        entries().contains { !$0.isForeground }
    }

    func hasBackgroundEndpoint(funnel: Bool, protocolKind: ServeProtocol, port: UInt16) -> Bool {
        entries().contains {
            !$0.isForeground && $0.serviceName == nil && $0.isFunnel == funnel
                && $0.protocolKind == protocolKind && $0.port == port
        }
    }

    private func collectEntries(into list: inout [ServeEntry], defaultHost: String?,
                                isForeground: Bool, serviceName: String?) {
        let fallbackHost = (defaultHost ?? "").trimmingCharacters(in: CharacterSet(charactersIn: "."))
        let funnelMap = allowFunnel ?? [:]
        var handledWebPorts = Set<UInt16>()

        if let web {
            for (hostPort, webCfg) in web.sorted(by: { $0.key < $1.key }) {
                guard let (host, port) = Self.splitHostPort(hostPort) else { continue }
                handledWebPorts.insert(port)
                let tcpHandler = tcp?["\(port)"]
                let proto: ServeProtocol = (tcpHandler?.http == true && tcpHandler?.https != true) ? .http : .https
                let isFunnel = funnelMap[hostPort] == true
                for (mount, handler) in (webCfg.handlers ?? [:]).sorted(by: { $0.key < $1.key }) {
                    list.append(ServeEntry(
                        protocolKind: proto,
                        host: host.isEmpty ? fallbackHost : host,
                        port: port,
                        mountPath: mount,
                        target: handler.targetDescription,
                        isFunnel: isFunnel,
                        isForeground: isForeground,
                        proxyProtocol: nil,
                        serviceName: serviceName
                    ))
                }
            }
        }

        if let tcp {
            for (portKey, handler) in tcp.sorted(by: { $0.key < $1.key }) {
                guard let port = UInt16(portKey), let forward = handler.tcpForward, !forward.isEmpty else { continue }
                if handledWebPorts.contains(port) { continue }
                let terminateHost = (handler.terminateTLS ?? "").trimmingCharacters(in: CharacterSet(charactersIn: "."))
                let proto: ServeProtocol = terminateHost.isEmpty ? .tcp : .tlsTerminatedTCP
                let host = terminateHost.isEmpty ? fallbackHost : terminateHost
                let hostPortKey = host.isEmpty ? ":\(port)" : "\(host):\(port)"
                let isFunnel = funnelMap[hostPortKey] == true || funnelMap.contains { key, value in
                    value && Self.splitHostPort(key)?.1 == port
                }
                list.append(ServeEntry(
                    protocolKind: proto,
                    host: host,
                    port: port,
                    mountPath: nil,
                    target: forward,
                    isFunnel: isFunnel,
                    isForeground: isForeground,
                    proxyProtocol: handler.proxyProtocol,
                    serviceName: serviceName
                ))
            }
        }
    }

    static func splitHostPort(_ raw: String) -> (String, UInt16)? {
        guard let colon = raw.lastIndex(of: ":") else { return nil }
        let portString = String(raw[raw.index(after: colon)...])
        guard let port = UInt16(portString), port > 0 else { return nil }
        let host = String(raw[..<colon]).trimmingCharacters(in: CharacterSet(charactersIn: "[] ."))
        return (host, port)
    }
}

enum ServeCommandError: LocalizedError, Equatable {
    case invalidPort(String)
    case unsupportedFunnelProtocol
    case invalidFunnelPort
    case invalidMountPath
    case invalidTarget(String)

    var errorDescription: String? {
        switch self {
        case .invalidPort(let text): return text
        case .unsupportedFunnelProtocol: return "Tailscale Funnel does not support plain HTTP. Choose HTTPS, TCP, or TLS-Terminated TCP."
        case .invalidFunnelPort: return "Tailscale Funnel only allows ports 443, 8443, or 10000."
        case .invalidMountPath: return "Mount path must not contain spaces or control characters."
        case .invalidTarget(let text): return text
        }
    }
}

enum ServeCommandBuilder {
    static let funnelAllowedPorts: [UInt16] = [443, 8443, 10000]

    static func buildStartArguments(funnel: Bool, protocolKind: ServeProtocol, port: UInt16,
                                    mountPath: String?, target: String,
                                    proxyProtocol: Int? = nil) throws -> [String] {
        guard port > 0 else {
            throw ServeCommandError.invalidPort("Port must be between 1 and 65535.")
        }
        if funnel {
            guard protocolKind.allowedInFunnel else {
                throw ServeCommandError.unsupportedFunnelProtocol
            }
            guard funnelAllowedPorts.contains(port) else {
                throw ServeCommandError.invalidFunnelPort
            }
        }
        let trimmedTarget = target.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedTarget.isEmpty else {
            throw ServeCommandError.invalidTarget("Enter a local port, URL, file/folder path, or text:<value> target.")
        }
        if trimmedTarget.hasPrefix("-") {
            throw ServeCommandError.invalidTarget("Target must not start with '-'.")
        }
        if trimmedTarget.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F }) {
            throw ServeCommandError.invalidTarget("Target must not contain control characters.")
        }

        var args = [funnel ? "funnel" : "serve", "--bg", "--yes", "\(protocolKind.cliFlagName)=\(port)"]
        if protocolKind.supportsMountPath, let rawMount = mountPath?.trimmingCharacters(in: .whitespacesAndNewlines), !rawMount.isEmpty {
            if rawMount.unicodeScalars.contains(where: { $0.value <= 0x20 || $0.value == 0x7F }) {
                throw ServeCommandError.invalidMountPath
            }
            let normalized = rawMount.hasPrefix("/") ? rawMount : "/\(rawMount)"
            if normalized != "/" {
                args.append("--set-path=\(normalized)")
            }
        }
        if !protocolKind.supportsMountPath, let proxyProtocol, (proxyProtocol == 1 || proxyProtocol == 2) {
            args.append("--proxy-protocol=\(proxyProtocol)")
        }
        args.append(trimmedTarget)
        return args
    }

    // The CLI prints this link when a tailnet has not enabled Serve or Funnel.
    // Only Tailscale's own login host is accepted; endpoint URLs are ignored.
    static func approvalURL(in output: String) -> URL? {
        for token in output.split(whereSeparator: \.isWhitespace) {
            guard let url = URL(string: String(token)), url.scheme == "https",
                  url.host == "login.tailscale.com", url.user == nil, url.port == nil else { continue }
            return url
        }
        return nil
    }

    static func validateHostname(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return "" }
        guard trimmed.count <= 63, !trimmed.hasPrefix("-"), !trimmed.hasSuffix("-") else { return nil }
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-")
        guard trimmed.unicodeScalars.allSatisfy({ allowed.contains($0) }) else { return nil }
        return trimmed
    }

    static func validateNickname(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return "" }
        guard trimmed.count <= 64, !trimmed.hasPrefix("-") else { return nil }
        guard !trimmed.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F }) else { return nil }
        return trimmed
    }

    static func validateRelayPort(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return "" }
        guard trimmed.utf8.allSatisfy({ $0 >= 48 && $0 <= 57 }), UInt16(trimmed) != nil else { return nil }
        return trimmed
    }

    static func validateUserName(_ raw: String) -> String? {
        let name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if name.isEmpty { return "" }
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-")
        guard name.count <= 255, !name.hasPrefix("-"), name.unicodeScalars.allSatisfy({ allowed.contains($0) }) else { return nil }
        return name
    }

    // Tailscale lowercases share names and limits their characters.
    static func validateShareName(_ raw: String) -> String? {
        let name = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyz0123456789_() ")
        guard !name.isEmpty, name.unicodeScalars.allSatisfy({ allowed.contains($0) }) else { return nil }
        return name
    }

    static func validateEndpoints(_ raw: String) -> [String]? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return [] }
        var validated: [String] = []
        for part in trimmed.split(separator: ",", omittingEmptySubsequences: false) {
            let entry = part.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let colon = entry.lastIndex(of: ":") else { return nil }
            var host = String(entry[..<colon])
            let portText = entry[entry.index(after: colon)...]
            let bracketed = host.hasPrefix("[") && host.hasSuffix("]")
            if bracketed { host = String(host.dropFirst().dropLast()) }
            guard portText.utf8.allSatisfy({ (48...57).contains($0) }), let port = UInt16(portText), port > 0,
                  bracketed == host.contains(":"), let ip = TailscaleNetworkHelpers.canonicalIP(host) else { return nil }
            validated.append(bracketed ? "[\(ip)]:\(port)" : "\(ip):\(port)")
        }
        return validated
    }

    static func validateSubnetRoutes(_ raw: String) -> [String]? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return [] }
        let parts = trimmed.split(separator: ",", omittingEmptySubsequences: false).map {
            $0.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        var validated: [String] = []
        for part in parts {
            guard !part.isEmpty else { return nil }
            let pieces = part.split(separator: "/", omittingEmptySubsequences: false)
            guard pieces.count == 2 else { return nil }
            let ipPart = String(pieces[0])
            let prefixString = String(pieces[1])
            guard let canonical = TailscaleNetworkHelpers.canonicalIP(ipPart),
                  prefixString.utf8.allSatisfy({ $0 >= 48 && $0 <= 57 }),
                  let prefix = Int(prefixString) else { return nil }
            let maxPrefix = canonical.contains(":") ? 128 : 32
            guard prefix >= 0 && prefix <= maxPrefix else { return nil }
            validated.append("\(canonical)/\(prefix)")
        }
        return validated
    }
}

struct ExitNodeSuggestion: Decodable {
    let id: String?
    enum CodingKeys: String, CodingKey { case id = "ID" }
}

struct DriveShare: Decodable, Equatable {
    let name: String
    let path: String?
}

struct RemoteDriveShare: Equatable {
    let name: String
    let address: String
}

struct RemoteDriveMachine: Equatable {
    let name: String
    let shares: [RemoteDriveShare]
    let failed: Bool
}

struct RemoteDriveListing: Equatable {
    let tailnet: String?
    let machines: [RemoteDriveMachine]
}

// A Taildrive folder that macOS has mounted, whether from Trayscale or Finder.
struct DriveMount: Equatable {
    let address: String
    let path: String

    private var components: [String] {
        guard address.hasPrefix(TaildriveListing.baseAddress) else { return [] }
        return address.dropFirst(TaildriveListing.baseAddress.count).split(separator: "/").map { $0.removingPercentEncoding ?? String($0) }
    }
    var name: String { components.last ?? "All folders" }
    var device: String { components.count > 2 ? components[1] : "Taildrive" }

    // macOS adds a trailing slash and may encode names differently.
    func matches(_ other: String) -> Bool { components == DriveMount(address: other, path: "").components && !components.isEmpty }

    // Reads the kernel's mount table without contacting any server, so an
    // unreachable device cannot block the menu.
    static func current() -> [DriveMount] {
        var buffer: UnsafeMutablePointer<statfs>?
        let count = getmntinfo_r_np(&buffer, MNT_NOWAIT)
        guard count > 0, let buffer else { return [] }
        defer { free(buffer) }
        func text<T>(_ field: T) -> String {
            withUnsafeBytes(of: field) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        }
        return (0..<Int(count)).compactMap { index in
            let entry = buffer[index]
            let address = text(entry.f_mntfromname)
            guard text(entry.f_fstypename) == "webdav",
                  address == TaildriveListing.baseAddress || address.hasPrefix(TaildriveListing.baseAddress + "/") else { return nil }
            return DriveMount(address: address, path: text(entry.f_mntonname))
        }
    }
}

// Taildrive presents the tailnet as WebDAV folders: /tailnet/device/share.
enum TaildriveListing {
    static let baseAddress = "http://100.100.100.100:8080"

    static func address(_ components: [String]) -> String? {
        var allowed = CharacterSet.urlPathAllowed
        allowed.remove(charactersIn: "/")
        var path = ""
        for component in components {
            guard !component.isEmpty, component != ".", component != "..",
                  let encoded = component.addingPercentEncoding(withAllowedCharacters: allowed) else { return nil }
            path += "/" + encoded
        }
        return baseAddress + path
    }

    // Names of the folders directly inside `parent`. Names come from other devices,
    // so addresses are rebuilt from them instead of trusting a returned link.
    static func children(of parent: [String], in xml: Data) throws -> [String] {
        let reader = HrefReader()
        let parser = XMLParser(data: xml)
        parser.shouldProcessNamespaces = true
        parser.shouldResolveExternalEntities = false
        parser.delegate = reader
        guard parser.parse(), reader.sawMultistatus else {
            throw TailscaleClientError.invalidResponse("Taildrive returned an unreadable folder list.")
        }
        var names: [String] = []
        for href in reader.hrefs {
            var path = Substring(href)
            if let scheme = path.range(of: "://") {
                path = path[scheme.upperBound...].drop { $0 != "/" }
            }
            // Taildrive encodes the last name but can leave the parent path as is, so
            // compare each parent name both ways. Split first: an encoded slash must
            // not add a path level.
            let raw = path.split(separator: "/").map(String.init)
            guard raw.count == parent.count + 1,
                  zip(raw, parent).allSatisfy({ $0 == $1 || $0.removingPercentEncoding == $1 }),
                  let name = raw.last?.removingPercentEncoding, name != ".", name != "..", !name.contains("/"),
                  !name.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F }),
                  !names.contains(name) else { continue }
            names.append(name)
        }
        return names.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    private final class HrefReader: NSObject, XMLParserDelegate {
        var hrefs: [String] = []
        var sawMultistatus = false
        private var text: String?

        func parser(_ parser: XMLParser, didStartElement element: String, namespaceURI: String?,
                    qualifiedName: String?, attributes: [String: String]) {
            guard namespaceURI == "DAV:" else { return }
            if element == "multistatus" { sawMultistatus = true }
            if element == "href" { text = "" }
        }

        func parser(_ parser: XMLParser, foundCharacters string: String) { text?.append(string) }

        func parser(_ parser: XMLParser, didEndElement element: String, namespaceURI: String?, qualifiedName: String?) {
            guard namespaceURI == "DAV:", element == "href", let text else { return }
            hrefs.append(text.trimmingCharacters(in: .whitespacesAndNewlines))
            self.text = nil
        }
    }
}

struct PingResult: Decodable {
    let ip: String?
    let nodeIP: String?
    let nodeName: String?
    let err: String?
    let latencySeconds: Double?
    let endpoint: String?
    let peerRelay: String?
    let derpRegionCode: String?
    let isLocalIP: Bool?

    enum CodingKeys: String, CodingKey {
        case ip = "IP", nodeIP = "NodeIP", nodeName = "NodeName", err = "Err"
        case latencySeconds = "LatencySeconds", endpoint = "Endpoint"
        case peerRelay = "PeerRelay", derpRegionCode = "DERPRegionCode"
        case isLocalIP = "IsLocalIP"
    }

    var formattedSummary: String {
        if let err, !err.isEmpty { return "Failed: \(diagnosticText(err))" }
        let ms = latencySeconds.map { String(format: "%.1f ms", $0 * 1000.0) } ?? "OK"
        if let ep = endpoint, !ep.isEmpty { return "\(ms) · Direct (\(ep))" }
        if let relay = peerRelay, !relay.isEmpty { return "\(ms) · Peer Relay (\(relay))" }
        if let derp = derpRegionCode, !derp.isEmpty { return "\(ms) · DERP (\(derp))" }
        return ms
    }
}

struct TailscaleProfile: Decodable {
    struct NetworkProfileInfo: Decodable {
        let magicDNSName: String?
        let domainName: String?
        let displayName: String?
        enum CodingKeys: String, CodingKey {
            case magicDNSName = "MagicDNSName", domainName = "DomainName", displayName = "DisplayName"
        }
    }
    struct UserProfileInfo: Decodable {
        let loginName: String?
        let displayName: String?
        enum CodingKeys: String, CodingKey {
            case loginName = "LoginName", displayName = "DisplayName"
        }
    }
    let id: String
    let name: String?
    let networkProfile: NetworkProfileInfo?
    let userProfile: UserProfileInfo?

    enum CodingKeys: String, CodingKey {
        case id = "ID", name = "Name", networkProfile = "NetworkProfile", userProfile = "UserProfile"
    }

    var displayLabel: String {
        let tailnet = networkProfile?.displayName ?? networkProfile?.domainName ?? networkProfile?.magicDNSName
        let account = userProfile?.loginName ?? name ?? id
        if let tailnet, !tailnet.isEmpty, tailnet != account {
            return "\(account) (\(tailnet))"
        }
        return account
    }
}

struct EgressCheckResult {
    let ipv4: String?
    let ipv6: String?
    let ipv4Error: String?
    let ipv6Error: String?

    static func publicAddress(_ body: String, ipv6: Bool) -> String? {
        let value = body.trimmingCharacters(in: .whitespacesAndNewlines)
        guard value.contains(":") == ipv6,
              let canonical = TailscaleNetworkHelpers.canonicalIP(value),
              TailscaleNetworkHelpers.isPublicIP(canonical) else { return nil }
        return canonical
    }
}

typealias Preferences = DaemonPreferences

struct WaitingFile: Decodable {
    let name: String
    let size: Int64
    enum CodingKeys: String, CodingKey { case name = "Name", size = "Size" }
}

struct EmptyObject: Decodable {}

struct IpnNotify: Decodable {
    let state: Int?
    let prefs: DaemonPreferences?
    let filesWaiting: EmptyObject?
    let browseToURL: String?
    let errMessage: String?
    enum CodingKeys: String, CodingKey {
        case state = "State", prefs = "Prefs", filesWaiting = "FilesWaiting"
        case browseToURL = "BrowseToURL", errMessage = "ErrMessage"
    }
}

struct ReceiveSummary: Equatable {
    let moved: Int
    let total: Int

    static func parse(_ stdout: String) -> ReceiveSummary? {
        guard let line = stdout.components(separatedBy: .newlines)
            .map({ $0.trimmingCharacters(in: .whitespaces) })
            .last(where: { !$0.isEmpty }) else { return nil }
        let pieces = line.split(separator: " ", omittingEmptySubsequences: false)
        guard pieces.count == 3, pieces[0] == "moved", pieces[2] == "files" else { return nil }
        let counts = pieces[1].split(separator: "/", omittingEmptySubsequences: false)
        guard counts.count == 2, counts.allSatisfy({ !$0.isEmpty && $0.utf8.allSatisfy { $0 >= 48 && $0 <= 57 } }),
              let moved = Int(counts[0]), let total = Int(counts[1]), moved <= total else { return nil }
        return ReceiveSummary(moved: moved, total: total)
    }
}

// MARK: - Native Unix-socket HTTP/1.1 LocalAPI transport

struct UnixHTTPResponse {
    let statusCode: Int
    let body: Data
}

// Strict RFC 9112 incremental chunked transfer decoder for both buffered and
// streaming LocalAPI responses. Enforces bounded chunk sizes and line lengths.
struct HTTPChunkedDecoder {
    private enum State {
        case sizeLine
        case data(Int)
        case dataCRLF
        case trailers
        case finished
    }

    private let maxBodyBytes: Int?
    private let maxChunkBytes: Int
    private var state: State = .sizeLine
    private var buffer = Data()
    private var totalBytes = 0
    private var trailerBytes = 0

    var isFinished: Bool {
        if case .finished = state { return true }
        return false
    }

    init(maxBodyBytes: Int? = nil, maxChunkBytes: Int = 4 * 1_024 * 1_024) {
        self.maxBodyBytes = maxBodyBytes
        self.maxChunkBytes = maxBodyBytes.map { min($0, maxChunkBytes) } ?? maxChunkBytes
    }

    mutating func push(_ input: Data) throws -> Data {
        if !input.isEmpty { buffer.append(input) }
        var output = Data()
        while true {
            switch state {
            case .sizeLine:
                guard let crlf = buffer.range(of: Data([0x0d, 0x0a])) else {
                    if buffer.count > 128 {
                        throw TailscaleClientError.invalidResponse("Malformed chunked LocalAPI response (oversized chunk header).")
                    }
                    return output
                }
                let lineLen = crlf.lowerBound - buffer.startIndex
                guard lineLen > 0, lineLen <= 128 else {
                    throw TailscaleClientError.invalidResponse("Malformed chunked LocalAPI response (invalid chunk header).")
                }
                let rawLine = String(decoding: buffer[buffer.startIndex..<crlf.lowerBound], as: UTF8.self)
                buffer.removeSubrange(buffer.startIndex..<crlf.upperBound)
                let sizeToken = rawLine.split(separator: ";", maxSplits: 1, omittingEmptySubsequences: false).first
                    .map { $0.trimmingCharacters(in: CharacterSet(charactersIn: " \t")) } ?? ""
                guard !sizeToken.isEmpty, sizeToken.utf8.count <= 16,
                      sizeToken.utf8.allSatisfy({
                          (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0)
                      }),
                      let chunkSize = UInt64(sizeToken, radix: 16),
                      chunkSize <= UInt64(maxChunkBytes) else {
                    throw TailscaleClientError.invalidResponse("Malformed or oversized chunk in LocalAPI response.")
                }
                let count = Int(chunkSize)
                if let limit = maxBodyBytes, count > limit - totalBytes {
                    throw TailscaleClientError.invalidResponse("Tailscale LocalAPI response exceeded the output size limit.")
                }
                state = count == 0 ? .trailers : .data(count)

            case .data(let remaining):
                guard !buffer.isEmpty else { return output }
                let take = min(remaining, buffer.count)
                let end = buffer.index(buffer.startIndex, offsetBy: take)
                output.append(buffer[buffer.startIndex..<end])
                buffer.removeSubrange(buffer.startIndex..<end)
                totalBytes += take
                if take == remaining {
                    state = .dataCRLF
                } else {
                    state = .data(remaining - take)
                    return output
                }

            case .dataCRLF:
                guard buffer.count >= 2 else { return output }
                let first = buffer[buffer.startIndex]
                let second = buffer[buffer.index(after: buffer.startIndex)]
                guard first == 0x0d && second == 0x0a else {
                    throw TailscaleClientError.invalidResponse("Malformed chunked LocalAPI response (missing chunk terminator).")
                }
                buffer.removeFirst(2)
                if buffer.isEmpty { buffer = Data() }
                state = .sizeLine

            case .trailers:
                guard let crlf = buffer.range(of: Data([0x0d, 0x0a])) else {
                    if trailerBytes + buffer.count > 16_384 {
                        throw TailscaleClientError.invalidResponse("Oversized chunked trailers in LocalAPI response.")
                    }
                    return output
                }
                let lineLen = crlf.lowerBound - buffer.startIndex
                trailerBytes += lineLen + 2
                guard trailerBytes <= 16_384 else {
                    throw TailscaleClientError.invalidResponse("Oversized chunked trailers in LocalAPI response.")
                }
                buffer.removeSubrange(buffer.startIndex..<crlf.upperBound)
                if lineLen == 0 {
                    state = .finished
                }

            case .finished:
                guard buffer.isEmpty else {
                    throw TailscaleClientError.invalidResponse("Unexpected trailing data after chunked LocalAPI response.")
                }
                return output
            }
        }
    }
}

enum UnixHTTPClient {
    private static let maximumHeaderBytes = 32_768

    static func request(socketPath: String, method: String = "GET", path: String,
                        host: String = "local-tailscaled.sock", timeout: TimeInterval,
                        maxBodyBytes: Int = 8 * 1_024 * 1_024, requireRootPeer: Bool = false,
                        cancellation: CancellationToken? = nil) throws -> UnixHTTPResponse {
        guard validRequestTarget(method: method, path: path, host: host) else {
            throw TailscaleClientError.invalidResponse("Invalid LocalAPI request parameters.")
        }
        if cancellation?.isCancelled == true { throw TailscaleClientError.cancelled }
        let boundedTimeout = max(0.05, timeout)
        let deadline = DispatchTime.now().uptimeNanoseconds + UInt64(boundedTimeout * 1_000_000_000)
        let wakePipe = try CancelWakePipe(cancellation: cancellation)
        defer { wakePipe.close() }
        if cancellation?.isCancelled == true { throw TailscaleClientError.cancelled }

        let fd = try openConnectedSocket(path: socketPath, deadline: deadline,
                                         requireRootPeer: requireRootPeer,
                                         cancelFD: wakePipe.readFD, cancellation: cancellation)
        defer { _ = closeFD(fd) }

        let requestText = "\(method) \(path) HTTP/1.1\r\nHost: \(host)\r\nUser-Agent: Trayscale\r\nConnection: close\r\n\r\n"
        try writeAll(Data(requestText.utf8), to: fd, deadline: deadline,
                     cancelFD: wakePipe.readFD, cancellation: cancellation)

        var pending = Data()
        var buffer = [UInt8](repeating: 0, count: 16_384)
        var statusCode: Int?
        var isChunked = false
        var contentLength: Int?

        while statusCode == nil {
            let count = try readChunk(from: fd, into: &buffer, deadline: deadline,
                                      cancelFD: wakePipe.readFD, cancellation: cancellation)
            guard count > 0 else {
                throw TailscaleClientError.invalidResponse("Tailscale LocalAPI closed the connection before sending headers.")
            }
            pending.append(contentsOf: buffer.prefix(count))
            while statusCode == nil {
                let delimiter = pending.range(of: Data([0x0d, 0x0a, 0x0d, 0x0a]))
                    ?? pending.range(of: Data([0x0a, 0x0a]))
                guard let end = delimiter else {
                    if pending.count > maximumHeaderBytes {
                        throw TailscaleClientError.invalidResponse("LocalAPI response headers are too large.")
                    }
                    break
                }
                guard end.upperBound - pending.startIndex <= maximumHeaderBytes else {
                    throw TailscaleClientError.invalidResponse("LocalAPI response headers are too large.")
                }
                let headerText = String(decoding: pending[pending.startIndex..<end.lowerBound], as: UTF8.self)
                pending.removeSubrange(pending.startIndex..<end.upperBound)
                let parsed = try parseResponseHeaders(headerText, maxBodyBytes: maxBodyBytes)
                if (100..<200).contains(parsed.statusCode) { continue }
                statusCode = parsed.statusCode
                isChunked = parsed.isChunked
                contentLength = parsed.contentLength
            }
        }

        let code = statusCode!
        if code == 204 || code == 304 || method == "HEAD" {
            return UnixHTTPResponse(statusCode: code, body: Data())
        }

        if isChunked {
            var decoder = HTTPChunkedDecoder(maxBodyBytes: maxBodyBytes)
            var body = try decoder.push(pending)
            pending.removeAll(keepingCapacity: false)
            while !decoder.isFinished {
                let count = try readChunk(from: fd, into: &buffer, deadline: deadline,
                                          cancelFD: wakePipe.readFD, cancellation: cancellation)
                guard count > 0 else {
                    throw TailscaleClientError.invalidResponse("Truncated chunked LocalAPI response.")
                }
                body.append(try decoder.push(Data(buffer.prefix(count))))
            }
            return UnixHTTPResponse(statusCode: code, body: body)
        }

        if let expected = contentLength {
            var body = Data()
            body.reserveCapacity(min(expected, 65_536))
            if !pending.isEmpty {
                guard pending.count <= expected else {
                    throw TailscaleClientError.invalidResponse("LocalAPI response exceeded declared Content-Length.")
                }
                body.append(pending)
                pending.removeAll(keepingCapacity: false)
            }
            while body.count < expected {
                let count = try readChunk(from: fd, into: &buffer, deadline: deadline,
                                          cancelFD: wakePipe.readFD, cancellation: cancellation)
                guard count > 0 else {
                    throw TailscaleClientError.invalidResponse("Truncated LocalAPI response.")
                }
                let remaining = expected - body.count
                guard count <= remaining else {
                    throw TailscaleClientError.invalidResponse("LocalAPI response exceeded declared Content-Length.")
                }
                body.append(contentsOf: buffer.prefix(count))
            }
            return UnixHTTPResponse(statusCode: code, body: body)
        }

        var body = Data()
        if !pending.isEmpty {
            guard pending.count <= maxBodyBytes else {
                throw TailscaleClientError.invalidResponse("Tailscale LocalAPI response exceeded the output size limit.")
            }
            body.append(pending)
            pending.removeAll(keepingCapacity: false)
        }
        while true {
            let count = try readChunk(from: fd, into: &buffer, deadline: deadline,
                                      cancelFD: wakePipe.readFD, cancellation: cancellation)
            if count == 0 { return UnixHTTPResponse(statusCode: code, body: body) }
            guard body.count + count <= maxBodyBytes else {
                throw TailscaleClientError.invalidResponse("Tailscale LocalAPI response exceeded the output size limit.")
            }
            body.append(contentsOf: buffer.prefix(count))
        }
    }

    static func stream(socketPath: String, path: String, host: String = "local-tailscaled.sock",
                       handshakeTimeout: TimeInterval = 8, requireRootPeer: Bool = false,
                       cancellation: CancellationToken?,
                       onChunk: (Data) -> Void, handshakeComplete: () -> Bool) throws {
        guard validRequestTarget(method: "GET", path: path, host: host) else {
            throw TailscaleClientError.invalidResponse("Invalid LocalAPI stream parameters.")
        }
        if cancellation?.isCancelled == true { throw TailscaleClientError.cancelled }
        let handshakeDeadline = DispatchTime.now().uptimeNanoseconds + UInt64(max(0.1, handshakeTimeout) * 1_000_000_000)
        let wakePipe = try CancelWakePipe(cancellation: cancellation)
        defer { wakePipe.close() }
        if cancellation?.isCancelled == true { throw TailscaleClientError.cancelled }

        let fd = try openConnectedSocket(path: socketPath, deadline: handshakeDeadline,
                                         requireRootPeer: requireRootPeer,
                                         cancelFD: wakePipe.readFD, cancellation: cancellation)
        defer { _ = closeFD(fd) }

        let requestText = "GET \(path) HTTP/1.1\r\nHost: \(host)\r\nUser-Agent: Trayscale\r\nConnection: close\r\n\r\n"
        try writeAll(Data(requestText.utf8), to: fd, deadline: handshakeDeadline,
                     cancelFD: wakePipe.readFD, cancellation: cancellation)

        var buffer = [UInt8](repeating: 0, count: 16_384)
        while true {
            if cancellation?.isCancelled == true { throw TailscaleClientError.cancelled }
            let deadline: UInt64? = handshakeComplete() ? nil : handshakeDeadline
            let count = try readChunk(from: fd, into: &buffer, deadline: deadline,
                                      cancelFD: wakePipe.readFD, cancellation: cancellation)
            if count == 0 { return }
            onChunk(Data(buffer.prefix(count)))
            if cancellation?.isCancelled == true { throw TailscaleClientError.cancelled }
        }
    }

    fileprivate struct ParsedHeaders {
        let statusCode: Int
        let isChunked: Bool
        let contentLength: Int?
    }

    fileprivate static func parseResponseHeaders(_ header: String, maxBodyBytes: Int?) throws -> ParsedHeaders {
        // Normalize CRLF to LF before splitting: in Swift, "\r\n" is a single
        // Character grapheme cluster and does not equal "\r" or "\n".
        let lines = header.replacingOccurrences(of: "\r\n", with: "\n")
            .split(separator: "\n", omittingEmptySubsequences: false)
        guard let statusLine = lines.first else {
            throw TailscaleClientError.invalidResponse("Failed to parse LocalAPI response headers.")
        }
        let words = statusLine.split(separator: " ")
        guard words.count >= 2, words[0].hasPrefix("HTTP/"), let code = Int(words[1]),
              (100...599).contains(code) else {
            throw TailscaleClientError.invalidResponse("Failed to parse LocalAPI response headers.")
        }
        var isChunked = false
        var sawTransferEncoding = false
        var contentLength: Int?
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let name = line[..<colon].trimmingCharacters(in: CharacterSet(charactersIn: " \t")).lowercased()
            let value = line[line.index(after: colon)...].trimmingCharacters(in: CharacterSet(charactersIn: " \t"))
            if name == "transfer-encoding" {
                guard !sawTransferEncoding else {
                    throw TailscaleClientError.invalidResponse("Duplicate Transfer-Encoding header in LocalAPI response.")
                }
                sawTransferEncoding = true
                let tokens = value.split(separator: ",").map { $0.trimmingCharacters(in: CharacterSet(charactersIn: " \t")).lowercased() }.filter { !$0.isEmpty }
                guard tokens == ["chunked"] else {
                    throw TailscaleClientError.invalidResponse("Unsupported Transfer-Encoding in LocalAPI response.")
                }
                isChunked = true
            } else if name == "content-length" {
                guard !value.isEmpty, value.utf8.allSatisfy({ (48...57).contains($0) }),
                      let parsed = Int(value), parsed >= 0 else {
                    throw TailscaleClientError.invalidResponse("Invalid Content-Length in LocalAPI response.")
                }
                if let existing = contentLength, existing != parsed {
                    throw TailscaleClientError.invalidResponse("Conflicting Content-Length headers in LocalAPI response.")
                }
                if let limit = maxBodyBytes, parsed > limit {
                    throw TailscaleClientError.invalidResponse("Tailscale LocalAPI response exceeded the output size limit.")
                }
                contentLength = parsed
            }
        }
        if sawTransferEncoding && contentLength != nil {
            throw TailscaleClientError.invalidResponse("Ambiguous LocalAPI response framing.")
        }
        return ParsedHeaders(statusCode: code, isChunked: isChunked, contentLength: contentLength)
    }

    private static func validRequestTarget(method: String, path: String, host: String) -> Bool {
        let forbidden = CharacterSet.controlCharacters.union(.whitespacesAndNewlines)
        return !method.isEmpty && !host.isEmpty && path.hasPrefix("/")
            && method.rangeOfCharacter(from: forbidden) == nil
            && path.rangeOfCharacter(from: forbidden) == nil
            && host.rangeOfCharacter(from: forbidden) == nil
    }

    private static func openConnectedSocket(path: String, deadline: UInt64, requireRootPeer: Bool,
                                            cancelFD: Int32, cancellation: CancellationToken?) throws -> Int32 {
        #if canImport(Darwin)
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        #else
        let fd = Glibc.socket(AF_UNIX, Int32(SOCK_STREAM.rawValue), 0)
        #endif
        guard fd >= 0 else {
            throw TailscaleClientError.transport("Failed to create LocalAPI socket (\(String(cString: strerror(errno)))).")
        }
        do {
            let flags = fcntl(fd, F_GETFL)
            guard fcntl(fd, F_SETFD, FD_CLOEXEC) == 0,
                  flags >= 0, fcntl(fd, F_SETFL, flags | O_NONBLOCK) == 0 else {
                throw TailscaleClientError.transport("Failed to configure LocalAPI socket.")
            }
            #if canImport(Darwin)
            var noSignal: Int32 = 1
            guard setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSignal,
                             socklen_t(MemoryLayout<Int32>.size)) == 0 else {
                throw TailscaleClientError.transport("Failed to configure LocalAPI socket.")
            }
            #endif

            var address = sockaddr_un()
            address.sun_family = sa_family_t(AF_UNIX)
            #if canImport(Darwin)
            address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
            #endif
            let pathBytes = Array(path.utf8CString)
            guard path.hasPrefix("/"), !path.contains("\0"),
                  pathBytes.count <= MemoryLayout.size(ofValue: address.sun_path) else {
                throw TailscaleClientError.configuration("Tailscale socket must be an absolute path shorter than 104 bytes.")
            }
            withUnsafeMutableBytes(of: &address.sun_path) { destination in
                pathBytes.withUnsafeBufferPointer { source in
                    destination.baseAddress!.copyMemory(from: source.baseAddress!, byteCount: pathBytes.count)
                }
            }
            let rc = withUnsafePointer(to: &address) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    #if canImport(Darwin)
                    Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
                    #else
                    Glibc.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
                    #endif
                }
            }
            if rc != 0 {
                let err = errno
                guard err == EINPROGRESS else {
                    throw TailscaleClientError.transport("Unable to connect to Tailscale daemon (\(String(cString: strerror(err)))).")
                }
                try pollWait(fd, events: Int16(POLLOUT), deadline: deadline,
                             cancelFD: cancelFD, cancellation: cancellation)
                var socketError: Int32 = 0
                var errorLength = socklen_t(MemoryLayout<Int32>.size)
                guard getsockopt(fd, SOL_SOCKET, SO_ERROR, &socketError, &errorLength) == 0 else {
                    throw TailscaleClientError.transport("Failed to verify Tailscale daemon connection (\(String(cString: strerror(errno)))).")
                }
                guard socketError == 0 else {
                    throw TailscaleClientError.transport("Unable to connect to Tailscale daemon (\(String(cString: strerror(socketError)))).")
                }
            }

            if requireRootPeer {
                #if canImport(Darwin)
                var peerUID: uid_t = uid_t.max
                var peerGID: gid_t = gid_t.max
                guard getpeereid(fd, &peerUID, &peerGID) == 0, peerUID == 0 else {
                    throw TailscaleClientError.untrustedPeer
                }
                #else
                var cred = ucred()
                var credLen = socklen_t(MemoryLayout<ucred>.size)
                guard getsockopt(fd, SOL_SOCKET, SO_PEERCRED, &cred, &credLen) == 0, cred.uid == 0 else {
                    throw TailscaleClientError.untrustedPeer
                }
                #endif
            }
            return fd
        } catch {
            _ = closeFD(fd)
            throw error
        }
    }

    private static func writeAll(_ payload: Data, to fd: Int32, deadline: UInt64,
                                 cancelFD: Int32, cancellation: CancellationToken?) throws {
        var offset = 0
        #if canImport(Darwin)
        let sendFlags: Int32 = 0
        #else
        let sendFlags = Int32(MSG_NOSIGNAL)
        #endif
        while offset < payload.count {
            try pollWait(fd, events: Int16(POLLOUT), deadline: deadline,
                         cancelFD: cancelFD, cancellation: cancellation)
            let written = payload.withUnsafeBytes { bytes -> Int in
                #if canImport(Darwin)
                return Darwin.send(fd, bytes.baseAddress!.advanced(by: offset), payload.count - offset, sendFlags)
                #else
                return Glibc.send(fd, bytes.baseAddress!.advanced(by: offset), payload.count - offset, sendFlags)
                #endif
            }
            if written > 0 { offset += written; continue }
            if written < 0 && (errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK) { continue }
            let code = written == 0 ? EPIPE : errno
            throw TailscaleClientError.transport("Failed to write to Tailscale LocalAPI (\(String(cString: strerror(code)))).")
        }
    }

    private static func readChunk(from fd: Int32, into buffer: inout [UInt8], deadline: UInt64?,
                                  cancelFD: Int32, cancellation: CancellationToken?) throws -> Int {
        while true {
            try pollWait(fd, events: Int16(POLLIN), deadline: deadline,
                         cancelFD: cancelFD, cancellation: cancellation)
            let count = buffer.withUnsafeMutableBytes { bytes -> Int in
                #if canImport(Darwin)
                return Darwin.recv(fd, bytes.baseAddress!, bytes.count, 0)
                #else
                return Glibc.recv(fd, bytes.baseAddress!, bytes.count, 0)
                #endif
            }
            if count >= 0 { return count }
            if errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK { continue }
            throw TailscaleClientError.transport("Failed to read from Tailscale LocalAPI (\(String(cString: strerror(errno)))).")
        }
    }

    private static func pollWait(_ descriptor: Int32, events: Int16, deadline: UInt64?,
                                 cancelFD: Int32, cancellation: CancellationToken?) throws {
        while true {
            if cancellation?.isCancelled == true { throw TailscaleClientError.cancelled }
            let milliseconds: Int32
            if let deadline {
                let now = DispatchTime.now().uptimeNanoseconds
                guard now < deadline else { throw TailscaleClientError.timedOut }
                milliseconds = Int32(min(UInt64(Int32.max), (deadline - now + 999_999) / 1_000_000))
            } else {
                milliseconds = -1
            }
            var fds = [pollfd(fd: descriptor, events: events, revents: 0)]
            if cancelFD >= 0 {
                fds.append(pollfd(fd: cancelFD, events: Int16(POLLIN), revents: 0))
            }
            let result = fds.withUnsafeMutableBufferPointer { buf -> Int32 in
                #if canImport(Darwin)
                return Darwin.poll(buf.baseAddress, nfds_t(buf.count), milliseconds)
                #else
                return Glibc.poll(buf.baseAddress, nfds_t(buf.count), milliseconds)
                #endif
            }
            if result < 0 && errno == EINTR { continue }
            if result == 0 { throw TailscaleClientError.timedOut }
            guard result > 0 else {
                throw TailscaleClientError.transport("LocalAPI poll failed (\(String(cString: strerror(errno)))).")
            }
            if fds.count > 1 && fds[1].revents != 0 {
                throw TailscaleClientError.cancelled
            }
            if fds[0].revents & Int16(POLLNVAL) != 0 {
                throw TailscaleClientError.transport("LocalAPI socket descriptor became invalid.")
            }
            if fds[0].revents & (events | Int16(POLLHUP) | Int16(POLLERR)) != 0 { return }
        }
    }
}

// MARK: - CLI and Unix-socket LocalAPI

final class TailscaleClient: Sendable {
    let configuration: RuntimeConfiguration
    private let executor: ProcessExecutor

    init(configuration: RuntimeConfiguration, executor: ProcessExecutor = .shared) {
        self.configuration = configuration
        self.executor = executor
    }

    func runCLI(_ args: [String], timeout: TimeInterval? = 30,
                cancellation: CancellationToken? = nil) -> CommandResult {
        executor.run(executable: configuration.tailscalePath,
                     arguments: ["--socket=\(configuration.socketPath)"] + args,
                     timeout: timeout, cancellation: cancellation)
    }

    func status(cancellation: CancellationToken? = nil) throws -> TailscaleStatus {
        let data = try request(path: "/localapi/v0/status", timeout: 8, cancellation: cancellation)
        return try decode(TailscaleStatus.self, from: data, label: "status")
    }

    func preferences(cancellation: CancellationToken? = nil) throws -> DaemonPreferences {
        let data = try request(path: "/localapi/v0/prefs", timeout: 8, cancellation: cancellation)
        return try decode(DaemonPreferences.self, from: data, label: "preferences")
    }

    func waitingFiles(waitSeconds: Int = 0, cancellation: CancellationToken? = nil) throws -> [WaitingFile] {
        let wait = max(0, min(waitSeconds, 60))
        // Give tailscaled generous headroom past waitsec (especially across brief
        // macOS wake/rebind stalls) so long-polls do not prematurely time out.
        let headroom = wait > 0 ? 15 : 8
        let data = try request(path: "/localapi/v0/files/?waitsec=\(wait)",
                               timeout: TimeInterval(wait + headroom), cancellation: cancellation)
        return try decode(Optional<[WaitingFile]>.self, from: data, label: "inbox") ?? []
    }

    func ping(ip: String, timeout: TimeInterval = 8, cancellation: CancellationToken? = nil) throws -> PingResult {
        guard let canonical = TailscaleNetworkHelpers.canonicalIP(ip) else {
            throw TailscaleClientError.invalidResponse("Invalid Tailscale peer IP address for ping.")
        }
        let allowed = CharacterSet(charactersIn: "0123456789abcdefABCDEF.")
        let encoded = canonical.addingPercentEncoding(withAllowedCharacters: allowed) ?? canonical
        let data = try request(path: "/localapi/v0/ping?ip=\(encoded)&type=disco",
                               method: "POST", timeout: timeout, cancellation: cancellation)
        return try decode(PingResult.self, from: data, label: "ping")
    }

    func profiles(cancellation: CancellationToken? = nil) throws -> [TailscaleProfile] {
        let data = try request(path: "/localapi/v0/profiles/", timeout: 5, cancellation: cancellation)
        return try decode(Optional<[TailscaleProfile]>.self, from: data, label: "profiles") ?? []
    }

    func currentProfile(cancellation: CancellationToken? = nil) throws -> TailscaleProfile? {
        let data = try request(path: "/localapi/v0/profiles/current", timeout: 5, cancellation: cancellation)
        return try decode(Optional<TailscaleProfile>.self, from: data, label: "current profile")
    }

    func driveShares(cancellation: CancellationToken? = nil) throws -> [DriveShare] {
        let data = try request(path: "/localapi/v0/drive/shares", timeout: 5, cancellation: cancellation)
        return try decode(Optional<[DriveShare]>.self, from: data, label: "shared folders") ?? []
    }

    // Lists folders other devices share with this Mac. tailscaled includes only
    // online devices whose policy allows access, and only folders it may open.
    func remoteDrives() throws -> RemoteDriveListing {
        var machines: [RemoteDriveMachine] = []
        let tailnets = try driveFolders(in: [])
        for tailnet in tailnets {
            let names = try driveFolders(in: [tailnet])
            var results = [RemoteDriveMachine?](repeating: nil, count: names.count)
            let lock = NSLock()
            DispatchQueue.concurrentPerform(iterations: names.count) { index in
                // One slow or unreachable device must not hide the others.
                let folders = try? driveFolders(in: [tailnet, names[index]])
                let shares = (folders ?? []).compactMap { folder in
                    TaildriveListing.address([tailnet, names[index], folder]).map { RemoteDriveShare(name: folder, address: $0) }
                }
                lock.lock()
                results[index] = RemoteDriveMachine(name: names[index], shares: shares, failed: folders == nil)
                lock.unlock()
            }
            machines += results.compactMap { $0 }
        }
        return RemoteDriveListing(tailnet: tailnets.count == 1 ? tailnets[0] : nil, machines: machines)
    }

    private func driveFolders(in path: [String]) throws -> [String] {
        guard let address = path.isEmpty ? TaildriveListing.baseAddress : TaildriveListing.address(path) else { return [] }
        let result = executor.run(executable: "/usr/bin/curl", arguments: [
            "-q", "--silent", "--show-error", "--fail", "--noproxy", "*", "--proto", "=http",
            "--connect-timeout", "3", "--max-time", "6", "--max-filesize", "1048576",
            "--request", "PROPFIND", "--header", "Depth: 1", "--", address + "/"
        ], timeout: 8)
        guard result.succeeded, !result.outputTruncated else {
            throw TailscaleClientError.invalidResponse("Taildrive did not respond. Check that your tailnet policy allows this Mac to use it.")
        }
        return try TaildriveListing.children(of: path, in: Data(result.stdout.utf8))
    }

    func suggestExitNode(cancellation: CancellationToken? = nil) throws -> ExitNodeSuggestion {
        let data = try request(path: "/localapi/v0/suggest-exit-node", timeout: 8, cancellation: cancellation)
        return try decode(ExitNodeSuggestion.self, from: data, label: "Exit Node suggestion")
    }

    func serveConfig(cancellation: CancellationToken? = nil) throws -> ServeConfig {
        let data = try request(path: "/localapi/v0/serve-config", timeout: 5, cancellation: cancellation)
        if data.isEmpty { return ServeConfig(tcp: nil, web: nil, allowFunnel: nil, services: nil, foreground: nil) }
        return try decode(Optional<ServeConfig>.self, from: data, label: "serve configuration")
            ?? ServeConfig(tcp: nil, web: nil, allowFunnel: nil, services: nil, foreground: nil)
    }

    // Explicitly on-demand only; never invoked automatically in the background.
    // Probes IPv4 and IPv6 concurrently to halve worst-case latency on IPv4-only links.
    func checkEgressIP(cancellation: CancellationToken? = nil) -> EgressCheckResult {
        func probe(flag: String, url: String) -> (String?, String?) {
            let result = executor.run(executable: "/usr/bin/curl", arguments: [
                "--disable", "--silent", "--show-error", "--fail",
                "--proto", "=https", "--proto-redir", "=https",
                "--connect-timeout", "4", "--max-time", "6", "--max-filesize", "256",
                flag, url
            ], timeout: 8, cancellation: cancellation)
            if result.cancelled { return (nil, "Cancelled") }
            guard result.succeeded else { return (nil, result.failureMessage) }
            guard !result.outputTruncated else { return (nil, "No valid public IP in response") }
            let wantIPv6 = (flag == "-6")
            if let ip = EgressCheckResult.publicAddress(result.stdout, ipv6: wantIPv6) {
                return (ip, nil)
            }
            // On IPv4-only macOS links, getaddrinfo can synthesize ::ffff:<IPv4>
            // for dual-stack probe hosts, causing curl -6 to return an IPv4 address.
            if wantIPv6, EgressCheckResult.publicAddress(result.stdout, ipv6: false) != nil {
                return (nil, "IPv6 unavailable (reached via IPv4)")
            }
            return (nil, "No valid public IP in response")
        }
        let group = DispatchGroup()
        let lock = NSLock()
        var v4Result: (String?, String?) = (nil, "Cancelled")
        var v6Result: (String?, String?) = (nil, "Cancelled")
        group.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            let outcome = probe(flag: "-4", url: "https://api.ipify.org")
            lock.lock(); v4Result = outcome; lock.unlock()
            group.leave()
        }
        group.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            let outcome = probe(flag: "-6", url: "https://api64.ipify.org")
            lock.lock(); v6Result = outcome; lock.unlock()
            group.leave()
        }
        group.wait()
        return EgressCheckResult(ipv4: v4Result.0, ipv6: v6Result.0,
                                 ipv4Error: v4Result.1, ipv6Error: v6Result.1)
    }

    private func request(path: String, method: String = "GET", timeout: TimeInterval,
                         cancellation: CancellationToken?) throws -> Data {
        let response = try UnixHTTPClient.request(socketPath: configuration.socketPath,
                                                  method: method, path: path,
                                                  timeout: timeout, cancellation: cancellation)
        guard response.statusCode == 200 else {
            let text = String(decoding: response.body.prefix(4_096), as: UTF8.self)
            throw TailscaleClientError.httpStatus(response.statusCode, Self.httpErrorBody(text))
        }
        return response.body
    }

    private func decode<T: Decodable>(_ type: T.Type, from data: Data, label: String) throws -> T {
        do { return try JSONDecoder().decode(type, from: data) }
        catch {
            // Never log preferences JSON: it can contain private daemon fields.
            throw TailscaleClientError.invalidResponse("Failed to decode Tailscale \(label) response. Check CLI and daemon versions.")
        }
    }

    fileprivate static func httpErrorBody(_ body: String) -> String {
        let trimmed = body.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("{") || trimmed.hasPrefix("[") {
            if let data = trimmed.data(using: .utf8),
               let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
                for key in ["error", "Error", "message", "Message"] {
                    if let message = object[key] as? String { return diagnosticText(message) }
                }
            }
            // An unexpected JSON document must not disclose Prefs/private keys.
            return "Daemon returned an error response."
        }
        return diagnosticText(trimmed)
    }
}

// MARK: - Bounded NDJSON bus streaming over native Unix-socket HTTP/1.1

// Internal so the stream boundary can be exercised without a real daemon.
final class BusStreamDecoder {
    private let lock = NSLock()
    private let cancellation: CancellationToken
    private let eventHandler: (IpnNotify) -> Void
    private var pending = Data()
    private var lineBuffer = Data()
    private var errorBody = Data()
    private var status: Int?
    private var chunkedDecoder: HTTPChunkedDecoder?
    private var error: String?
    private var eventCount = 0
    private let maximumLine = 1_048_576
    private let maximumHeader = 32_768
    private var scannedLineBytes = 0

    init(cancellation: CancellationToken, eventHandler: @escaping (IpnNotify) -> Void) {
        self.cancellation = cancellation
        self.eventHandler = eventHandler
    }

    var hasHandshake: Bool {
        lock.lock()
        defer { lock.unlock() }
        return status != nil || error != nil
    }

    func consume(_ chunk: Data) {
        lock.lock()
        let events = parseLocked(chunk)
        let hasError = error != nil || (status != nil && status != 200)
        lock.unlock()
        if hasError { cancellation.cancel() }
        for event in events { eventHandler(event) }
    }

    private func parseLocked(_ chunk: Data) -> [IpnNotify] {
        if error != nil { return [] }
        if let status = status, status != 200 {
            errorBody.append(chunk.prefix(max(0, 2_048 - errorBody.count)))
            return []
        }
        if status == nil {
            pending.append(chunk)
            while status == nil {
                let delimiter = pending.range(of: Data("\r\n\r\n".utf8))
                    ?? pending.range(of: Data("\n\n".utf8))
                guard let end = delimiter else {
                    if pending.count > maximumHeader { error = "LocalAPI response headers are too large." }
                    return []
                }
                guard end.upperBound - pending.startIndex <= maximumHeader else {
                    error = "LocalAPI response headers are too large."
                    return []
                }
                let header = String(decoding: pending[pending.startIndex..<end.lowerBound], as: UTF8.self)
                pending.removeSubrange(pending.startIndex..<end.upperBound)
                do {
                    let parsed = try UnixHTTPClient.parseResponseHeaders(header, maxBodyBytes: nil)
                    if (100..<200).contains(parsed.statusCode) { continue }
                    status = parsed.statusCode
                    if parsed.isChunked {
                        chunkedDecoder = HTTPChunkedDecoder(maxBodyBytes: nil, maxChunkBytes: maximumLine * 2)
                    }
                } catch {
                    self.error = error.localizedDescription
                    return []
                }
            }
            if status != 200 {
                if var decoder = chunkedDecoder {
                    if let decoded = try? decoder.push(pending) {
                        errorBody.append(decoded.prefix(2_048))
                    } else {
                        errorBody.append(pending.prefix(2_048))
                    }
                    chunkedDecoder = decoder
                } else {
                    errorBody.append(pending.prefix(2_048))
                }
                pending.removeAll(keepingCapacity: false)
                return []
            }
            let initialBody = pending
            pending.removeAll(keepingCapacity: false)
            return appendBodyLocked(initialBody)
        }
        return appendBodyLocked(chunk)
    }

    private func appendBodyLocked(_ rawBody: Data) -> [IpnNotify] {
        if !rawBody.isEmpty {
            if var decoder = chunkedDecoder {
                do {
                    let decoded = try decoder.push(rawBody)
                    chunkedDecoder = decoder
                    lineBuffer.append(decoded)
                } catch {
                    self.error = error.localizedDescription
                    return []
                }
            } else {
                lineBuffer.append(rawBody)
            }
        }
        var events: [IpnNotify] = []
        // Search only newly arrived bytes. Avoid copying the entire unread tail
        // for every event in a batch or rescanning a fragmented large event.
        while let newline = lineBuffer.dropFirst(scannedLineBytes).firstIndex(of: 10) {
            if newline - lineBuffer.startIndex > maximumLine {
                error = "LocalAPI event exceeded the size limit."
                return events
            }
            let line = lineBuffer[lineBuffer.startIndex..<newline]
            lineBuffer.removeFirst(newline - lineBuffer.startIndex + 1)
            scannedLineBytes = 0
            if line.allSatisfy({ $0 == 13 || $0 == 32 || $0 == 9 }) { continue }
            do {
                events.append(try JSONDecoder().decode(IpnNotify.self, from: line))
                eventCount += 1
            } catch {
                self.error = "Failed to decode LocalAPI event JSON."
                return events
            }
        }
        if lineBuffer.isEmpty {
            lineBuffer = Data()
            scannedLineBytes = 0
        } else {
            scannedLineBytes = lineBuffer.count
        }
        if lineBuffer.count > maximumLine {
            error = "Incomplete LocalAPI event exceeded the size limit."
        }
        return events
    }

    func expireHandshake() {
        lock.lock()
        let needsCancellation = status == nil && error == nil
        if needsCancellation { error = "Timed out waiting for LocalAPI status stream." }
        lock.unlock()
        if needsCancellation { cancellation.cancel() }
    }

    func outcome() -> (status: Int?, error: String?, sawEvents: Bool) {
        lock.lock()
        defer { lock.unlock() }
        if let status = status, status != 200 {
            return (status, TailscaleClientError.httpStatus(status,
                TailscaleClient.httpErrorBody(String(decoding: errorBody, as: UTF8.self))).localizedDescription, false)
        }
        return (status, error, eventCount > 0)
    }
}

final class TailscaleBusWatcher {
    private let client: TailscaleClient
    private let requireRootPeer: Bool
    private let beforeConnection: (() throws -> Void)?
    private let lock = NSLock()
    private let queue = DispatchQueue(label: "local.trayscale.bus", qos: .utility)
    private var retry = DispatchSemaphore(value: 0)
    private var stopped = true
    private var hasWorker = false
    private var generation = 0
    private var token: CancellationToken?
    private var eventCallback: ((IpnNotify) -> Void)?
    private var errorCallback: ((String) -> Void)?

    init(client: TailscaleClient, executor: ProcessExecutor = .shared,
         requireRootPeer: Bool = false,
         beforeConnection: (() throws -> Void)? = nil) {
        _ = executor
        self.client = client
        self.requireRootPeer = requireRootPeer
        self.beforeConnection = beforeConnection
    }

    var onEvent: ((IpnNotify) -> Void)? {
        get { lock.lock(); defer { lock.unlock() }; return eventCallback }
        set { lock.lock(); eventCallback = newValue; lock.unlock() }
    }
    var onError: ((String) -> Void)? {
        get { lock.lock(); defer { lock.unlock() }; return errorCallback }
        set { lock.lock(); errorCallback = newValue; lock.unlock() }
    }

    func start() {
        lock.lock()
        guard stopped else { lock.unlock(); return }
        stopped = false
        generation += 1
        let launch = !hasWorker
        let signal = retry
        if launch { hasWorker = true }
        lock.unlock()
        if launch {
            queue.async { [weak self] in self?.runLoop() }
        } else {
            signal.signal()
        }
    }

    func reconnect() {
        lock.lock()
        guard !stopped else { lock.unlock(); return }
        generation += 1
        let current = token
        let signal = retry
        lock.unlock()
        current?.cancel()
        signal.signal()
    }

    func stop() {
        lock.lock()
        guard !stopped else { lock.unlock(); return }
        stopped = true
        generation += 1
        let current = token
        let signal = retry
        lock.unlock()
        current?.cancel()
        signal.signal()
    }

    private func callbacks(for expectedGeneration: Int) -> (((IpnNotify) -> Void)?, ((String) -> Void)?)? {
        lock.lock()
        defer { lock.unlock() }
        guard !stopped, generation == expectedGeneration else { return nil }
        return (eventCallback, errorCallback)
    }

    private func runLoop() {
        var backoff: TimeInterval = 1
        while true {
            lock.lock()
            if stopped {
                hasWorker = false
                token = nil
                lock.unlock()
                return
            }
            let currentGeneration = generation
            let currentToken = CancellationToken()
            token = currentToken
            // Give each connection its own wakeup. Draining a shared semaphore
            // here could lose a stop/reconnect arriving just after the unlock.
            let wake = DispatchSemaphore(value: 0)
            retry = wake
            lock.unlock()

            do { try beforeConnection?() }
            catch {
                guard let callbacks = callbacks(for: currentGeneration) else {
                    backoff = 1
                    continue
                }
                callbacks.1?(error.localizedDescription)
                _ = wake.wait(timeout: .now() + backoff)
                backoff = min(backoff * 2, 15)
                continue
            }

            let decoder = BusStreamDecoder(cancellation: currentToken) { [weak self] event in
                self?.callbacks(for: currentGeneration)?.0?(event)
            }
            // 2 = InitialState, 4 = InitialPrefs, 16 = NoPrivateKeys (retained
            // for older daemon versions; modern daemons redact automatically).
            var streamError: String?
            do {
                try UnixHTTPClient.stream(
                    socketPath: client.configuration.socketPath,
                    path: "/localapi/v0/watch-ipn-bus?mask=22",
                    handshakeTimeout: 8,
                    requireRootPeer: requireRootPeer,
                    cancellation: currentToken,
                    onChunk: { decoder.consume($0) },
                    handshakeComplete: { decoder.hasHandshake }
                )
            } catch TailscaleClientError.timedOut {
                decoder.expireHandshake()
            } catch TailscaleClientError.cancelled {
                // Cancelled explicitly or by decoder error.
            } catch {
                streamError = error.localizedDescription
            }
            guard let callbacks = callbacks(for: currentGeneration) else {
                backoff = 1
                continue
            }
            let outcome = decoder.outcome()
            let message = outcome.error ?? streamError ?? "Tailscale status stream closed. Reconnecting."
            callbacks.1?(message)
            if outcome.sawEvents { backoff = 1 }
            _ = wake.wait(timeout: .now() + backoff)
            backoff = min(backoff * 2, 15)
        }
    }
}

enum SleepTimerFormat {
    static let maximumMinutes = 7 * 24 * 60

    // Accepts minutes ("90") or hours and minutes ("1:30").
    static func minutes(from text: String) -> Int? {
        let parts = text.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: ":", omittingEmptySubsequences: false)
        guard (1...2).contains(parts.count),
              parts.allSatisfy({ (1...5).contains($0.count) && $0.utf8.allSatisfy { (48...57).contains($0) } }) else { return nil }
        let values = parts.compactMap { Int($0) }
        if values.count == 2 && values[1] > 59 { return nil }
        let total = values.count == 2 ? values[0] * 60 + values[1] : values[0]
        return (1...maximumMinutes).contains(total) ? total : nil
    }

    static func remaining(_ seconds: TimeInterval) -> String {
        let minutes = max(1, Int((seconds / 60).rounded(.up)))
        let hours = minutes / 60
        if hours == 0 { return "\(minutes)m left" }
        return minutes % 60 == 0 ? "\(hours)h left" : "\(hours)h \(minutes % 60)m left"
    }
}

enum SleepPreventionParser {
    static func parseSleepDisabled(from output: String) -> Bool? {
        for rawLine in output.split(whereSeparator: \.isNewline) {
            let tokens = rawLine.split(whereSeparator: \.isWhitespace)
            guard tokens.count >= 2, tokens[0].lowercased() == "sleepdisabled" else { continue }
            if tokens[1] == "1" { return true }
            if tokens[1] == "0" { return false }
        }
        return nil
    }

    static func isUserCanceled(_ text: String) -> Bool {
        let lower = text.lowercased()
        return lower.contains("user canceled") || lower.contains("user cancelled") || lower.contains("(-128)")
    }
}
