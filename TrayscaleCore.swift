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
        let binary = environment["TRAYSCALE_TAILSCALE_BINARY"]
            ?? environment["TT_TAILSCALE_BINARY"]
            ?? (bundle.object(forInfoDictionaryKey: "TSTailscaleBinary") as? String)
            ?? candidates.first(where: { FileManager.default.isExecutableFile(atPath: $0) })
            ?? "/opt/homebrew/bin/tailscale"
        let socket = environment["TRAYSCALE_TAILSCALE_SOCKET"]
            ?? environment["TT_TAILSCALE_SOCKET"]
            ?? (bundle.object(forInfoDictionaryKey: "TSSocketPath") as? String)
            ?? "/var/run/tailscaled.socket"

        guard binary.hasPrefix("/"), !binary.contains("\0"),
              FileManager.default.isExecutableFile(atPath: binary) else {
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

final class CancellationToken {
    private let lock = NSLock()
    private var cancelled = false
    private var callbacks: [UUID: () -> Void] = [:]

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

    fileprivate func register(_ callback: @escaping () -> Void) -> UUID {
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

final class ProcessExecutor {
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

// MARK: - Tailscale JSON models

struct PeerLocation: Decodable {
    let country: String?
    let city: String?
    enum CodingKeys: String, CodingKey { case country = "Country", city = "City" }
}

struct PeerInfo: Decodable {
    let hostName: String
    let dnsName: String?
    let tailscaleIPs: [String]?
    let userID: Int64?
    let online: Bool?
    let exitNode: Bool?
    let exitNodeOption: Bool?
    let location: PeerLocation?
    let taildropTarget: Int?

    enum CodingKeys: String, CodingKey {
        case hostName = "HostName", dnsName = "DNSName", tailscaleIPs = "TailscaleIPs"
        case userID = "UserID", online = "Online", exitNode = "ExitNode"
        case exitNodeOption = "ExitNodeOption", location = "Location", taildropTarget = "TaildropTarget"
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        hostName = try values.decodeIfPresent(String.self, forKey: .hostName) ?? "Unnamed Device"
        dnsName = try values.decodeIfPresent(String.self, forKey: .dnsName)
        tailscaleIPs = try values.decodeIfPresent([String].self, forKey: .tailscaleIPs)
        userID = try values.decodeIfPresent(Int64.self, forKey: .userID)
        online = try values.decodeIfPresent(Bool.self, forKey: .online)
        exitNode = try values.decodeIfPresent(Bool.self, forKey: .exitNode)
        exitNodeOption = try values.decodeIfPresent(Bool.self, forKey: .exitNodeOption)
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
    var primaryAddress: String { tailscaleIPs?.first ?? displayName }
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

struct TailscaleStatus: Decodable {
    let backendState: String
    let selfNode: PeerInfo?
    let peer: [String: PeerInfo]?
    let authURL: String?
    enum CodingKeys: String, CodingKey {
        case backendState = "BackendState", selfNode = "Self", peer = "Peer", authURL = "AuthURL"
    }
}

struct DaemonPreferences: Decodable {
    let wantRunning: Bool?
    let exitNodeAllowLANAccess: Bool?
    let exitNodeID: String?
    let exitNodeIP: String?
    let advertiseRoutes: [String]?
    enum CodingKeys: String, CodingKey {
        case wantRunning = "WantRunning", exitNodeAllowLANAccess = "ExitNodeAllowLANAccess"
        case exitNodeID = "ExitNodeID", exitNodeIP = "ExitNodeIP"
        case advertiseRoutes = "AdvertiseRoutes"
    }
    var advertisesExitNode: Bool {
        advertiseRoutes?.contains("0.0.0.0/0") == true || advertiseRoutes?.contains("::/0") == true
    }
    var hasExitNode: Bool {
        if let id = exitNodeID, !id.isEmpty { return true }
        guard let ip = exitNodeIP else { return false }
        return !ip.isEmpty && ip != "0.0.0.0" && ip != "::" && ip != "invalid IP"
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

final class TailscaleClient {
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

    func status() throws -> TailscaleStatus {
        let result = runCLI(["status", "--json"], timeout: 8)
        if result.cancelled { throw TailscaleClientError.cancelled }
        guard result.succeeded else { throw TailscaleClientError.commandFailed(result) }
        guard !result.outputTruncated else {
            throw TailscaleClientError.invalidResponse("Tailscale status response exceeded the output size limit.")
        }
        return try decode(TailscaleStatus.self, from: Data(result.stdout.utf8), label: "status")
    }

    func preferences() throws -> DaemonPreferences {
        let data = try request(path: "/localapi/v0/prefs", timeout: 8, cancellation: nil)
        return try decode(DaemonPreferences.self, from: data, label: "preferences")
    }

    func waitingFiles(waitSeconds: Int = 0, cancellation: CancellationToken? = nil) throws -> [WaitingFile] {
        let wait = max(0, min(waitSeconds, 60))
        let data = try request(path: "/localapi/v0/files/?waitsec=\(wait)",
                               timeout: TimeInterval(wait + 8), cancellation: cancellation)
        return try decode(Optional<[WaitingFile]>.self, from: data, label: "inbox") ?? []
    }

    fileprivate func curlArguments() -> [String] {
        // --disable MUST be first, so user curlrc cannot change routing, output,
        // authentication, or execution. Never route local requests via a proxy.
        ["--disable", "--noproxy", "*", "--silent", "--show-error", "--http1.1",
         "--unix-socket", configuration.socketPath, "--connect-timeout", "5"]
    }

    private func request(path: String, timeout: TimeInterval, cancellation: CancellationToken?) throws -> Data {
        let result = executor.run(executable: "/usr/bin/curl", arguments: curlArguments() + [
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
                    if pending.count > 32_768 { error = "LocalAPI response headers are too large." }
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
        while let newline = pending.firstIndex(of: 10) {
            let line = pending.subdata(in: pending.startIndex..<newline)
            pending.removeSubrange(pending.startIndex...newline)
            if line.count > maximumLine {
                error = "LocalAPI event exceeded the size limit."
                return events
            }
            if line.allSatisfy({ $0 == 13 || $0 == 32 || $0 == 9 }) { continue }
            do {
                events.append(try JSONDecoder().decode(IpnNotify.self, from: line))
                eventCount += 1
            } catch {
                self.error = "Failed to decode LocalAPI event JSON."
                return events
            }
        }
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
    private let retry = DispatchSemaphore(value: 0)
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
        if launch { hasWorker = true }
        lock.unlock()
        if launch { queue.async { [weak self] in self?.runLoop() } }
        retry.signal()
    }

    func reconnect() {
        lock.lock()
        guard !stopped else { lock.unlock(); return }
        generation += 1
        let current = token
        lock.unlock()
        current?.cancel()
        retry.signal()
    }

    func stop() {
        lock.lock()
        stopped = true
        generation += 1
        let current = token
        lock.unlock()
        current?.cancel()
        retry.signal()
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
            lock.unlock()

            do { try beforeConnection?() }
            catch {
                callbacks(for: currentGeneration)?.1?(error.localizedDescription)
                _ = retry.wait(timeout: .now() + backoff)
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
            _ = retry.wait(timeout: .now() + backoff)
            backoff = outcome.sawEvents ? 1 : min(backoff * 2, 15)
        }
    }
}
