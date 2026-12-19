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
    case commandFailed(CommandResult)
    case httpStatus(Int, String)
    case invalidResponse(String)

    var errorDescription: String? {
        switch self {
        case .configuration(let message), .invalidResponse(let message): return message
        case .cancelled: return "Operation cancelled."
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

    fileprivate func register(_ callback: @escaping @Sendable () -> Void) -> UUID {
        let identifier = UUID()
        lock.lock()
        let callNow = cancelled
        if !callNow { callbacks[identifier] = callback }
        lock.unlock()
        if callNow { callback() }
        return identifier
    }

    fileprivate func unregister(_ identifier: UUID) {
        lock.lock()
        callbacks.removeValue(forKey: identifier)
        lock.unlock()
    }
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
        let queue = DispatchQueue(label: "local.trayscale.pipe.\(UUID().uuidString)", qos: .utility)
        let reader = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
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
    static func isValidIP(_ value: String) -> Bool {
        guard !value.isEmpty, value.utf8.count <= 64, !value.utf8.contains(0),
              value.rangeOfCharacter(from: .whitespacesAndNewlines) == nil else { return false }
        var storage = [UInt8](repeating: 0, count: 16)
        let af = value.contains(":") ? AF_INET6 : AF_INET
        return value.withCString { src in
            storage.withUnsafeMutableBytes { inet_pton(af, src, $0.baseAddress!) == 1 }
        }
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
        // Exclude RFC3849 IPv6 documentation prefix (2001:db8::/32).
        if bytes[0] == 0x20 && bytes[1] == 0x01 && bytes[2] == 0x0d && bytes[3] == 0xb8 { return false }
        // Only global unicast (2000::/3) is treated as public IPv6.
        return (bytes[0] & 0xe0) == 0x20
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
        offersIPv4Default = exitNodeOption == true
            && (try? values.decode([String].self, forKey: .allowedIPs))?.contains("0.0.0.0/0") == true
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
        if let dns = magicDNSName, !dns.hasPrefix("-"), dns.utf8.allSatisfy({
            (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 45 || $0 == 46
        }) {
            return dns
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
        guard peer.primaryAddress == address, peerID == peer.id else { return false }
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
        guard backendState == "Running", let owner = selfNode?.userID, owner != 0 else { return false }
        return peer?.values.contains {
            $0.userID == owner && target.matches($0) && $0.sendUnavailableReason == nil
        } == true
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

struct DaemonPreferences: Decodable {
    let wantRunning: Bool?
    let corpDNS: Bool?
    let routeAll: Bool?
    let exitNodeAllowLANAccess: Bool?
    let exitNodeID: String?
    let exitNodeIP: String?
    let autoExitNode: String?
    let advertiseRoutes: [String]?
    enum CodingKeys: String, CodingKey {
        case wantRunning = "WantRunning", corpDNS = "CorpDNS", routeAll = "RouteAll"
        case exitNodeAllowLANAccess = "ExitNodeAllowLANAccess"
        case exitNodeID = "ExitNodeID", exitNodeIP = "ExitNodeIP", autoExitNode = "AutoExitNode"
        case advertiseRoutes = "AdvertiseRoutes"
    }
    var advertisesExitNode: Bool {
        advertiseRoutes?.contains("0.0.0.0/0") == true || advertiseRoutes?.contains("::/0") == true
    }
    var hasExitNode: Bool {
        if let id = exitNodeID, !id.isEmpty { return true }
        if let auto = autoExitNode, !auto.isEmpty { return true }
        guard let ip = exitNodeIP else { return false }
        return !ip.isEmpty && ip != "0.0.0.0" && ip != "::" && ip != "invalid IP"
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

    enum CodingKeys: String, CodingKey {
        case ip = "IP", nodeIP = "NodeIP", nodeName = "NodeName", err = "Err"
        case latencySeconds = "LatencySeconds", endpoint = "Endpoint"
        case peerRelay = "PeerRelay", derpRegionCode = "DERPRegionCode"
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
        guard value.contains(":") == ipv6, TailscaleNetworkHelpers.isValidIP(value),
              TailscaleNetworkHelpers.isPublicIP(value) else { return nil }
        return value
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

// MARK: - CLI and Unix-socket LocalAPI

final class TailscaleClient: Sendable {
    let configuration: RuntimeConfiguration
    private let executor: ProcessExecutor
    private let statusMarker = "\n__TRAYSCALE_HTTP_STATUS__:"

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
        let result = runCLI(["status", "--json"], timeout: 8, cancellation: cancellation)
        if result.cancelled { throw TailscaleClientError.cancelled }
        guard result.succeeded else { throw TailscaleClientError.commandFailed(result) }
        guard !result.outputTruncated else {
            throw TailscaleClientError.invalidResponse("Tailscale status response exceeded the output size limit.")
        }
        return try decode(TailscaleStatus.self, from: Data(result.stdout.utf8), label: "status")
    }

    func preferences(cancellation: CancellationToken? = nil) throws -> DaemonPreferences {
        let data = try request(path: "/localapi/v0/prefs", timeout: 8, cancellation: cancellation)
        return try decode(DaemonPreferences.self, from: data, label: "preferences")
    }

    func waitingFiles(waitSeconds: Int = 0, cancellation: CancellationToken? = nil) throws -> [WaitingFile] {
        let wait = max(0, min(waitSeconds, 60))
        // Give tailscaled generous headroom past waitsec (especially across brief
        // macOS wake/rebind stalls) so curl does not prematurely hit exit code 28.
        let headroom = wait > 0 ? 15 : 8
        let data = try request(path: "/localapi/v0/files/?waitsec=\(wait)",
                               timeout: TimeInterval(wait + headroom), cancellation: cancellation)
        return try decode(Optional<[WaitingFile]>.self, from: data, label: "inbox") ?? []
    }

    func ping(ip: String, timeout: TimeInterval = 8, cancellation: CancellationToken? = nil) throws -> PingResult {
        guard TailscaleNetworkHelpers.isValidIP(ip) else {
            throw TailscaleClientError.invalidResponse("Invalid Tailscale peer IP address for ping.")
        }
        let encoded = ip.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? ip
        let data = try request(path: "/localapi/v0/ping?ip=\(encoded)&type=disco",
                               method: "POST", timeout: timeout, cancellation: cancellation)
        return try decode(PingResult.self, from: data, label: "ping")
    }

    func profiles() throws -> [TailscaleProfile] {
        let data = try request(path: "/localapi/v0/profiles/", timeout: 5, cancellation: nil)
        return try decode(Optional<[TailscaleProfile]>.self, from: data, label: "profiles") ?? []
    }

    func currentProfile() throws -> TailscaleProfile? {
        let data = try request(path: "/localapi/v0/profiles/current", timeout: 5, cancellation: nil)
        return try decode(Optional<TailscaleProfile>.self, from: data, label: "current profile")
    }

    // Explicitly on-demand only; never invoked automatically in the background.
    func checkEgressIP(cancellation: CancellationToken? = nil) -> EgressCheckResult {
        func probe(flag: String, url: String) -> (String?, String?) {
            let result = executor.run(executable: "/usr/bin/curl", arguments: [
                "--disable", "--silent", "--show-error", "--fail", "--max-time", "6", flag, url
            ], timeout: 8, cancellation: cancellation)
            if result.cancelled { return (nil, "Cancelled") }
            guard result.succeeded else { return (nil, result.failureMessage) }
            guard !result.outputTruncated,
                  let ip = EgressCheckResult.publicAddress(result.stdout, ipv6: flag == "-6") else {
                return (nil, "No valid public IP in response")
            }
            return (ip, nil)
        }
        let (v4, v4Err) = probe(flag: "-4", url: "https://api.ipify.org")
        let (v6, v6Err) = probe(flag: "-6", url: "https://api64.ipify.org")
        return EgressCheckResult(ipv4: v4, ipv6: v6, ipv4Error: v4Err, ipv6Error: v6Err)
    }

    fileprivate func curlArguments() -> [String] {
        // --disable MUST be first, so user curlrc cannot change routing, output,
        // authentication, or execution. Never route local requests via a proxy.
        ["--disable", "--noproxy", "*", "--silent", "--show-error", "--http1.1",
         "--unix-socket", configuration.socketPath, "--connect-timeout", "5"]
    }

    private func request(path: String, method: String = "GET", timeout: TimeInterval,
                         cancellation: CancellationToken?) throws -> Data {
        var extra: [String] = []
        if method != "GET" { extra += ["-X", method] }
        let result = executor.run(executable: "/usr/bin/curl", arguments: curlArguments() + extra + [
            "--max-time", String(timeout), "--write-out", statusMarker + "%{http_code}\n",
            "http://local-tailscaled.sock" + path
        ], timeout: timeout + 2, cancellation: cancellation)
        if result.cancelled { throw TailscaleClientError.cancelled }
        guard result.succeeded else { throw TailscaleClientError.commandFailed(result) }
        guard !result.outputTruncated else {
            throw TailscaleClientError.invalidResponse("Tailscale LocalAPI response exceeded the output size limit.")
        }
        guard let marker = result.stdout.range(of: statusMarker, options: .backwards),
              let status = Int(result.stdout[marker.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)) else {
            throw TailscaleClientError.invalidResponse("Failed to determine HTTP status from Tailscale LocalAPI.")
        }
        let body = String(result.stdout[..<marker.lowerBound])
        guard status == 200 else {
            throw TailscaleClientError.httpStatus(status, Self.httpErrorBody(body))
        }
        return Data(body.utf8)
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

// MARK: - Bounded NDJSON bus streaming through curl

// Internal so the stream boundary can be exercised without a real daemon.
final class BusStreamDecoder {
    private let lock = NSLock()
    private let cancellation: CancellationToken
    private let eventHandler: (IpnNotify) -> Void
    private var pending = Data()
    private var errorBody = Data()
    private var status: Int?
    private var error: String?
    private var eventCount = 0
    private let maximumLine = 1_048_576
    private let maximumHeader = 32_768
    private var scannedLineBytes = 0

    init(cancellation: CancellationToken, eventHandler: @escaping (IpnNotify) -> Void) {
        self.cancellation = cancellation
        self.eventHandler = eventHandler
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
        pending.append(chunk)
        if status == nil {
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
                let header = String(decoding: pending[..<end.lowerBound], as: UTF8.self)
                pending.removeSubrange(pending.startIndex..<end.upperBound)
                let firstLine = header.components(separatedBy: .newlines).first ?? ""
                let words = firstLine.split(separator: " ")
                guard words.count >= 2, words[0].hasPrefix("HTTP/"), let code = Int(words[1]) else {
                    error = "Failed to parse LocalAPI response headers."
                    return []
                }
                if (100..<200).contains(code) { continue }
                status = code
            }
            if status != 200 {
                errorBody.append(pending.prefix(2_048))
                pending.removeAll(keepingCapacity: false)
                return []
            }
        }
        var events: [IpnNotify] = []
        // Search only newly arrived bytes. Avoid copying the entire unread tail
        // for every event in a batch or rescanning a fragmented large event.
        while let newline = pending.dropFirst(scannedLineBytes).firstIndex(of: 10) {
            if newline - pending.startIndex > maximumLine {
                error = "LocalAPI event exceeded the size limit."
                return events
            }
            let line = pending[..<newline]
            pending.removeFirst(newline - pending.startIndex + 1)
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
        scannedLineBytes = pending.count
        if pending.count > maximumLine {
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
    private let executor: ProcessExecutor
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
         beforeConnection: (() throws -> Void)? = nil) {
        self.client = client
        self.executor = executor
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
            let handshake = DispatchWorkItem { decoder.expireHandshake() }
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 8, execute: handshake)
            // 2 = InitialState, 4 = InitialPrefs, 16 = NoPrivateKeys (retained
            // for older daemon versions; modern daemons redact automatically).
            let arguments = client.curlArguments() + [
                "--include", "--no-buffer",
                "http://local-tailscaled.sock/localapi/v0/watch-ipn-bus?mask=22"
            ]
            let result = executor.run(executable: "/usr/bin/curl", arguments: arguments,
                                                     timeout: nil, cancellation: currentToken,
                                                     stdoutChunk: { decoder.consume($0) })
            handshake.cancel()
            guard let callbacks = callbacks(for: currentGeneration) else {
                backoff = 1
                continue
            }
            let outcome = decoder.outcome()
            let message = outcome.error ?? (result.succeeded
                ? "Tailscale status stream closed. Reconnecting."
                : result.failureMessage)
            callbacks.1?(message)
            if outcome.sawEvents { backoff = 1 }
            _ = wake.wait(timeout: .now() + backoff)
            backoff = min(backoff * 2, 15)
        }
    }
}
