import Foundation
import Dispatch
import Darwin
import SystemConfiguration

// Root-only adapter for RoutePolicy. It never executes the Homebrew CLI, never
// patches tailscaled, and accepts no executable/path/route data over IPC.
private enum HelperFailure: Error, LocalizedError {
    case invalid(String)
    var errorDescription: String? {
        switch self { case .invalid(let message): return message }
    }
}

private enum HelperLog {
    // Keep diagnostics on one line, including output from route(8). Never pass
    // LocalAPI response bodies or preferences to this logger.
    static func singleLine(_ message: String, limit: Int = 640) -> String {
        let unsafe = CharacterSet.controlCharacters.union(.newlines)
        var line = ""
        for scalar in message.unicodeScalars.prefix(limit) {
            line.unicodeScalars.append(unsafe.contains(scalar) ? " " : scalar)
        }
        return line
    }

    static func write(_ message: String) {
        let line = "\(Date().ISO8601Format()) \(singleLine(message))\n"
        FileHandle.standardError.write(Data(line.utf8))
    }
}

private struct HelperConfiguration: Codable {
    let version: Int
    let allowedUID: UInt32
    let tailscaleSocket: String

    func validate() throws {
        guard version == 1, allowedUID > 0, allowedUID < UInt32.max,
              tailscaleSocket.hasPrefix("/"), !tailscaleSocket.contains("\0"),
              tailscaleSocket.utf8.count < 104 else {
            throw HelperFailure.invalid("Invalid helper configuration.")
        }
    }
}

private struct HelperJournal: Codable {
    var version: Int = 1
    var enabled: Bool = false
    var ownedRoutes: [RouteSpec] = []
    var pendingAction: RouteAction?
    var wasManaging: Bool = false

    mutating func finishRecoveryIfSettled(deselected: Bool, expired: Bool,
                                          paths: [PhysicalPath], observed: [ObservedRoute]) {
        guard wasManaging, ownedRoutes.isEmpty, !enabled || deselected else { return }
        if expired || paths.allSatisfy({ path in observed.contains { $0.spec == path.defaultRoute(scoped: false) } }) {
            wasManaging = false
        }
    }
}

private enum SecureFiles {
    static func info(_ path: String) throws -> stat {
        var value = stat()
        guard lstat(path, &value) == 0 else {
            throw HelperFailure.invalid("Required helper file is unavailable.")
        }
        return value
    }

    static func trustedParents(of path: String) throws {
        guard path.hasPrefix("/"), !path.contains("\0"), let slash = path.lastIndex(of: "/") else {
            throw HelperFailure.invalid("Helper paths must be absolute.")
        }
        // Validate lexical ancestry before following a symlink. Resolving the
        // whole path first would trust /Users/user/link -> /var/run even though
        // that user can replace link. Root-controlled /var -> /private/var is OK.
        var linksRemaining = 32
        _ = try trustedDirectory(String(path[..<slash]), linksRemaining: &linksRemaining)
    }

    private static func trustedDirectory(_ path: String, linksRemaining: inout Int) throws -> String {
        var cursor = "/"
        let root = try info(cursor)
        guard root.st_uid == 0, root.st_mode & S_IFMT == S_IFDIR, root.st_mode & 0o022 == 0 else {
            throw HelperFailure.invalid("Unsafe root directory.")
        }
        for component in path.split(separator: "/") {
            if component == "." { continue }
            if component == ".." {
                cursor = URL(fileURLWithPath: cursor).deletingLastPathComponent().path
                continue
            }
            let next = cursor == "/" ? "/" + String(component) : cursor + "/" + String(component)
            let st = try info(next)
            guard st.st_uid == 0 else {
                throw HelperFailure.invalid("Helper paths must have root-owned parent directories.")
            }
            if st.st_mode & S_IFMT == S_IFLNK {
                guard linksRemaining > 0 else { throw HelperFailure.invalid("Too many helper path symlinks.") }
                linksRemaining -= 1
                var bytes = [UInt8](repeating: 0, count: Int(PATH_MAX))
                let count = bytes.withUnsafeMutableBytes { readlink(next, $0.baseAddress!.assumingMemoryBound(to: CChar.self), $0.count) }
                guard count > 0, count < bytes.count else { throw HelperFailure.invalid("Cannot resolve a trusted helper path.") }
                let target = String(decoding: bytes.prefix(count), as: UTF8.self)
                let absolute = target.hasPrefix("/") ? target : cursor + "/" + target
                cursor = try trustedDirectory(absolute, linksRemaining: &linksRemaining)
            } else {
                guard st.st_mode & S_IFMT == S_IFDIR, st.st_mode & 0o022 == 0 else {
                    throw HelperFailure.invalid("Helper paths must have non-writable parent directories.")
                }
                cursor = next
            }
        }
        return cursor
    }

    static func prepareSocketDirectory(_ path: String, owner: uid_t = 0) throws {
        if mkdir(path, 0o755) != 0 && errno != EEXIST { throw HelperFailure.invalid("Cannot create helper socket directory.") }
        let st = try info(path)
        guard st.st_uid == owner, st.st_mode & S_IFMT == S_IFDIR, st.st_mode & 0o022 == 0 else {
            throw HelperFailure.invalid("Unsafe helper socket directory.")
        }
        // The process umask is deliberately 077 for state files, so mkdir's
        // requested 0755 alone would leave the GUI unable to reach the socket.
        guard chmod(path, 0o755) == 0 else { throw HelperFailure.invalid("Cannot make the helper socket reachable.") }
    }

    static func read<T: Decodable>(_ type: T.Type, at path: String) throws -> T {
        try trustedParents(of: path)
        let st = try info(path)
        guard st.st_uid == 0, st.st_mode & S_IFMT == S_IFREG,
              st.st_mode & 0o077 == 0, st.st_nlink == 1, st.st_size <= 256 * 1024 else {
            throw HelperFailure.invalid("Helper configuration/journal must be a private root-owned regular file.")
        }
        return try JSONDecoder().decode(type, from: Data(contentsOf: URL(fileURLWithPath: path)))
    }

    static func save(_ journal: HelperJournal) throws {
        let path = RouteHelperLocation.statePath
        try trustedParents(of: path)
        if FileManager.default.fileExists(atPath: path) {
            let st = try info(path)
            guard st.st_uid == 0, st.st_mode & S_IFMT == S_IFREG, st.st_nlink == 1 else {
                throw HelperFailure.invalid("Refusing to replace an unsafe route journal.")
            }
        }
        let data = try JSONEncoder().encode(journal)
        // main() sets umask(077); the containing directory is root-only.
        try data.write(to: URL(fileURLWithPath: path), options: .atomic)
        guard chmod(path, 0o600) == 0 else { throw HelperFailure.invalid("Unable to protect the route journal.") }
    }

    static func validateDaemonSocket(_ path: String) throws {
        try trustedParents(of: path)
        let st = try info(path)
        guard st.st_uid == 0, st.st_mode & S_IFMT == S_IFSOCK else {
            throw HelperFailure.invalid("tailscaled must expose a root-owned Unix socket in a trusted directory.")
        }
    }
}

private final class HelperInstanceLock {
    private var descriptor: Int32 = -1

    init() throws {
        let path = URL(fileURLWithPath: RouteHelperLocation.statePath).deletingLastPathComponent().appendingPathComponent("service.lock").path
        try SecureFiles.trustedParents(of: path)
        let fd = open(path, O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw HelperFailure.invalid("Cannot open the helper service lock.") }
        var st = stat()
        guard fstat(fd, &st) == 0, st.st_uid == 0, st.st_mode & S_IFMT == S_IFREG,
              st.st_mode & 0o077 == 0, st.st_nlink == 1 else {
            Darwin.close(fd); throw HelperFailure.invalid("Unsafe helper service lock.")
        }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            Darwin.close(fd); throw HelperFailure.invalid("Another routing helper is running; stop its service before cleanup.")
        }
        descriptor = fd
    }

    func release() { if descriptor >= 0 { Darwin.close(descriptor); descriptor = -1 } }
    deinit { release() }
}

private enum IPAddress {
    static func normalize(_ raw: String, family: RouteFamily) -> String? {
        let bare = raw.split(separator: "%", maxSplits: 1).first.map(String.init) ?? raw
        var storage = [UInt8](repeating: 0, count: 16)
        let af = family == .ipv4 ? AF_INET : AF_INET6
        let parsed = bare.withCString { source in
            storage.withUnsafeMutableBytes { inet_pton(af, source, $0.baseAddress!) }
        }
        guard parsed == 1 else { return nil }
        var output = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
        let result = storage.withUnsafeBytes { inet_ntop(af, $0.baseAddress!, &output, socklen_t(output.count)) }
        guard result != nil else { return nil }
        return String(cString: output)
    }

    static func interfaceName(_ name: String) -> Bool {
        name.utf8.count > 0 && name.utf8.count < Int(IFNAMSIZ) &&
        name.utf8.allSatisfy { (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || [45,46,95].contains($0) }
    }

    static func isLinkLocalIPv6(_ normalized: String) -> Bool {
        guard let first = UInt16(normalized.prefix(while: { $0 != ":" }), radix: 16) else { return false }
        return (0xfe80...0xfebf).contains(first)
    }

    static func gatewayArgument(_ gateway: String, family: RouteFamily, interface: String) -> String {
        family == .ipv6 && isLinkLocalIPv6(gateway) ? gateway + "%" + interface : gateway
    }
}

private struct InterfaceAddress {
    let name: String
    let family: RouteFamily
    let address: String
    let up: Bool
}

private func interfaceAddresses() throws -> [InterfaceAddress] {
    var first: UnsafeMutablePointer<ifaddrs>?
    guard getifaddrs(&first) == 0 else { throw HelperFailure.invalid("Unable to enumerate network interfaces.") }
    defer { freeifaddrs(first) }
    var result: [InterfaceAddress] = []
    var current = first
    while let item = current {
        defer { current = item.pointee.ifa_next }
        guard let address = item.pointee.ifa_addr else { continue }
        let family: RouteFamily
        switch Int32(address.pointee.sa_family) {
        case AF_INET: family = .ipv4
        case AF_INET6: family = .ipv6
        default: continue
        }
        let name = String(cString: item.pointee.ifa_name)
        guard IPAddress.interfaceName(name) else { continue }
        var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
        guard getnameinfo(address, socklen_t(address.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0,
              let normalized = IPAddress.normalize(String(cString: host), family: family) else { continue }
        let up = item.pointee.ifa_flags & UInt32(IFF_UP) != 0 && item.pointee.ifa_flags & UInt32(IFF_RUNNING) != 0
        result.append(InterfaceAddress(name: name, family: family, address: normalized, up: up))
    }
    return result
}

private enum PhysicalNetwork {
    static func hasUsableAddress(on name: String, family: RouteFamily, interfaces: [InterfaceAddress]) -> Bool {
        interfaces.contains {
            $0.name == name && $0.family == family && $0.up &&
                (family == .ipv4 || !IPAddress.isLinkLocalIPv6($0.address))
        }
    }

    static func paths(interfaces: [InterfaceAddress]) throws -> [PhysicalPath] {
        guard let store = SCDynamicStoreCreate(nil, "local.trayscale.routing.snapshot" as CFString, nil, nil) else {
            throw HelperFailure.invalid("Unable to read current network configuration.")
        }
        var result: [PhysicalPath] = []
        for family in RouteFamily.allCases {
            let entity = family == .ipv4 ? "IPv4" : "IPv6"
            guard let global = SCDynamicStoreCopyValue(store, "State:/Network/Global/\(entity)" as CFString) as? [String: Any],
                  let name = global["PrimaryInterface"] as? String,
                  IPAddress.interfaceName(name), !name.hasPrefix("utun"), name != "lo0",
                  hasUsableAddress(on: name, family: family, interfaces: interfaces) else { continue }
            var router = global["Router"] as? String
            if router == nil, let service = global["PrimaryService"] as? String,
               service.utf8.allSatisfy({ (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 45 }),
               let values = SCDynamicStoreCopyValue(store, "State:/Network/Service/\(service)/\(entity)" as CFString) as? [String: Any] {
                router = values["Router"] as? String
            }
            guard let raw = router, let gateway = IPAddress.normalize(raw, family: family),
                  gateway != "0.0.0.0", gateway != "::" else { continue }
            result.append(PhysicalPath(family: family, gateway: gateway, interface: name))
        }
        return result
    }
}

private struct HelperDaemonStatus: Decodable {
    struct Node: Decodable { let TailscaleIPs: [String]? }
    struct PeerStatus: Decodable {
        let AllowedIPs: [String]?
        let ExitNode: Bool?
    }
    let Peer: [String: PeerStatus]?
    let BackendState: String
    let TUN: Bool?
    let Version: String?
    let selfNode: Node?
    let TailscaleIPs: [String]?

    private enum CodingKeys: String, CodingKey {
        case BackendState, TUN, Version, TailscaleIPs, Peer
        case selfNode = "Self"
    }
    var addresses: [String] { selfNode?.TailscaleIPs ?? TailscaleIPs ?? [] }
    var exitNodeAllowsIPv6: Bool {
        guard let peers = Peer else { return true }
        return !peers.values.contains { $0.ExitNode == true && $0.AllowedIPs?.contains("::/0") == false }
    }
}

private struct DaemonObservation {
    let running: Bool
    let selected: Bool
    let status: HelperDaemonStatus
    let prefs: DaemonPreferences

    func tunnel(in interfaces: [InterfaceAddress]) -> String? {
        guard status.TUN != false else { return nil }
        let ownIPs = Set(status.addresses.compactMap { value -> String? in
            IPAddress.normalize(value, family: value.contains(":") ? .ipv6 : .ipv4)
        })
        let names = Set(interfaces.filter { $0.up && $0.name.hasPrefix("utun") && ownIPs.contains($0.address) }.map(\.name))
        return names.count == 1 ? names.first : nil
    }
}

private struct ObservedRoute {
    let spec: RouteSpec
    let helperMarker: Bool
}

private enum RouteTableParser {
    static func parse(_ text: String, family: RouteFamily) throws -> [ObservedRoute] {
        var interfaceColumn: Int?
        var sawHeader = false
        var result: [ObservedRoute] = []
        for line in text.split(whereSeparator: \.isNewline) {
            let fields = line.split(whereSeparator: \.isWhitespace).map(String.init)
            if fields.first == "Destination", fields.count >= 4 {
                interfaceColumn = fields.firstIndex(of: "Netif")
                sawHeader = interfaceColumn != nil
                continue
            }
            guard let column = interfaceColumn, fields.count > column, fields.count >= 3 else { continue }
            let flags = fields[2]
            let name = fields[column]
            guard IPAddress.interfaceName(name) else { continue }
            let candidate = RouteSpec(family: family, prefix: fields[0], gateway: nil, interface: name, scoped: flags.contains("I"))
            // We never mutate or take ownership of ordinary LAN, host or subnet routes.
            guard candidate.isDefault || family.splitPrefixes.contains(candidate.prefix) else { continue }
            let gateway: String?
            if flags.contains("G") && !fields[1].hasPrefix("link#") {
                guard let normalized = IPAddress.normalize(fields[1], family: family) else {
                    throw HelperFailure.invalid("Unrecognized gateway in the routing table; refusing route changes.")
                }
                gateway = normalized
            } else { gateway = nil }
            result.append(ObservedRoute(spec: RouteSpec(family: family, prefix: candidate.prefix,
                gateway: gateway, interface: name, scoped: flags.contains("I")), helperMarker: flags.contains("2")))
        }
        guard sawHeader else { throw HelperFailure.invalid("Unrecognized routing table format; refusing route changes.") }
        return result
    }
}

private final class MacRoutingAdapter {
    let configuration: HelperConfiguration
    let executor = ProcessExecutor(environment: ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "LANG": "C", "LC_ALL": "C"])

    init(configuration: HelperConfiguration) { self.configuration = configuration }

    private func command(_ path: String, _ args: [String], timeout: TimeInterval = 2) throws -> CommandResult {
        let result = executor.run(executable: path, arguments: args, timeout: timeout)
        guard result.succeeded, !result.outputTruncated else {
            throw HelperFailure.invalid("A bounded system query failed; existing routes were not assumed to be valid.")
        }
        return result
    }

    private func readAPI<T: Decodable>(_ path: String, as type: T.Type) throws -> T {
        try SecureFiles.validateDaemonSocket(configuration.tailscaleSocket)
        let result = try command("/usr/bin/curl", ["--disable", "--noproxy", "*", "--silent", "--show-error", "--fail",
            "--http1.1", "--unix-socket", configuration.tailscaleSocket, "--connect-timeout", "1", "--max-time", "1.5",
            "http://local-tailscaled.sock" + path])
        do { return try JSONDecoder().decode(type, from: Data(result.stdout.utf8)) }
        catch { throw HelperFailure.invalid("The daemon response is not supported; managed routes will be withdrawn.") }
    }

    func daemon() throws -> DaemonObservation {
        let status = try readAPI("/localapi/v0/status", as: HelperDaemonStatus.self)
        let prefs = try readAPI("/localapi/v0/prefs", as: DaemonPreferences.self)
        guard prefs.wantRunning != nil else {
            throw HelperFailure.invalid("The daemon preferences schema is not supported; managed routes will be withdrawn.")
        }
        return DaemonObservation(running: status.BackendState == "Running" && prefs.wantRunning != false,
                                 selected: prefs.hasExitNode, status: status, prefs: prefs)
    }

    func routes() throws -> [ObservedRoute] {
        var result: [ObservedRoute] = []
        for family in RouteFamily.allCases {
            let table = try command("/usr/sbin/netstat", ["-rn", "-f", family == .ipv4 ? "inet" : "inet6"])
            result += try RouteTableParser.parse(table.stdout, family: family)
        }
        return result
    }

    func apply(_ action: RouteAction, observed: [ObservedRoute]) throws -> RouteActionOutcome {
        let route = action.route
        guard IPAddress.interfaceName(route.interface),
              (route.mayBeManaged || (!action.managedOwnership && route.isDefault && !route.scoped && route.gateway != nil)),
              route.gateway.map({ IPAddress.normalize($0, family: route.family) == $0 }) ?? true else {
            throw HelperFailure.invalid("Refusing an out-of-scope route operation.")
        }
        if action.kind == .delete {
            // Marker plus durable journal plus exact live tuple are all required.
            guard action.managedOwnership, observed.contains(where: { $0.spec == route && $0.helperMarker }) else { return .notFound }
        } else if observed.contains(where: { $0.spec == route }) { return .alreadyPresent }

        var args = ["-n", action.kind == .add ? "add" : "delete",
                    route.family == .ipv4 ? "-inet" : "-inet6", route.prefix]
        if let gateway = route.gateway {
            args.append(IPAddress.gatewayArgument(gateway, family: route.family, interface: route.interface))
            // Specify both the observed gateway and physical interface. Never
            // issue a bare `route delete default` or flush a routing table.
            if route.scoped { args += ["-ifscope", route.interface] }
            else { args += ["-ifp", route.interface] }
        } else {
            guard route.interface.hasPrefix("utun"), route.isSplit else {
                throw HelperFailure.invalid("Interface route is not a managed split route.")
            }
            args += ["-iface", route.interface]
        }
        if action.kind == .add && action.managedOwnership { args.append("-proto2") }
        let result = executor.run(executable: "/sbin/route", arguments: args, timeout: 1.5)
        guard result.succeeded else {
            let detail = result.stderr.isEmpty ? result.stdout : result.stderr
            HelperLog.write("route \(action.kind.rawValue) \(route.family.rawValue) \(route.prefix) on \(route.interface) failed"
                + " (exit=\(result.exitCode), timeout=\(result.timedOut), cancelled=\(result.cancelled)): \(detail)")
            return .failed
        }
        return action.kind == .add ? .added : .deleted
    }
}

private final class RouteController {
    private let queue = DispatchQueue(label: "local.trayscale.routing.controller", qos: .utility)
    private let lock = NSLock()
    private let adapter: MacRoutingAdapter
    private var journal: HelperJournal
    private var publicStatus = RouteHelperStatus(helperVersion: "2.4.0")
    private var desiredEnabled: Bool
    private var selectedExit = false
    private var stopping = false
    private var generation: UInt64 = 0
    private var scheduled = false
    private var recoveryUntil: TimeInterval = 0
    private var failureBackoff: TimeInterval = 1
    private var lastDaemonError: String?

    init(adapter: MacRoutingAdapter) throws {
        self.adapter = adapter
        if FileManager.default.fileExists(atPath: RouteHelperLocation.statePath) {
            journal = try SecureFiles.read(HelperJournal.self, at: RouteHelperLocation.statePath)
            guard journal.version == 1, journal.ownedRoutes.count <= 16 else {
                throw HelperFailure.invalid("Unrecognized route journal; refusing automatic changes.")
            }
        } else { journal = HelperJournal() }
        desiredEnabled = journal.enabled
        publicStatus.enabled = journal.enabled
        if journal.wasManaging || !journal.ownedRoutes.isEmpty { recoveryUntil = ProcessInfo.processInfo.systemUptime + 15 }
    }

    func snapshot() -> RouteHelperStatus { lock.lock(); defer { lock.unlock() }; return publicStatus }

    func request(_ action: RouteHelperAction) -> RouteHelperResponse {
        lock.lock()
        if stopping { lock.unlock(); return RouteHelperResponse(ok: false, error: "Helper is stopping.") }
        if action == .disable && selectedExit {
            lock.unlock()
            return RouteHelperResponse(ok: false, status: snapshot(), error: "Clear the selected Exit Node before disabling managed routing.")
        }
        if action == .enable || action == .disable {
            desiredEnabled = action == .enable
            publicStatus.enabled = desiredEnabled
            setPhase(desiredEnabled ? "preparing" : "restoring",
                     message: desiredEnabled ? "Checking the current network before managing routes." : "Restoring ordinary routing.")
            generation &+= 1
        }
        let response = publicStatus
        lock.unlock()
        if action != .status { schedule() }
        return RouteHelperResponse(ok: true, status: response)
    }

    func schedule(after delay: TimeInterval = 0.15) {
        lock.lock()
        guard !stopping, !scheduled else { lock.unlock(); return }
        scheduled = true
        lock.unlock()
        queue.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self else { return }
            self.lock.lock(); self.scheduled = false; let stop = self.stopping; self.lock.unlock()
            if !stop { _ = self.tick(cleanupOnly: false, budget: 4) }
        }
    }

    private func enabledState() -> (Bool, UInt64) {
        lock.lock(); defer { lock.unlock() }; return (desiredEnabled, generation)
    }

    // Call with lock held so concurrent requests and observations log transitions in order.
    private func setPhase(_ phase: String, message: String) {
        guard phase != publicStatus.phase || message != publicStatus.message else { return }
        publicStatus.phase = phase
        publicStatus.message = message
        HelperLog.write("Status \(phase): \(message)")
    }

    private func publish(phase: String, message: String, daemon: DaemonObservation?, tunnel: String?, paths: [PhysicalPath], families: [RouteFamily]) {
        lock.lock()
        publicStatus.enabled = desiredEnabled
        setPhase(phase, message: message)
        publicStatus.daemonVersion = daemon?.status.Version
        publicStatus.tunnelInterface = tunnel
        publicStatus.physicalInterface = paths.first(where: { $0.family == .ipv4 })?.interface
        publicStatus.ipv4Active = families.contains(.ipv4)
        publicStatus.ipv6Active = families.contains(.ipv6)
        publicStatus.updatedAt = Date().timeIntervalSince1970
        selectedExit = daemon?.running == true && daemon?.selected == true
        lock.unlock()
    }

    @discardableResult
    private func tick(cleanupOnly: Bool, budget: TimeInterval) -> Bool {
        let started = ProcessInfo.processInfo.systemUptime
        let state = enabledState()
        journal.enabled = state.0
        var daemon: DaemonObservation?
        var daemonError: String?
        if !cleanupOnly {
            do { daemon = try adapter.daemon() }
            catch { daemonError = error.localizedDescription }
            if let daemonError, daemonError != lastDaemonError {
                HelperLog.write("Daemon observation failed: \(daemonError)")
            }
            lastDaemonError = daemonError
        }
        if daemon?.selected == true && daemon?.running == true && state.0 {
            recoveryUntil = ProcessInfo.processInfo.systemUptime + 15
            journal.wasManaging = true
        }
        do {
            var mutations = 0
            while mutations < 12 {
                if !cleanupOnly && enabledState().1 != state.1 { schedule(); return false }
                let interfaces = try interfaceAddresses()
                let paths = try PhysicalNetwork.paths(interfaces: interfaces)
                let tunnel = daemon?.tunnel(in: interfaces)
                let observed = try adapter.routes()
                // A normal upstream update may replace our routes. Losing our
                // protocol marker relinquishes ownership even if the tuple matches.
                let recovery = RouteJournalPolicy.recover(ownedRoutes: journal.ownedRoutes,
                    pendingAction: journal.pendingAction,
                    observations: observed.map { RouteObservation(route: $0.spec, helperMarker: $0.helperMarker) })
                journal.ownedRoutes = recovery.ownedRoutes
                journal.pendingAction = recovery.pendingAction
                let inRecoveryWindow = ProcessInfo.processInfo.systemUptime < recoveryUntil
                // Keep watching for a delayed default removal until the in-memory
                // window expires, even after the durable restart flag is cleared.
                let shouldRepair = inRecoveryWindow || (cleanupOnly && journal.wasManaging)
                let input = RoutePolicyInput(enabled: state.0 && !cleanupOnly,
                    daemonRunning: daemon?.running == true, exitNodeSelected: daemon?.selected == true,
                    tailscaleInterface: tunnel, physicalPaths: paths,
                    existingRoutes: observed.map(\.spec), ownedRoutes: journal.ownedRoutes,
                    repairPhysicalDefault: shouldRepair, exitNodeAllowsIPv6: daemon?.status.exitNodeAllowsIPv6 ?? true)
                let plan = RoutePolicy.plan(input: input)
                journal.ownedRoutes = plan.retainedOwnership
                if plan.actions.isEmpty {
                    if cleanupOnly { journal.wasManaging = !journal.ownedRoutes.isEmpty }
                    else {
                        journal.finishRecoveryIfSettled(deselected: daemon?.selected == false, expired: !inRecoveryWindow,
                                                        paths: paths, observed: observed)
                    }
                }
                try SecureFiles.save(journal)

                guard let action = plan.actions.first else {
                    if cleanupOnly {
                        return journal.ownedRoutes.isEmpty && plan.phase != .conflict
                    }
                    let ready = plan.phase != .conflict && state.0 && daemon?.running == true && daemon?.selected == false && tunnel != nil && paths.contains { $0.family == .ipv4 }
                    let phase: String
                    let message: String
                    if let daemonError {
                        phase = "waiting"; message = daemonError
                    } else if ready {
                        phase = "ready"; message = "Ready to manage Exit Node routes."
                    } else if plan.phase == .active || (plan.phase == .degraded && plan.effectiveFamilies.contains(.ipv4)) {
                        phase = plan.ipv6Active ? "active" : "partial"
                        message = plan.ipv6Active ? "IPv4 and IPv6 routes are applied. Existing LAN routes are preserved."
                            : "IPv4 routes are applied. IPv6 is not covered; existing LAN routes are preserved."
                    } else {
                        phase = plan.phase.rawValue
                        message = plan.issues.first ?? (state.0 ? "Waiting for usable network and daemon state." : "Managed routing is disabled.")
                    }
                    publish(phase: phase, message: message, daemon: daemon, tunnel: tunnel, paths: paths, families: plan.effectiveFamilies)
                    failureBackoff = 1
                    if !state.0 && ProcessInfo.processInfo.systemUptime < recoveryUntil { schedule(after: 0.75) }
                    return true
                }
                if ProcessInfo.processInfo.systemUptime - started >= budget {
                    if !cleanupOnly {
                        publish(phase: "preparing", message: "Updating routes for the current network.", daemon: daemon, tunnel: tunnel, paths: paths, families: [])
                        schedule(after: 0.2)
                    }
                    return false
                }
                // Write-ahead intent lets a restarted helper reconcile a crash
                // after route(8) succeeds but before its journal is updated.
                journal.pendingAction = action
                try SecureFiles.save(journal)
                let outcome = try adapter.apply(action, observed: observed)
                let recorded = RouteJournalPolicy.recordOutcome(ownedRoutes: journal.ownedRoutes,
                    action: action, outcome: outcome)
                journal.ownedRoutes = recorded.ownedRoutes
                journal.pendingAction = recorded.pendingAction
                try SecureFiles.save(journal)
                if recorded.needsObservation { throw HelperFailure.invalid("Route update was not confirmed. Recovery will reobserve the current network before retrying.") }
                mutations += 1
            }
            if !cleanupOnly { schedule(after: 0.3) }
            return false
        } catch {
            publish(phase: "error", message: error.localizedDescription, daemon: daemon, tunnel: nil, paths: [], families: [])
            if !cleanupOnly {
                let delay = failureBackoff; failureBackoff = min(30, failureBackoff * 2)
                schedule(after: delay)
            }
            return false
        }
    }

    func cleanupSynchronously() -> Bool { queue.sync { tick(cleanupOnly: true, budget: 6) } }

    func shutdown(completion: @escaping (Bool) -> Void) {
        lock.lock(); stopping = true; generation &+= 1; lock.unlock()
        adapter.executor.cancelAll()
        queue.async { completion(self.tick(cleanupOnly: true, budget: 5)) }
    }
}

private final class NetworkObserver {
    var changed: (() -> Void)?
    private var dynamicStore: SCDynamicStore?
    private var routeSource: DispatchSourceRead?
    private let queue = DispatchQueue(label: "local.trayscale.routing.network", qos: .utility)

    func start() {
        var context = SCDynamicStoreContext(version: 0, info: Unmanaged.passUnretained(self).toOpaque(), retain: nil, release: nil, copyDescription: nil)
        dynamicStore = SCDynamicStoreCreate(nil, "local.trayscale.routing.network" as CFString, { _, _, context in
            guard let context else { return }
            Unmanaged<NetworkObserver>.fromOpaque(context).takeUnretainedValue().changed?()
        }, &context)
        if let store = dynamicStore {
            let keys = ["State:/Network/Global/IPv4", "State:/Network/Global/IPv6"] as CFArray
            let patterns = ["State:/Network/Service/.*/IPv[46]", "State:/Network/Interface/.*/Link"] as CFArray
            SCDynamicStoreSetNotificationKeys(store, keys, patterns)
            SCDynamicStoreSetDispatchQueue(store, queue)
        }
        let fd = socket(PF_ROUTE, SOCK_RAW, AF_UNSPEC)
        if fd >= 0 {
            _ = fcntl(fd, F_SETFL, O_NONBLOCK); _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
            let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
            source.setEventHandler { [weak self] in
                var buffer = [UInt8](repeating: 0, count: 8192)
                for _ in 0..<64 {
                    let amount = buffer.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, $0.count) }
                    if amount <= 0 { break }
                }
                self?.changed?()
            }
            source.setCancelHandler { Darwin.close(fd) }
            routeSource = source; source.resume()
        }
    }

    func stop() {
        if let store = dynamicStore { SCDynamicStoreSetDispatchQueue(store, nil) }
        routeSource?.cancel(); routeSource = nil; dynamicStore = nil
    }
}

private final class HelperServer {
    private let uid: uid_t
    private let controller: RouteController
    private var source: DispatchSourceRead?
    private let capacity = DispatchSemaphore(value: 4)
    private let queue = DispatchQueue(label: "local.trayscale.routing.ipc", qos: .utility)

    init(uid: uid_t, controller: RouteController) { self.uid = uid; self.controller = controller }

    func start() throws {
        let directory = URL(fileURLWithPath: RouteHelperLocation.socketPath).deletingLastPathComponent().path
        try SecureFiles.trustedParents(of: directory)
        try SecureFiles.prepareSocketDirectory(directory)
        var prior = stat()
        if lstat(RouteHelperLocation.socketPath, &prior) == 0 {
            guard prior.st_mode & S_IFMT == S_IFSOCK, prior.st_uid == uid || prior.st_uid == 0 else {
                throw HelperFailure.invalid("Refusing to replace an unexpected helper socket.")
            }
            guard unlink(RouteHelperLocation.socketPath) == 0 else { throw HelperFailure.invalid("Cannot clear stale helper socket.") }
        }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw HelperFailure.invalid("Cannot create local helper socket.") }
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        let bytes = Array(RouteHelperLocation.socketPath.utf8) + [0]
        withUnsafeMutableBytes(of: &address.sun_path) { target in target.copyBytes(from: bytes) }
        let bound = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard bound == 0, chown(RouteHelperLocation.socketPath, uid, 0) == 0,
              chmod(RouteHelperLocation.socketPath, 0o600) == 0, listen(fd, 8) == 0 else {
            Darwin.close(fd); throw HelperFailure.invalid("Cannot initialize the protected helper socket.")
        }
        _ = fcntl(fd, F_SETFL, O_NONBLOCK); _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        let readSource = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        readSource.setEventHandler { [weak self] in
            guard let self else { return }
            while true {
                let peer = accept(fd, nil, nil)
                if peer < 0 { break }
                guard self.capacity.wait(timeout: .now()) == .success else { Darwin.close(peer); continue }
                DispatchQueue.global(qos: .utility).async {
                    defer { Darwin.close(peer); self.capacity.signal() }
                    self.handle(peer)
                }
            }
        }
        readSource.setCancelHandler { Darwin.close(fd) }
        source = readSource; readSource.resume()
    }

    private func handle(_ fd: Int32) {
        var peerUID: uid_t = 0; var peerGID: gid_t = 0
        guard getpeereid(fd, &peerUID, &peerGID) == 0, peerUID == uid || peerUID == 0 else { return }
        // Darwin accept() inherits O_NONBLOCK from the listener. This handler
        // uses bounded blocking reads, so clear that flag before receiving.
        let flags = fcntl(fd, F_GETFL)
        guard flags >= 0, fcntl(fd, F_SETFL, flags & ~O_NONBLOCK) == 0 else { return }
        var timeout = timeval(tv_sec: 2, tv_usec: 0)
        var noSignal: Int32 = 1
        guard setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size)) == 0,
              setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size)) == 0,
              setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSignal, socklen_t(MemoryLayout<Int32>.size)) == 0,
              fcntl(fd, F_SETFD, FD_CLOEXEC) == 0 else { return }
        let began = ProcessInfo.processInfo.systemUptime
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 2048)
        while data.count <= RouteHelperLocation.maximumMessageBytes && ProcessInfo.processInfo.systemUptime - began < 3 {
            let amount = buffer.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, $0.count) }
            guard amount > 0 else { return }
            data.append(contentsOf: buffer.prefix(amount))
            if let newline = data.firstIndex(of: 10) {
                let response: RouteHelperResponse
                do {
                    guard newline <= RouteHelperLocation.maximumMessageBytes else { return }
                    let request = try JSONDecoder().decode(RouteHelperRequest.self, from: data[..<newline])
                    guard request.version == 1 else { throw HelperFailure.invalid("Unsupported helper protocol version.") }
                    response = controller.request(request.action)
                } catch { response = RouteHelperResponse(ok: false, error: "Invalid helper request or protocol version.") }
                guard var output = try? JSONEncoder().encode(response) else { return }
                output.append(10)
                output.withUnsafeBytes { raw in
                    var sent = 0
                    while sent < raw.count {
                        let amount = Darwin.write(fd, raw.baseAddress!.advanced(by: sent), raw.count - sent)
                        if amount <= 0 { break }
                        sent += amount
                    }
                }
                return
            }
        }
    }

    func stop() { source?.cancel(); source = nil; _ = unlink(RouteHelperLocation.socketPath) }
}

private func helperSelfTest() throws {
    let fixture = """
    Routing tables
    Internet:
    Destination        Gateway            Flags        Netif Expire
    default            192.0.2.1          UGScg          en0
    default            192.0.2.1          UGScI2         en0
    default            link#14            UGScI          ppp0
    default            link#15            UScI           utun1
    0/1                link#12            USc2           utun8
    128.0/1            link#12            USc2           utun8
    192.0.2/24         link#4             UCS            en0
    """
    let routes = try RouteTableParser.parse(fixture, family: .ipv4)
    guard routes.count == 6, routes.filter({ $0.helperMarker }).count == 3,
          routes.filter({ $0.spec.isSplit }).count == 2,
          routes.filter({ $0.spec.isDefault && $0.spec.gateway == nil }).map(\.spec.interface) == ["ppp0", "utun1"],
          routes.first?.spec.gateway == "192.0.2.1",
          IPAddress.normalize("fe80::1%en0", family: .ipv6) == "fe80::1" else {
        throw HelperFailure.invalid("Routing table adapter self-test failed.")
    }
    let ipv6 = """
    Internet6:
    Destination        Gateway            Flags        Netif Expire
    default            fe80::1%en0        UGcI2          en0
    default            fe80::%utun1       UGcIg          utun1
    default            link#14            UGcI           ppp0
    ::/1               link#12            USc2           utun8
    8000::/1           link#12            USc2           utun8
    """
    let routes6 = try RouteTableParser.parse(ipv6, family: .ipv6)
    guard routes6.count == 5,
          routes6.contains(where: { $0.spec == RouteSpec(family: .ipv6, prefix: "default", gateway: "fe80::", interface: "utun1", scoped: true) }),
          routes6.contains(where: { $0.spec.interface == "ppp0" && $0.spec.gateway == nil }) else {
        throw HelperFailure.invalid("IPv6 adapter self-test failed.")
    }
    var addresses = [
        InterfaceAddress(name: "en0", family: .ipv6, address: "fe80::1", up: true),
        InterfaceAddress(name: "en0", family: .ipv6, address: "febf::1", up: true),
        InterfaceAddress(name: "en0", family: .ipv6, address: "2001:db8::1", up: false),
        InterfaceAddress(name: "en1", family: .ipv6, address: "2001:db8::2", up: true)
    ]
    guard !PhysicalNetwork.hasUsableAddress(on: "en0", family: .ipv6, interfaces: addresses) else {
        throw HelperFailure.invalid("Link-local IPv6 addresses enabled physical egress.")
    }
    addresses.append(InterfaceAddress(name: "en0", family: .ipv6, address: "fd00::1", up: true))
    guard PhysicalNetwork.hasUsableAddress(on: "en0", family: .ipv6, interfaces: addresses) else {
        throw HelperFailure.invalid("Usable physical IPv6 address was ignored.")
    }

    let peerFixtures = [
        (#"{"BackendState":"Running"}"#, true),
        (#"{"BackendState":"Running","Peer":{"a":{"ExitNode":true}}}"#, true),
        (#"{"BackendState":"Running","Peer":{"a":{"AllowedIPs":["0.0.0.0/0"]}}}"#, true),
        (#"{"BackendState":"Running","Peer":{"a":{"ExitNode":true,"AllowedIPs":[]}}}"#, false),
        (#"{"BackendState":"Running","Peer":{"a":{"ExitNode":true,"AllowedIPs":["0.0.0.0/0"]},"b":{"ExitNode":false,"AllowedIPs":["::/0"]}}}"#, false),
        (#"{"BackendState":"Running","Peer":{"a":{"ExitNode":true,"AllowedIPs":["0.0.0.0/0","::/0"]}}}"#, true)
    ]
    for (json, expected) in peerFixtures {
        guard try JSONDecoder().decode(HelperDaemonStatus.self, from: Data(json.utf8)).exitNodeAllowsIPv6 == expected else {
            throw HelperFailure.invalid("Exit Node AllowedIPs self-test failed.")
        }
    }

    let path = PhysicalPath(family: .ipv4, gateway: "192.0.2.1", interface: "en0")
    var journal = HelperJournal(enabled: true, wasManaging: true)
    journal.finishRecoveryIfSettled(deselected: true, expired: false, paths: [path], observed: [])
    guard journal.wasManaging else { throw HelperFailure.invalid("Recovery ended with a missing default.") }
    journal.finishRecoveryIfSettled(deselected: true, expired: false, paths: [path], observed: routes)
    guard !journal.wasManaging else { throw HelperFailure.invalid("Observed defaults did not finish recovery.") }
    journal.wasManaging = true
    journal.finishRecoveryIfSettled(deselected: false, expired: true, paths: [path], observed: [])
    guard journal.wasManaging else { throw HelperFailure.invalid("Recovery ended without a confirmed clear or disable.") }
    journal.enabled = false
    journal.finishRecoveryIfSettled(deselected: false, expired: true, paths: [path], observed: [])
    guard !journal.wasManaging else { throw HelperFailure.invalid("Disabled recovery did not expire.") }

    guard HelperLog.singleLine("a\r\nb\t\u{1b}\u{2028}x", limit: 7) == "a  b   " else {
        throw HelperFailure.invalid("Log bounds or single-line sanitization failed.")
    }
    let legacy = try JSONEncoder().encode(RouteHelperStatus())
    guard try JSONDecoder().decode(RouteHelperStatus.self, from: legacy).helperVersion == nil else {
        throw HelperFailure.invalid("Versionless helper status failed to decode.")
    }
    let request = try JSONDecoder().decode(RouteHelperRequest.self, from: Data("{\"version\":1,\"action\":\"status\"}".utf8))
    guard request.action == .status else { throw HelperFailure.invalid("Protocol self-test failed.") }
    let temporary = FileManager.default.temporaryDirectory.appendingPathComponent("trayscale-helper-test-" + UUID().uuidString)
    let oldMask = umask(0o077)
    defer { _ = umask(oldMask); try? FileManager.default.removeItem(at: temporary) }
    try SecureFiles.prepareSocketDirectory(temporary.path, owner: geteuid())
    guard try SecureFiles.info(temporary.path).st_mode & 0o777 == 0o755 else {
        throw HelperFailure.invalid("Socket directory is not traversable by the GUI user.")
    }
    print("PASS: helper protocol, route parser, IPv6 egress gating, recovery journal, logging and socket directory permissions")
}

@main
private struct TrayscaleRouteHelperMain {
    static func main() {
        do {
            let args = Array(CommandLine.arguments.dropFirst())
            if args == ["--self-test"] { try helperSelfTest(); return }
            guard geteuid() == 0 else { throw HelperFailure.invalid("The routing service must be installed and started by an administrator.") }
            _ = umask(0o077)
            var mode = "serve"
            var configPath = RouteHelperLocation.configPath
            var index = 0
            while index < args.count {
                switch args[index] {
                case "--config", "--check-config":
                    if args[index] == "--check-config" { mode = "check" }
                    guard index + 1 < args.count else { throw HelperFailure.invalid("Missing configuration path.") }
                    configPath = args[index + 1]; index += 2
                case "--check-uninstall": mode = "checkUninstall"; index += 1
                case "--cleanup-only": mode = "cleanup"; index += 1
                default: throw HelperFailure.invalid("Unknown helper option.")
                }
            }
            let configuration = try SecureFiles.read(HelperConfiguration.self, at: configPath)
            try configuration.validate()
            if mode == "check" { print("Configuration valid."); return }
            guard configPath == RouteHelperLocation.configPath else { throw HelperFailure.invalid("The running service uses only its installed configuration.") }
            let adapter = MacRoutingAdapter(configuration: configuration)
            if mode == "checkUninstall" {
                if FileManager.default.fileExists(atPath: configuration.tailscaleSocket) {
                    let observation = try adapter.daemon()
                    guard !(observation.running && observation.selected) else {
                        throw HelperFailure.invalid("Clear the selected Exit Node before uninstalling the routing helper.")
                    }
                }
                print("Exit Node is clear; helper can be stopped for cleanup.")
                return
            }
            HelperLog.write(mode == "cleanup" ? "Starting cleanup-only run." : "Starting routing service.")
            let instanceLock = try HelperInstanceLock()
            defer { instanceLock.release() }
            let controller = try RouteController(adapter: adapter)
            if mode == "cleanup" {
                let clean = controller.cleanupSynchronously()
                HelperLog.write("Cleanup-only run finished (clean=\(clean)).")
                guard clean else { throw HelperFailure.invalid("Some routes could not be reconciled. The journal has been preserved.") }
                print("Owned routes cleaned up; route journal retained.")
                return
            }
            let server = HelperServer(uid: configuration.allowedUID, controller: controller)
            try server.start()
            let observer = NetworkObserver()
            observer.changed = { controller.schedule() }
            observer.start()
            let client = TailscaleClient(configuration: RuntimeConfiguration(tailscalePath: "/usr/bin/false", socketPath: configuration.tailscaleSocket), executor: adapter.executor)
            let watcher = TailscaleBusWatcher(client: client, executor: adapter.executor,
                beforeConnection: { try SecureFiles.validateDaemonSocket(configuration.tailscaleSocket) })
            watcher.onEvent = { _ in controller.schedule() }
            watcher.onError = { _ in controller.schedule(after: 1) }
            // Validate each explicit start as well as every status/prefs query.
            let refreshWatcher = {
                if (try? SecureFiles.validateDaemonSocket(configuration.tailscaleSocket)) != nil { watcher.start() }
                else { watcher.stop() }
            }
            refreshWatcher()
            let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
            timer.schedule(deadline: .now() + 1, repeating: 15, leeway: .milliseconds(500))
            timer.setEventHandler { controller.schedule(); refreshWatcher() }
            timer.resume()
            var signals: [DispatchSourceSignal] = []
            for number in [SIGTERM, SIGINT] {
                signal(number, SIG_IGN)
                let source = DispatchSource.makeSignalSource(signal: number, queue: .main)
                source.setEventHandler {
                    server.stop(); observer.stop(); watcher.stop(); timer.cancel()
                    controller.shutdown { clean in
                        adapter.executor.cancelAllAndWait(timeout: 1)
                        HelperLog.write("Routing service stopped (clean=\(clean)).")
                        exit(clean ? 0 : 1)
                    }
                }
                source.resume(); signals.append(source)
            }
            controller.schedule()
            withExtendedLifetime((server, observer, watcher, timer, signals)) { dispatchMain() }
        } catch {
            HelperLog.write("Trayscale routing helper: " + error.localizedDescription)
            exit(1)
        }
    }
}
