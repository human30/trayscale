import Foundation
import Dispatch
import Darwin
import SystemConfiguration
import IOKit
import IOKit.pwr_mgt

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

private struct HelperJournal: Codable, Equatable {
    var version: Int = 1
    var enabled: Bool = false
    var ownedRoutes: [RouteSpec] = []
    var pendingAction: RouteAction?
    var wasManaging: Bool = false
    var recoveryUntilWall: TimeInterval? = nil

    var isIdle: Bool {
        !enabled && ownedRoutes.isEmpty && pendingAction == nil && !wasManaging
    }

    func mayRepairDefault(now: TimeInterval, until: TimeInterval) -> Bool {
        now < until && (wasManaging || !ownedRoutes.isEmpty || pendingAction != nil)
    }

    mutating func finishRecoveryIfSettled(deselectedOrStopped: Bool, stabilized: Bool, expired: Bool,
                                          paths: [PhysicalPath], observed: [ObservedRoute]) {
        guard wasManaging, ownedRoutes.isEmpty, !enabled || deselectedOrStopped else { return }
        if expired {
            wasManaging = false
            recoveryUntilWall = nil
            return
        }
        if stabilized && Self.defaultsRestored(paths: paths, observed: observed) {
            wasManaging = false
            recoveryUntilWall = nil
        }
    }

    // IPv4 is required for every managed session. IPv6 can come back first
    // during DHCP renewal and must not end the bounded recovery window.
    static func defaultsRestored(paths: [PhysicalPath], observed: [ObservedRoute]) -> Bool {
        guard paths.contains(where: { $0.family == .ipv4 }) else { return false }
        return paths.allSatisfy { path in
            let expected = path.defaultRoute(scoped: false)
            let occupants = observed.filter { $0.spec.slot == expected.slot }
            return occupants.count == 1 && occupants[0].usable && occupants[0].spec == expected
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
                // macOS ships /private/var/run as 0775 root:daemon (gid 1). Allow
                // group-write solely on that exact canonical runtime directory for
                // system groups wheel(0)/daemon(1), while never allowing world-write.
                let groupWriteAllowed = (next == "/private/var/run" && (st.st_gid == 0 || st.st_gid == 1))
                let forbiddenMask: mode_t = groupWriteAllowed ? 0o002 : 0o022
                guard st.st_mode & S_IFMT == S_IFDIR, st.st_mode & forbiddenMask == 0 else {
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

    static func read<T: Decodable>(_ type: T.Type, at path: String,
                                   expectedUID: uid_t = 0, verifyParents: Bool = true) throws -> T {
        if verifyParents { try trustedParents(of: path) }
        // Open without following symlinks and validate the opened descriptor
        // via fstat() so no path swap can occur between metadata check and read.
        let fd = open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else {
            throw HelperFailure.invalid("Required helper file is unavailable.")
        }
        defer { Darwin.close(fd) }
        var st = stat()
        guard fstat(fd, &st) == 0, st.st_uid == expectedUID, st.st_mode & S_IFMT == S_IFREG,
              st.st_mode & 0o077 == 0, st.st_nlink == 1, st.st_size <= 256 * 1024 else {
            throw HelperFailure.invalid("Helper configuration/journal must be a private root-owned regular file.")
        }
        let maxBytes = 256 * 1024
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 8192)
        while true {
            let count = buffer.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress!, $0.count) }
            if count > 0 {
                guard data.count + count <= maxBytes else {
                    throw HelperFailure.invalid("Helper configuration/journal exceeds size limit.")
                }
                data.append(contentsOf: buffer.prefix(count))
            } else if count == 0 {
                break
            } else if errno == EINTR {
                continue
            } else {
                throw HelperFailure.invalid("Unable to read helper configuration/journal.")
            }
        }
        return try JSONDecoder().decode(type, from: data)
    }

    static func atomicWrite(_ data: Data, to path: String,
                            expectedUID: uid_t = 0, verifyParents: Bool = true) throws {
        if verifyParents { try trustedParents(of: path) }
        var existing = stat()
        if lstat(path, &existing) == 0 {
            guard existing.st_uid == expectedUID, existing.st_mode & S_IFMT == S_IFREG, existing.st_nlink == 1 else {
                throw HelperFailure.invalid("Refusing to replace an unsafe route journal.")
            }
        }
        let dirPath = URL(fileURLWithPath: path).deletingLastPathComponent().path
        let tmpPath = dirPath + "/.state.tmp." + UUID().uuidString
        let fd = open(tmpPath, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else {
            throw HelperFailure.invalid("Unable to stage the route journal.")
        }
        var renamed = false
        defer {
            if !renamed { _ = unlink(tmpPath) }
        }
        do {
            try data.withUnsafeBytes { raw in
                var written = 0
                while written < raw.count {
                    let count = Darwin.write(fd, raw.baseAddress!.advanced(by: written), raw.count - written)
                    if count > 0 { written += count; continue }
                    if count < 0 && errno == EINTR { continue }
                    throw HelperFailure.invalid("Unable to write the route journal.")
                }
            }
            guard fchmod(fd, 0o600) == 0 else {
                throw HelperFailure.invalid("Unable to protect the route journal.")
            }
            // Flush write-ahead journal bytes before renaming so a sudden power
            // loss or kernel panic after route(8) still preserves recovery intent.
            guard fsync(fd) == 0 else {
                throw HelperFailure.invalid("Unable to flush the route journal to disk.")
            }
        } catch {
            Darwin.close(fd)
            throw error
        }
        guard Darwin.close(fd) == 0 else {
            throw HelperFailure.invalid("Unable to finalize the route journal.")
        }
        guard rename(tmpPath, path) == 0 else {
            throw HelperFailure.invalid("Unable to replace the route journal atomically.")
        }
        renamed = true
        let dirFD = open(dirPath, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        if dirFD >= 0 {
            _ = fsync(dirFD)
            Darwin.close(dirFD)
        }
    }

    static func save(_ journal: HelperJournal) throws {
        let data = try JSONEncoder().encode(journal)
        try atomicWrite(data, to: RouteHelperLocation.statePath)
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
        guard !raw.utf8.contains(0), family == .ipv6 || !raw.contains("%") else { return nil }
        let bare = raw.split(separator: "%", maxSplits: 1).first.map(String.init) ?? raw
        var storage = [UInt8](repeating: 0, count: 16)
        let af = family == .ipv4 ? AF_INET : AF_INET6
        let parsed = bare.withCString { source in
            storage.withUnsafeMutableBytes { inet_pton(af, source, $0.baseAddress!) }
        }
        guard parsed == 1 else { return nil }
        return formatBytes(storage, family: family)
    }

    static func formatBytes(_ bytes: [UInt8], family: RouteFamily) -> String? {
        let expected = family == .ipv4 ? 4 : 16
        guard bytes.count >= expected else { return nil }
        let af = family == .ipv4 ? AF_INET : AF_INET6
        var output = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
        let result = bytes.withUnsafeBytes { inet_ntop(af, $0.baseAddress!, &output, socklen_t(output.count)) }
        guard result != nil else { return nil }
        return String(cString: output)
    }

    static func interfaceName(_ name: String) -> Bool {
        name.utf8.count > 0 && name.utf8.count < Int(IFNAMSIZ) &&
        name.utf8.allSatisfy { (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || [45,46,95].contains($0) }
    }

    static func isLinkLocalIPv6(_ normalized: String) -> Bool {
        guard let bytes = ipv6Bytes(normalized) else { return false }
        return isLinkLocalIPv6Bytes(bytes)
    }

    static func ipv6Bytes(_ normalized: String) -> [UInt8]? {
        guard !normalized.utf8.contains(0), !normalized.contains("%") else { return nil }
        var bytes = [UInt8](repeating: 0, count: 16)
        let ok = normalized.withCString { src in
            bytes.withUnsafeMutableBytes { inet_pton(AF_INET6, src, $0.baseAddress!) == 1 }
        }
        return ok ? bytes : nil
    }

    static func isLinkLocalIPv6Bytes(_ bytes: [UInt8]) -> Bool {
        bytes.count >= 2 && bytes[0] == 0xfe && (bytes[1] & 0xc0) == 0x80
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
        guard item.pointee.ifa_flags & UInt32(IFF_LOOPBACK) == 0 else { continue }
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
    // Interface addresses and routers are already normalized by inet_pton.
    // Private, shared and translated IPv4 addresses can all carry traffic.
    private static func usableIPv4(_ address: String) -> Bool {
        let octets = address.split(separator: ".")
        guard octets.count == 4, let first = UInt8(octets[0]) else { return false }
        return first > 0 && first != 127 && first < 224 && !(first == 169 && octets[1] == "254")
    }

    // Physical IPv6 interface addresses must be global unicast (2000::/3) or
    // unique local (fc00::/7); reject unspecified, loopback, link-local,
    // multicast, IPv4-mapped, and deprecated site-local addresses.
    static func usableIPv6Address(_ address: String) -> Bool {
        guard let bytes = IPAddress.ipv6Bytes(address) else { return false }
        let isGlobalUnicast = (bytes[0] & 0xe0) == 0x20
        let isULA = (bytes[0] & 0xfe) == 0xfc
        return isGlobalUnicast || isULA
    }

    // IPv6 routers are typically link-local (fe80::/10) but may also be ULA
    // or global unicast. Reject unspecified, loopback, multicast, and mapped IPs.
    static func usableIPv6Gateway(_ address: String) -> Bool {
        guard let bytes = IPAddress.ipv6Bytes(address) else { return false }
        return usableIPv6Address(address) || IPAddress.isLinkLocalIPv6Bytes(bytes)
    }

    static func hasUsableAddress(on name: String, family: RouteFamily, interfaces: [InterfaceAddress]) -> Bool {
        interfaces.contains {
            $0.name == name && $0.family == family && $0.up &&
                (family == .ipv4 ? usableIPv4($0.address) : usableIPv6Address($0.address))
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
               let values = SCDynamicStoreCopyValue(store, "State:/Network/Service/\(service)/\(entity)" as CFString) as? [String: Any],
               values["InterfaceName"] as? String == name {
                router = values["Router"] as? String
            }
            guard let raw = router, let gateway = IPAddress.normalize(raw, family: family),
                  family == .ipv4 ? usableIPv4(gateway) : usableIPv6Gateway(gateway) else { continue }
            result.append(PhysicalPath(family: family, gateway: gateway, interface: name))
        }
        return result
    }
}

private enum DNSObserver {
    // Matches tailscale/tailscale net/dns/manager_darwin.go synthetic global DNS key.
    static let tailscaleGlobalDNSKey = "State:/Network/Service/FF457792-79C0-4A25-8392-D875BBEACCA6/DNS"

    static func observeTailscaleDefaultResolver() -> Bool? {
        guard let store = SCDynamicStoreCreate(nil, "local.trayscale.routing.dns" as CFString, nil, nil) else {
            return nil
        }
        guard let dict = SCDynamicStoreCopyValue(store, tailscaleGlobalDNSKey as CFString) as? [String: Any] else {
            return false
        }
        let servers = dict["ServerAddresses"] as? [String] ?? []
        let matchDomains = dict["SupplementalMatchDomains"] as? [String] ?? []
        return !servers.isEmpty && matchDomains.contains("")
    }

    static func advisory(daemon: DaemonObservation?, tailscaleDefaultObserved: Bool?) -> String? {
        guard let daemon, daemon.running, daemon.selected else { return nil }
        if daemon.prefs.corpDNS == false {
            return "Tailscale DNS (--accept-dns) is disabled; DNS queries may bypass the Exit Node or fail on ISP resolvers."
        }
        if tailscaleDefaultObserved == false {
            return "Tailscale global DNS resolver was not observed; verify your DNS path if lookups fail or appear direct."
        }
        return nil
    }
}

private struct HelperDaemonStatus: Decodable {
    struct Node: Decodable { let TailscaleIPs: [String]? }
    struct PeerStatus: Decodable {
        let ID: String?
        let TailscaleIPs: [String]?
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

    // Require consistent active ExitNode selection and preference identity.
    // Missing or contradictory capability evidence returns false conservatively.
    func exitNodeAllowsIPv6(prefs: DaemonPreferences) -> Bool {
        guard let peers = Peer else { return false }
        let activePeers = peers.values.filter { $0.ExitNode == true }
        guard activePeers.count == 1, let active = activePeers.first else { return false }
        if let targetID = prefs.exitNodeID, !targetID.isEmpty {
            guard active.ID == targetID else { return false }
        } else if let targetIP = prefs.exitNodeIP, !targetIP.isEmpty,
                  targetIP != "0.0.0.0", targetIP != "::", targetIP != "invalid IP" {
            guard active.TailscaleIPs?.contains(targetIP) == true else { return false }
        }
        guard let allowed = active.AllowedIPs else { return false }
        return allowed.contains("::/0")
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
    let usable: Bool
    var directIPv6Default = false
}

// Native Darwin sysctl(NET_RT_DUMP2) RIB reader. Eliminates repeated netstat
// subprocesses, handles compressed/0xff masks and KAME embedded IPv6 scopes,
// and retains unusable routes occupying managed slots so policy refuses them.
private enum DarwinRIBReader {
    static let maxDumpBytes = 16 * 1024 * 1024
    static let rtmVersion: UInt8 = UInt8(RTM_VERSION)
    static let rtmGet2: UInt8 = UInt8(RTM_GET2)
    static let rtaDst: Int32 = Int32(RTA_DST)
    static let rtaGateway: Int32 = Int32(RTA_GATEWAY)
    static let rtaNetmask: Int32 = Int32(RTA_NETMASK)

    static func systemInterfaceName(_ index: UInt16) -> String? {
        guard index > 0 else { return nil }
        var buf = [CChar](repeating: 0, count: Int(IF_NAMESIZE))
        guard if_indextoname(UInt32(index), &buf) != nil else { return nil }
        let name = String(cString: buf)
        return IPAddress.interfaceName(name) ? name : nil
    }

    static func dumpRaw() throws -> Data {
        var mib: [Int32] = [CTL_NET, PF_ROUTE, 0, 0, NET_RT_DUMP2, 0]
        for _ in 0..<4 {
            var needed: Int = 0
            guard sysctl(&mib, UInt32(mib.count), nil, &needed, nil, 0) == 0 else {
                throw HelperFailure.invalid("Unable to size the kernel routing table (errno=\(errno)).")
            }
            if needed == 0 { return Data() }
            let allocSize = needed + (needed / 4) + 4096
            guard allocSize > 0, allocSize <= maxDumpBytes else {
                throw HelperFailure.invalid("Kernel routing table exceeds safety limit; refusing route changes.")
            }
            var buffer = [UInt8](repeating: 0, count: allocSize)
            var actual = allocSize
            let rc = sysctl(&mib, UInt32(mib.count), &buffer, &actual, nil, 0)
            if rc == 0 {
                guard actual <= buffer.count else {
                    throw HelperFailure.invalid("Kernel routing table returned an out-of-bounds length.")
                }
                return Data(buffer.prefix(actual))
            }
            if errno == ENOMEM { continue }
            throw HelperFailure.invalid("Unable to read the kernel routing table (errno=\(errno)).")
        }
        throw HelperFailure.invalid("Kernel routing table kept changing during dump; will retry.")
    }

    static func readCurrent() throws -> [ObservedRoute] {
        try parse(dumpRaw(), ifNameLookup: systemInterfaceName)
    }

    static func parse(_ data: Data, ifNameLookup: (UInt16) -> String?) throws -> [ObservedRoute] {
        // Normalize to a zero-based contiguous buffer so non-zero-index Data slices never trap.
        let bytes = Array(data)
        let hdrSize = MemoryLayout<rt_msghdr2>.size
        var offset = 0
        var results: [ObservedRoute] = []

        while offset < bytes.count {
            guard offset + hdrSize <= bytes.count else {
                throw HelperFailure.invalid("Truncated kernel routing header; refusing route changes.")
            }
            var hdr = rt_msghdr2()
            _ = withUnsafeMutableBytes(of: &hdr) { dst in
                bytes.withUnsafeBytes { src in
                    memcpy(dst.baseAddress!, src.baseAddress!.advanced(by: offset), hdrSize)
                }
            }
            let msglen = Int(hdr.rtm_msglen)
            guard msglen >= hdrSize, offset + msglen <= bytes.count else {
                throw HelperFailure.invalid("Malformed kernel routing message length; refusing route changes.")
            }
            let recordEnd = offset + msglen
            defer { offset = recordEnd }

            guard hdr.rtm_version == rtmVersion else {
                throw HelperFailure.invalid("Unsupported kernel routing message version \(hdr.rtm_version).")
            }
            guard hdr.rtm_type == rtmGet2 else {
                throw HelperFailure.invalid("Unexpected kernel routing message type \(hdr.rtm_type).")
            }

            let flags = hdr.rtm_flags
            // Cloned host/neighbor entries and host routes (/32, /128) are never
            // default (/0) or split (/1) routes.
            if (flags & RTF_WASCLONED) != 0 || (flags & RTF_HOST) != 0 { continue }

            // Walk every set RTAX bit in order using Darwin 4-byte sockaddr rounding.
            var cursor = offset + hdrSize
            var addrs: [Int: Range<Int>] = [:]
            for rtax in 0..<Int(RTAX_MAX) {
                let bit = Int32(1) << Int32(rtax)
                guard (hdr.rtm_addrs & bit) != 0 else { continue }
                guard cursor < recordEnd else {
                    throw HelperFailure.invalid("Truncated sockaddr in kernel routing record.")
                }
                let saLen = Int(bytes[cursor])
                let step = max(4, (saLen + 3) & ~3)
                guard cursor + saLen <= recordEnd, cursor + step <= recordEnd else {
                    throw HelperFailure.invalid("Out-of-bounds sockaddr in kernel routing record.")
                }
                addrs[rtax] = cursor..<(cursor + saLen)
                cursor += step
            }

            // A route without both destination and netmask cannot be a /0 or /1 prefix.
            guard let dstRange = addrs[Int(RTAX_DST)],
                  let maskRange = addrs[Int(RTAX_NETMASK)],
                  dstRange.count >= 2 else { continue }

            let dstFamilyByte = Int32(bytes[dstRange.lowerBound + 1])
            let family: RouteFamily
            switch dstFamilyByte {
            case AF_INET: family = .ipv4
            case AF_INET6: family = .ipv6
            default: continue
            }

            guard let prefixLen = decodeContiguousMask(bytes: bytes, range: maskRange, family: family),
                  prefixLen == 0 || prefixLen == 1 else { continue }

            guard let dstBytes = decodeAddressBytes(bytes: bytes, range: dstRange, family: family, expectedScope: nil) else {
                throw HelperFailure.invalid("Malformed destination address in kernel routing record.")
            }
            guard let canonicalPrefix = canonicalManagedPrefix(bytes: dstBytes.address, prefixLen: prefixLen, family: family) else {
                continue
            }

            let scoped = (flags & RTF_IFSCOPE) != 0
            let helperMarker = (flags & RTF_PROTO2) != 0
            guard let name = ifNameLookup(hdr.rtm_index) else {
                // Unresolved interface identity on a scoped route could hide an
                // owned scoped default; fail closed rather than losing ownership.
                if scoped {
                    throw HelperFailure.invalid("Unresolved interface index \(hdr.rtm_index) on scoped route; refusing route changes.")
                }
                let fallbackIf = "if\(hdr.rtm_index)"
                results.append(ObservedRoute(
                    spec: RouteSpec(family: family, prefix: canonicalPrefix, gateway: nil, interface: fallbackIf, scoped: false),
                    helperMarker: false, usable: false))
                continue
            }

            var usable = (flags & RTF_UP) != 0 && (flags & RTF_BLACKHOLE) == 0 && (flags & RTF_REJECT) == 0
            var gateway: String? = nil

            if (flags & RTF_GATEWAY) != 0 {
                guard let gwRange = addrs[Int(RTAX_GATEWAY)], gwRange.count >= 2 else {
                    results.append(ObservedRoute(
                        spec: RouteSpec(family: family, prefix: canonicalPrefix, gateway: nil, interface: name, scoped: scoped),
                        helperMarker: false, usable: false))
                    continue
                }
                let gwFamily = Int32(bytes[gwRange.lowerBound + 1])
                if gwFamily == AF_LINK {
                    // Only default routes (e.g. point-to-point ppp0) may carry
                    // a valid AF_LINK gateway with RTF_GATEWAY. Never allow an
                    // RTF_GATEWAY split route to impersonate a direct -iface split.
                    let minLinkLen = 8
                    if prefixLen != 0 || gwRange.count < minLinkLen {
                        usable = false
                    }
                    gateway = nil
                } else if (family == .ipv4 && gwFamily == AF_INET) || (family == .ipv6 && gwFamily == AF_INET6) {
                    if let decoded = decodeAddressBytes(bytes: bytes, range: gwRange, family: family, expectedScope: hdr.rtm_index),
                       !decoded.scopeConflict,
                       let formatted = IPAddress.formatBytes(decoded.address, family: family) {
                        gateway = formatted
                    } else {
                        usable = false
                    }
                } else {
                    usable = false
                }
            }

            let spec = RouteSpec(family: family, prefix: canonicalPrefix, gateway: gateway, interface: name, scoped: scoped)
            // `link#N` on the daemon's tunnel can be a valid IPv6 default.
            // Require a complete sockaddr_dl header whose native-endian
            // interface index agrees with the routing message itself.
            var directIPv6Default = false
            if family == .ipv6, spec.isDefault, !scoped, usable, !helperMarker,
               (flags & RTF_STATIC) != 0, (flags & RTF_GATEWAY) == 0,
               let link = addrs[Int(RTAX_GATEWAY)], link.count >= 8,
               Int32(bytes[link.lowerBound + 1]) == AF_LINK {
                var linkIndex: UInt16 = 0
                _ = withUnsafeMutableBytes(of: &linkIndex) { destination in
                    bytes[(link.lowerBound + 2)..<(link.lowerBound + 4)].copyBytes(to: destination)
                }
                directIPv6Default = linkIndex != 0 && linkIndex == hdr.rtm_index
            }
            results.append(ObservedRoute(spec: spec, helperMarker: usable && helperMarker, usable: usable,
                                         directIPv6Default: directIPv6Default))
        }

        return results
    }

    private struct DecodedAddress {
        let address: [UInt8]
        let scopeConflict: Bool
    }

    // Ignore RTAX_NETMASK's sa_family byte (macOS commonly writes 0xff).
    // Zero-fill trailing bytes omitted by BSD mask compression.
    private static func decodeContiguousMask(bytes: [UInt8], range: Range<Int>, family: RouteFamily) -> Int? {
        let addrOffset = family == .ipv4 ? 4 : 8
        let addrLen = family == .ipv4 ? 4 : 16
        var mask = [UInt8](repeating: 0, count: addrLen)
        if range.count > addrOffset {
            let copyCount = min(addrLen, range.count - addrOffset)
            for i in 0..<copyCount {
                mask[i] = bytes[range.lowerBound + addrOffset + i]
            }
        }
        var prefixLen = 0
        var sawZero = false
        for byte in mask {
            for bit in stride(from: 7, through: 0, by: -1) {
                if (byte & (1 << bit)) != 0 {
                    if sawZero { return nil }
                    prefixLen += 1
                } else {
                    sawZero = true
                }
            }
        }
        return prefixLen
    }

    private static func decodeAddressBytes(bytes: [UInt8], range: Range<Int>, family: RouteFamily,
                                           expectedScope: UInt16?) -> DecodedAddress? {
        if family == .ipv4 {
            guard range.count >= 8 else { return nil }
            let addr = Array(bytes[(range.lowerBound + 4)..<(range.lowerBound + 8)])
            return DecodedAddress(address: addr, scopeConflict: false)
        }
        guard range.count >= 24 else { return nil }
        var addr = Array(bytes[(range.lowerBound + 8)..<(range.lowerBound + 24)])
        var scopeConflict = false
        if IPAddress.isLinkLocalIPv6Bytes(addr) {
            let embeddedScope = (UInt16(addr[2]) << 8) | UInt16(addr[3])
            var sin6ScopeID: UInt32 = 0
            if range.count >= 28 {
                _ = withUnsafeMutableBytes(of: &sin6ScopeID) { dst in
                    bytes.withUnsafeBytes { src in
                        memcpy(dst.baseAddress!, src.baseAddress!.advanced(by: range.lowerBound + 24), 4)
                    }
                }
            }
            if embeddedScope != 0, sin6ScopeID != 0, UInt32(embeddedScope) != sin6ScopeID {
                scopeConflict = true
            }
            if let expected = expectedScope, expected != 0 {
                if embeddedScope != 0, embeddedScope != expected { scopeConflict = true }
                if sin6ScopeID != 0, sin6ScopeID != UInt32(expected) { scopeConflict = true }
            }
            addr[2] = 0
            addr[3] = 0
        }
        return DecodedAddress(address: addr, scopeConflict: scopeConflict)
    }

    private static func canonicalManagedPrefix(bytes: [UInt8], prefixLen: Int, family: RouteFamily) -> String? {
        switch (family, prefixLen) {
        case (.ipv4, 0):
            return bytes == [0, 0, 0, 0] ? "0.0.0.0/0" : nil
        case (.ipv4, 1):
            if bytes == [0, 0, 0, 0] { return "0.0.0.0/1" }
            if bytes == [128, 0, 0, 0] { return "128.0.0.0/1" }
            return nil
        case (.ipv6, 0):
            return bytes.allSatisfy({ $0 == 0 }) ? "::/0" : nil
        case (.ipv6, 1):
            if bytes.allSatisfy({ $0 == 0 }) { return "::/1" }
            if bytes[0] == 0x80 && bytes.dropFirst().allSatisfy({ $0 == 0 }) { return "8000::/1" }
            return nil
        default:
            return nil
        }
    }
}

private final class MacRoutingAdapter {
    enum ApplyResult {
        case outcome(RouteActionOutcome)
        case staleSnapshot(String)
    }

    let configuration: HelperConfiguration
    let executor = ProcessExecutor(environment: ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "LANG": "C", "LC_ALL": "C"])

    init(configuration: HelperConfiguration) { self.configuration = configuration }

    static let daemonQueryMaxSeconds: TimeInterval = 2.5
    static let daemonQueryMinSeconds: TimeInterval = 0.2

    // Per-request LocalAPI time budget. With a deadline (an active daemon-failure
    // grace window), each request is cut short at the deadline so the grace hold
    // is not extended by a full query timeout. nil means no time is left.
    static func daemonQueryBudget(now: TimeInterval, deadline: TimeInterval?) -> TimeInterval? {
        guard let deadline else { return daemonQueryMaxSeconds }
        let budget = min(daemonQueryMaxSeconds, deadline - now)
        return budget >= daemonQueryMinSeconds ? budget : nil
    }

    private func readAPI<T: Decodable>(_ path: String, as type: T.Type, deadline: TimeInterval?) throws -> T {
        try SecureFiles.validateDaemonSocket(configuration.tailscaleSocket)
        guard let budget = Self.daemonQueryBudget(now: ProcessInfo.processInfo.systemUptime, deadline: deadline) else {
            throw HelperFailure.invalid("The daemon did not respond within the route hold window.")
        }
        // Native AF_UNIX HTTP/1.1 with post-connect getpeereid(uid == 0) check:
        // eliminates root curl subprocesses and socket-swap TOCTOU races.
        let response: UnixHTTPResponse
        do {
            response = try UnixHTTPClient.request(
                socketPath: configuration.tailscaleSocket,
                method: "GET", path: path, timeout: budget,
                maxBodyBytes: 4 * 1_024 * 1_024, requireRootPeer: true)
        } catch TailscaleClientError.untrustedPeer {
            throw HelperFailure.invalid("tailscaled must authenticate as a root-owned process; refusing route changes.")
        } catch {
            throw HelperFailure.invalid("A bounded daemon query failed; existing routes were not assumed to be valid.")
        }
        guard response.statusCode == 200 else {
            throw HelperFailure.invalid("The daemon returned HTTP \(response.statusCode); managed routes will be withdrawn.")
        }
        do { return try JSONDecoder().decode(type, from: response.body) }
        catch { throw HelperFailure.invalid("The daemon response is not supported; managed routes will be withdrawn.") }
    }

    // `deadline` (systemUptime) bounds the whole observation during a failure grace window.
    func daemon(generation: () -> UInt64, deadline: TimeInterval? = nil) throws -> DaemonObservation {
        for _ in 0..<2 {
            let before = generation()
            let status = try readAPI("/localapi/v0/status", as: HelperDaemonStatus.self, deadline: deadline)
            let prefs = try readAPI("/localapi/v0/prefs", as: DaemonPreferences.self, deadline: deadline)
            guard prefs.wantRunning != nil else {
                throw HelperFailure.invalid("The daemon preferences schema is not supported; managed routes will be withdrawn.")
            }
            if generation() == before {
                return DaemonObservation(running: status.BackendState == "Running" && prefs.wantRunning != false,
                                         selected: prefs.hasExitNode, status: status, prefs: prefs)
            }
        }
        throw HelperFailure.invalid("Daemon state changed during observation; retrying.")
    }

    func routes() throws -> [ObservedRoute] {
        try DarwinRIBReader.readCurrent()
    }

    func apply(_ action: RouteAction, observed: [ObservedRoute]) throws -> ApplyResult {
        let route = action.route
        guard IPAddress.interfaceName(route.interface),
              (route.mayBeManaged || (!action.managedOwnership && route.isDefault && !route.scoped && route.gateway != nil)),
              route.gateway.map({ IPAddress.normalize($0, family: route.family) == $0 }) ?? true else {
            throw HelperFailure.invalid("Refusing an out-of-scope route operation.")
        }
        if action.kind == .delete {
            // Darwin route deletion matches destination+mask+scope without an
            // atomic gateway/marker compare-and-swap. Reobserve immediately
            // before invoking route(8) and require unique, marked, usable slot occupancy.
            guard action.managedOwnership else { return .outcome(.notFound) }
            let fresh = try routes()
            let slotOccupants = fresh.filter { $0.spec.slot == route.slot }
            guard slotOccupants.count == 1,
                  let sole = slotOccupants.first,
                  sole.spec == route, sole.usable, sole.helperMarker else {
                return .outcome(.notFound)
            }
        } else if observed.contains(where: { $0.usable && $0.spec == route }) {
            return .outcome(.alreadyPresent)
        } else if let gateway = route.gateway {
            // The write-ahead journal can take time. Refuse a stale physical
            // default if the interface or router changed during that write,
            // without elevating a normal network transition into an error phase.
            let path = PhysicalPath(family: route.family, gateway: gateway, interface: route.interface)
            guard try PhysicalNetwork.paths(interfaces: interfaceAddresses()).contains(path) else {
                return .staleSnapshot("Physical network changed before route installation; replanning.")
            }
        } else {
            // Ensure the target Tailscale tunnel is still up right before installing a split.
            let liveInterfaces = try interfaceAddresses()
            guard liveInterfaces.contains(where: { $0.name == route.interface && $0.up }) else {
                return .staleSnapshot("Tailscale tunnel interface changed before split installation; replanning.")
            }
        }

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
            if action.kind == .add && !result.timedOut && !result.cancelled &&
               detail.localizedCaseInsensitiveContains("File exists"),
               let fresh = try? routes() {
                let slotOccupants = fresh.filter { $0.spec.slot == route.slot }
                if slotOccupants.count == 1, let sole = slotOccupants.first,
                   sole.usable, !sole.helperMarker, sole.spec == route {
                    // Another writer (e.g. DHCP) installed the exact expected
                    // route while we were preparing to add it; borrow cleanly.
                    return .outcome(.alreadyPresent)
                }
            }
            HelperLog.write("route \(action.kind.rawValue) \(route.family.rawValue) \(route.prefix) on \(route.interface) failed"
                + " (exit=\(result.exitCode), timeout=\(result.timedOut), cancelled=\(result.cancelled)): \(detail)")
            return .outcome(.failed)
        }
        return .outcome(action.kind == .add ? .added : .deleted)
    }
}

// One deadline covers status, preferences and retries. Only carry it over
// when deliberately retaining live splits. An expired deadline must never
// prevent the next independent observation of a recovered daemon.
private struct DaemonRouteHold {
    static let duration: TimeInterval = 3
    private var holdingUntil: TimeInterval?

    mutating func beginObservation(at start: TimeInterval) -> TimeInterval {
        defer { holdingUntil = nil }
        return holdingUntil ?? start + Self.duration
    }

    mutating func retryDelay(now: TimeInterval, deadline: TimeInterval, enabled: Bool,
                             ownedRoutes: [RouteSpec], interfaces: [InterfaceAddress]) -> TimeInterval? {
        let remaining = deadline - now
        guard enabled, remaining > 0, remaining <= Self.duration else { return nil }
        let ownedTunnels = Set(ownedRoutes.filter(\.isSplit).map(\.interface))
        guard !ownedTunnels.isEmpty else { return nil }
        let liveTunnels = Set(interfaces.filter { $0.up && $0.name.hasPrefix("utun") }.map(\.name))
        guard ownedTunnels.isSubset(of: liveTunnels) else { return nil }
        holdingUntil = deadline
        return min(0.4, remaining)
    }
}

private final class RouteController {
    private static let recoveryWindowSeconds: TimeInterval = 45
    private static let stabilizationWindowSeconds: TimeInterval = 4
    private static let maxRepairsPerPath = 3
    private static let familyBackoffSeconds: TimeInterval = 15

    // All recovery state (`journal`, `recoveryUntil`, `stabilizeUntil`,
    // `rapidCheckUntil`, `wasActivelyManaging`, `lastPathKeys`, `repairCounts`,
    // `familyBlockedUntil`, `daemonHold`) is confined exclusively to `queue`.
    private let queue = DispatchQueue(label: "local.trayscale.routing.controller", qos: .utility)
    private let lock = NSLock()
    private let adapter: MacRoutingAdapter
    private var journal: HelperJournal
    private var savedJournal: HelperJournal?
    private var publicStatus = RouteHelperStatus(helperVersion: RouteHelperLocation.helperVersion)
    private var observationSequence: UInt64 = 0
    private var desiredEnabled: Bool
    private var selectedExit = false
    private var stopping = false
    private var generation: UInt64 = 0
    private var daemonEventGeneration: UInt64 = 0
    private var scheduledWork: DispatchWorkItem?
    private var scheduledDeadlineNanos: UInt64?
    private var scheduleToken: UInt64 = 0
    private var recoveryUntil: TimeInterval = 0
    private var stabilizeUntil: TimeInterval? = nil
    private var rapidCheckUntil: TimeInterval = 0
    private var daemonHold = DaemonRouteHold()
    private var wasActivelyManaging = false
    private var lastPathKeys: Set<String> = []
    private var failureBackoff: TimeInterval = 1
    private var repairCounts: [String: Int] = [:]
    private var familyBlockedUntil: [RouteFamily: TimeInterval] = [:]
    private var lastDaemonError: String?
    private var monitoringHandler: ((Bool) -> Void)?
    private var monitoringActive = false

    var onMonitoringChanged: ((Bool) -> Void)? {
        get { lock.lock(); defer { lock.unlock() }; return monitoringHandler }
        set { lock.lock(); monitoringHandler = newValue; lock.unlock() }
    }

    var isMonitoringActive: Bool {
        lock.lock()
        defer { lock.unlock() }
        return monitoringActive
    }

    var needsInitialMonitoring: Bool {
        lock.lock()
        let active = desiredEnabled || !journal.isIdle || wasActivelyManaging
        monitoringActive = active
        lock.unlock()
        return active
    }

    private func setMonitoringActive(_ active: Bool) {
        lock.lock()
        if !active && desiredEnabled { lock.unlock(); return }
        guard monitoringActive != active else { lock.unlock(); return }
        monitoringActive = active
        let handler = monitoringHandler
        lock.unlock()
        handler?(active)
    }

    init(adapter: MacRoutingAdapter) throws {
        self.adapter = adapter
        if FileManager.default.fileExists(atPath: RouteHelperLocation.statePath) {
            journal = try SecureFiles.read(HelperJournal.self, at: RouteHelperLocation.statePath)
            guard journal.version == 1, journal.ownedRoutes.count <= 16 else {
                throw HelperFailure.invalid("Unrecognized route journal; refusing automatic changes.")
            }
            savedJournal = journal
        } else { journal = HelperJournal() }
        desiredEnabled = journal.enabled
        publicStatus.enabled = journal.enabled
        if journal.wasManaging || !journal.ownedRoutes.isEmpty {
            let nowUptime = ProcessInfo.processInfo.systemUptime
            if let wall = journal.recoveryUntilWall {
                let remaining = min(Self.recoveryWindowSeconds, wall - Date().timeIntervalSince1970)
                if remaining > 0 {
                    recoveryUntil = nowUptime + remaining
                    stabilizeUntil = nowUptime + min(Self.stabilizationWindowSeconds, remaining)
                } else {
                    // An expired durable window must never restart into a fresh 45s repair window.
                    recoveryUntil = 0
                    stabilizeUntil = nil
                    if journal.ownedRoutes.isEmpty {
                        journal.wasManaging = false
                        journal.recoveryUntilWall = nil
                    }
                }
            } else {
                let remaining: TimeInterval = 20
                recoveryUntil = nowUptime + remaining
                stabilizeUntil = nowUptime + min(Self.stabilizationWindowSeconds, remaining)
            }
        }
    }

    func snapshot() -> RouteHelperStatus { lock.lock(); defer { lock.unlock() }; return publicStatus }

    // A status poll or unrelated network notification should not atomically
    // rewrite an unchanged journal. Never cache an unsuccessful write.
    private func saveJournal() throws {
        guard savedJournal != journal else { return }
        try SecureFiles.save(journal)
        savedJournal = journal
    }

    func currentDaemonEventGeneration() -> UInt64 {
        lock.lock(); defer { lock.unlock() }; return daemonEventGeneration
    }

    // Capture trusted selection transitions from IPN events even if a rapid
    // select->clear completes inside the reconciliation debounce window.
    // All recovery/journal mutations are confined to `queue`.
    func noteDaemonEvent(_ event: IpnNotify) {
        guard event.state != nil || event.prefs != nil || event.errMessage != nil else { return }
        lock.lock()
        guard desiredEnabled && !stopping else { lock.unlock(); return }
        daemonEventGeneration &+= 1
        // Only arm recovery when the daemon is actually running (or state omitted)
        // with WantRunning == true and an Exit Node selected.
        let armRecovery = desiredEnabled && event.prefs?.wantRunning == true
            && event.prefs?.hasExitNode == true && (event.state == nil || event.state == 6)
        lock.unlock()
        if armRecovery {
            queue.async { [weak self] in
                guard let self else { return }
                let nowUptime = ProcessInfo.processInfo.systemUptime
                self.wasActivelyManaging = true
                self.recoveryUntil = max(self.recoveryUntil, nowUptime + Self.recoveryWindowSeconds)
                self.stabilizeUntil = nil
                self.journal.wasManaging = true
                self.journal.recoveryUntilWall = Date().timeIntervalSince1970 + Self.recoveryWindowSeconds
                try? self.saveJournal()
            }
        }
        schedule()
    }

    func noteDaemonStreamError() {
        // A failed watcher has no new state. Invalidating a concurrent
        // observation here could repeatedly interrupt fail-open teardown.
        schedule(after: 1)
    }

    func noteSystemWake() {
        HelperLog.write("System wake observed; scheduling route and watcher reconciliation.")
        lock.lock(); daemonEventGeneration &+= 1; lock.unlock()
        queue.async { [weak self] in self?.failureBackoff = 1 }
        schedule(after: 0.5)
    }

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
        let shouldMonitor = desiredEnabled
        lock.unlock()
        if action == .enable && shouldMonitor { setMonitoringActive(true) }
        if action != .status {
            queue.async { [weak self] in self?.failureBackoff = 1 }
            schedule()
        }
        return RouteHelperResponse(ok: true, status: response)
    }

    // Earliest-deadline scheduler using a single monotonic DispatchTime and
    // token identity so an already-started canceled item cannot clear newer state.
    func schedule(after delay: TimeInterval = 0.15) {
        let clampedDelay = max(0, delay)
        let deadline = DispatchTime.now() + clampedDelay
        let targetNanos = deadline.uptimeNanoseconds
        lock.lock()
        guard !stopping else { lock.unlock(); return }
        if let existingNanos = scheduledDeadlineNanos, existingNanos <= targetNanos + 20_000_000 {
            lock.unlock()
            return
        }
        scheduledWork?.cancel()
        scheduleToken &+= 1
        let myToken = scheduleToken
        let item = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.lock.lock()
            let current = (self.scheduleToken == myToken)
            if current {
                self.scheduledWork = nil
                self.scheduledDeadlineNanos = nil
            }
            let stop = self.stopping
            self.lock.unlock()
            if current && !stop { _ = self.tick(cleanupOnly: false, budget: 4) }
        }
        scheduledWork = item
        scheduledDeadlineNanos = targetNanos
        lock.unlock()
        queue.asyncAfter(deadline: deadline, execute: item)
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

    private func publish(phase: String, message: String, daemon: DaemonObservation?, tunnel: String?,
                         paths: [PhysicalPath], families: [RouteFamily], physicalIPv6Observed: Bool?,
                         ipv6Conflict: Bool?, tailscaleDefaultResolverObserved: Bool?, dnsAdvisory: String?) {
        lock.lock()
        publicStatus.enabled = desiredEnabled
        setPhase(phase, message: message)
        publicStatus.daemonVersion = daemon?.status.Version
        publicStatus.tunnelInterface = tunnel
        publicStatus.physicalInterface = paths.first(where: { $0.family == .ipv4 })?.interface
        publicStatus.ipv4Active = families.contains(.ipv4)
        publicStatus.ipv6Active = families.contains(.ipv6)
        publicStatus.physicalIPv6Observed = physicalIPv6Observed
        publicStatus.ipv6Conflict = ipv6Conflict
        publicStatus.tailscaleDefaultResolverObserved = tailscaleDefaultResolverObserved
        publicStatus.dnsAdvisory = dnsAdvisory
        observationSequence &+= 1
        publicStatus.observationSequence = observationSequence
        publicStatus.updatedAt = Date().timeIntervalSince1970
        selectedExit = daemon?.running == true && daemon?.selected == true
        lock.unlock()
    }

    private func repairKey(for path: PhysicalPath) -> String {
        "\(path.family.rawValue)|\(path.interface)|\(path.gateway)"
    }

    @discardableResult
    private func tick(cleanupOnly: Bool, budget: TimeInterval) -> Bool {
        let started = ProcessInfo.processInfo.systemUptime
        let state = enabledState()
        journal.enabled = state.0
        // With no recovery work left, an installed but disabled helper needs
        // neither LocalAPI sockets nor PF_ROUTE/SCDynamicStore subscriptions.
        // Keep the version and status heartbeat available to the menu app.
        if !cleanupOnly, journal.isIdle, !wasActivelyManaging {
            daemonHold = DaemonRouteHold()
            setMonitoringActive(false)
            var problem: String?
            do { try saveJournal() }
            catch { problem = error.localizedDescription; schedule(after: 5) }
            guard enabledState().1 == state.1 else { return false }
            publish(phase: problem == nil ? "disabled" : "error", message: problem ?? "Managed routing is disabled.",
                    daemon: nil, tunnel: nil, paths: [], families: [], physicalIPv6Observed: nil, ipv6Conflict: nil,
                    tailscaleDefaultResolverObserved: nil, dnsAdvisory: nil)
            return problem == nil
        }
        var daemon: DaemonObservation?
        var daemonError: String?
        let initialDaemonGen = currentDaemonEventGeneration()
        if !cleanupOnly {
            let graceDeadline = daemonHold.beginObservation(at: started)
            do {
                daemon = try adapter.daemon(generation: currentDaemonEventGeneration, deadline: graceDeadline)
            } catch {
                daemonError = error.localizedDescription
            }
            if let daemonError, daemonError != lastDaemonError {
                HelperLog.write("Daemon observation failed: \(daemonError)")
            }
            lastDaemonError = daemonError
            if daemonError != nil, let liveInterfaces = try? interfaceAddresses(),
               let delay = daemonHold.retryDelay(now: ProcessInfo.processInfo.systemUptime, deadline: graceDeadline,
                                                enabled: state.0, ownedRoutes: journal.ownedRoutes, interfaces: liveInterfaces) {
                schedule(after: delay)
                return false
            }
        }
        let nowWall = Date().timeIntervalSince1970
        let nowUptime = ProcessInfo.processInfo.systemUptime
        let activelyManagingNow = !cleanupOnly && daemon?.selected == true && daemon?.running == true && state.0
        if activelyManagingNow {
            if !wasActivelyManaging {
                // Reset repair budgets only on an actual new session transition.
                repairCounts.removeAll()
                familyBlockedUntil.removeAll()
            }
            wasActivelyManaging = true
            recoveryUntil = max(recoveryUntil, nowUptime + Self.recoveryWindowSeconds)
            journal.wasManaging = true
            journal.recoveryUntilWall = nowWall + Self.recoveryWindowSeconds
            stabilizeUntil = nil
            rapidCheckUntil = 0
        } else if wasActivelyManaging && !activelyManagingNow {
            // Newly observed deselection, disable, or daemon stop (`tailscale down`):
            // arm one bounded recovery + stabilization window with rapid checks.
            wasActivelyManaging = false
            stabilizeUntil = nowUptime + Self.stabilizationWindowSeconds
            recoveryUntil = max(recoveryUntil, nowUptime + Self.recoveryWindowSeconds)
            journal.wasManaging = true
            journal.recoveryUntilWall = nowWall + Self.recoveryWindowSeconds
            rapidCheckUntil = nowUptime + 10
        }

        do {
            var mutations = 0
            while mutations < 12 {
                if !cleanupOnly && (enabledState().1 != state.1 || currentDaemonEventGeneration() != initialDaemonGen) {
                    schedule(after: 0.05)
                    return false
                }
                let loopNow = ProcessInfo.processInfo.systemUptime
                let interfaces = try interfaceAddresses()
                let paths = try PhysicalNetwork.paths(interfaces: interfaces)
                let currentPathKeys = Set(paths.map(repairKey(for:)))
                if currentPathKeys != lastPathKeys {
                    repairCounts.removeAll()
                    lastPathKeys = currentPathKeys
                }
                let tunnel = daemon?.tunnel(in: interfaces)
                let observed = try adapter.routes()
                // A normal upstream update may replace our routes. Losing our
                // protocol marker relinquishes ownership even if the tuple matches.
                let recovery = RouteJournalPolicy.recover(ownedRoutes: journal.ownedRoutes,
                    pendingAction: journal.pendingAction,
                    observations: observed.map { RouteObservation(route: $0.spec, helperMarker: $0.helperMarker, usable: $0.usable) })
                journal.ownedRoutes = recovery.ownedRoutes
                journal.pendingAction = recovery.pendingAction

                let inRecoveryWindow = loopNow < recoveryUntil
                let shouldRepairBase = journal.mayRepairDefault(now: loopNow, until: recoveryUntil)
                var allowedRepairFamilies = Set<RouteFamily>()
                var repairLimitIssues: [String] = []
                if shouldRepairBase {
                    for path in paths {
                        let key = repairKey(for: path)
                        if (repairCounts[key] ?? 0) < Self.maxRepairsPerPath {
                            allowedRepairFamilies.insert(path.family)
                        } else {
                            repairLimitIssues.append("Repeated physical \(path.family.rawValue) default removals detected; paused automatic repair.")
                        }
                    }
                }
                let blockedFamilies = Set(familyBlockedUntil.compactMap { $0.value > loopNow ? $0.key : nil })
                let usableSpecs = observed.filter(\.usable).map(\.spec)
                let unusableSpecs = observed.filter { !$0.usable }.map(\.spec)
                let allowsIPv6 = daemon.map { $0.status.exitNodeAllowsIPv6(prefs: $0.prefs) } ?? false

                let directV6 = observed.filter(\.directIPv6Default)
                let directV6Interface = directV6.count == 1 ? directV6[0].spec.interface : nil

                let input = RoutePolicyInput(enabled: state.0 && !cleanupOnly,
                    daemonRunning: daemon?.running == true, exitNodeSelected: daemon?.selected == true,
                    tailscaleInterface: tunnel, physicalPaths: paths,
                    existingRoutes: usableSpecs, ownedRoutes: journal.ownedRoutes,
                    repairPhysicalDefault: shouldRepairBase, exitNodeAllowsIPv6: allowsIPv6,
                    unusableRoutes: unusableSpecs, repairFamilies: allowedRepairFamilies,
                    blockedFamilies: blockedFamilies,
                    directIPv6DefaultInterface: directV6Interface)
                let plan = RoutePolicy.plan(input: input)
                journal.ownedRoutes = plan.retainedOwnership
                if plan.actions.isEmpty {
                    if cleanupOnly {
                        let defaultsPresent = HelperJournal.defaultsRestored(paths: paths, observed: observed)
                        if journal.ownedRoutes.isEmpty && (!inRecoveryWindow || defaultsPresent) {
                            journal.wasManaging = false
                            journal.recoveryUntilWall = nil
                        }
                    } else {
                        let stabilized = stabilizeUntil.map { loopNow >= $0 } ?? false
                        let deselectedOrStopped = daemon?.selected == false || daemon?.running == false
                        journal.finishRecoveryIfSettled(deselectedOrStopped: deselectedOrStopped,
                                                        stabilized: stabilized,
                                                        expired: !inRecoveryWindow,
                                                        paths: paths, observed: observed)
                        if !journal.wasManaging { stabilizeUntil = nil }
                    }
                }
                try saveJournal()

                guard let action = plan.actions.first else {
                    if cleanupOnly {
                        return journal.ownedRoutes.isEmpty && !plan.conflictedFamilies.contains(.ipv4)
                    }
                    // Revalidate before publishing so an obsolete snapshot is never published with a fresh timestamp.
                    if enabledState().1 != state.1 || currentDaemonEventGeneration() != initialDaemonGen {
                        schedule(after: 0.05)
                        return false
                    }
                    let tailscaleDNS = DNSObserver.observeTailscaleDefaultResolver()
                    let dnsAdvisory = DNSObserver.advisory(daemon: daemon, tailscaleDefaultObserved: tailscaleDNS)
                    let physicalIPv6Observed: Bool? = paths.contains { $0.family == .ipv6 }
                    let ipv6Conflict = plan.conflictedFamilies.contains(.ipv6)
                    let phase: String
                    let message: String
                    if let daemonError {
                        phase = "waiting"; message = daemonError
                    } else if plan.readyForSelection {
                        phase = "ready"; message = "Ready to manage Exit Node routes."
                    } else if plan.effectiveFamilies.contains(.ipv4) {
                        // Preserve protocol v1 wire semantics: only report "active"
                        // when both IPv4 and IPv6 routes are installed so older
                        // v2.4 GUIs never falsely claim IPv6 coverage.
                        phase = plan.ipv6Active ? "active" : "partial"
                        if plan.ipv6Active {
                            message = "IPv4 and IPv6 routes are applied. Existing LAN routes are preserved."
                        } else if ipv6Conflict {
                            message = "IPv4 routes are applied. IPv6 hit a route conflict and was left unmanaged; existing LAN routes are preserved."
                        } else if physicalIPv6Observed == false {
                            message = "IPv4 routes are applied. No trusted physical IPv6 path was observed; existing LAN routes are preserved."
                        } else {
                            message = "IPv4 routes are applied. IPv6 is not covered and may use direct egress; existing LAN routes are preserved."
                        }
                    } else {
                        phase = plan.phase.rawValue
                        message = repairLimitIssues.first ?? plan.issues.first
                            ?? (state.0 ? "Waiting for usable network and daemon state." : "Managed routing is disabled.")
                    }
                    publish(phase: phase, message: message, daemon: daemon, tunnel: tunnel, paths: paths,
                            families: plan.effectiveFamilies, physicalIPv6Observed: physicalIPv6Observed,
                            ipv6Conflict: ipv6Conflict, tailscaleDefaultResolverObserved: tailscaleDNS,
                            dnsAdvisory: dnsAdvisory)
                    failureBackoff = 1
                    if (journal.wasManaging || !state.0) && loopNow < rapidCheckUntil {
                        schedule(after: 0.75)
                    } else if !blockedFamilies.isEmpty {
                        schedule(after: 5)
                    }
                    return true
                }
                if ProcessInfo.processInfo.systemUptime - started >= budget {
                    if !cleanupOnly {
                        publish(phase: "preparing", message: "Updating routes for the current network.",
                                daemon: daemon, tunnel: tunnel, paths: paths, families: plan.effectiveFamilies,
                                physicalIPv6Observed: paths.contains { $0.family == .ipv6 },
                                ipv6Conflict: plan.conflictedFamilies.contains(.ipv6),
                                tailscaleDefaultResolverObserved: nil, dnsAdvisory: nil)
                        schedule(after: 0.2)
                    }
                    return false
                }
                // Revalidate control & daemon generations immediately before writing pending intent or mutating.
                if !cleanupOnly && (enabledState().1 != state.1 || currentDaemonEventGeneration() != initialDaemonGen) {
                    schedule(after: 0.05)
                    return false
                }
                // Write-ahead intent lets a restarted helper reconcile a crash
                // after route(8) succeeds but before its journal is updated.
                journal.pendingAction = action
                try saveJournal()
                let applyResult = try adapter.apply(action, observed: observed)
                let outcome: RouteActionOutcome
                switch applyResult {
                case .staleSnapshot(let reason):
                    // route(8) was not executed because the live network or tunnel
                    // changed during the journal write. Clear pending intent and
                    // replan immediately on fresh observations without error backoff.
                    journal.pendingAction = nil
                    try saveJournal()
                    HelperLog.write(reason)
                    mutations += 1
                    continue
                case .outcome(let resolved):
                    outcome = resolved
                }
                if action.kind == .add && !action.managedOwnership && (outcome == .added || outcome == .failed) {
                    let key = "\(action.route.family.rawValue)|\(action.route.interface)|\(action.route.gateway ?? "")"
                    repairCounts[key, default: 0] += 1
                }
                let recorded = RouteJournalPolicy.recordOutcome(ownedRoutes: journal.ownedRoutes,
                    action: action, outcome: outcome)
                journal.ownedRoutes = recorded.ownedRoutes
                journal.pendingAction = recorded.pendingAction
                try saveJournal()
                if recorded.needsObservation {
                    if action.route.family == .ipv6 && !cleanupOnly {
                        // Back off IPv6 independently (including IPv6 repairs) so repeated
                        // IPv6 errors never starve IPv4 convergence or teardown.
                        familyBlockedUntil[.ipv6] = ProcessInfo.processInfo.systemUptime + Self.familyBackoffSeconds
                        schedule(after: 0.25)
                        return false
                    }
                    throw HelperFailure.invalid("Route update was not confirmed. Recovery will reobserve the current network before retrying.")
                }
                if action.route.family == .ipv6 { familyBlockedUntil.removeValue(forKey: .ipv6) }
                mutations += 1
            }
            if !cleanupOnly { schedule(after: 0.3) }
            return false
        } catch {
            publish(phase: "error", message: error.localizedDescription, daemon: daemon, tunnel: nil, paths: [],
                    families: [], physicalIPv6Observed: nil, ipv6Conflict: nil,
                    tailscaleDefaultResolverObserved: nil, dnsAdvisory: nil)
            if !cleanupOnly {
                let delay = failureBackoff; failureBackoff = min(30, failureBackoff * 2)
                schedule(after: delay)
            }
            return false
        }
    }

    func cleanupSynchronously() -> Bool { queue.sync { tick(cleanupOnly: true, budget: 6) } }

    func shutdown(completion: @escaping (Bool) -> Void) {
        lock.lock()
        stopping = true
        monitoringActive = false
        monitoringHandler = nil
        generation &+= 1
        scheduleToken &+= 1
        scheduledWork?.cancel()
        scheduledWork = nil
        scheduledDeadlineNanos = nil
        lock.unlock()
        adapter.executor.cancelAll()
        queue.async { completion(self.tick(cleanupOnly: true, budget: 5)) }
    }
}

private final class NetworkObserver {
    var changed: (() -> Void)?
    private var dynamicStore: SCDynamicStore?
    private var routeSource: DispatchSourceRead?
    private var running = false
    private let queue = DispatchQueue(label: "local.trayscale.routing.network", qos: .utility)

    // Filter out high-frequency ARP/NDP host-clone and lookup chatter on
    // PF_ROUTE while always waking on non-host route changes, interface/address
    // events, or unrecognized/truncated kernel messages (fail-safe).
    static func shouldWakeForRouteMessage(_ bytes: [UInt8], length: Int) -> Bool {
        guard length >= 4, bytes.count >= length else { return true }
        let version = bytes[2]
        guard version == UInt8(RTM_VERSION) else { return true }
        let msgType = Int32(bytes[3])
        switch msgType {
        case RTM_MISS, RTM_GET, RTM_GET2, RTM_LOCK, RTM_LOSING, RTM_REDIRECT,
             RTM_OLDADD, RTM_OLDDEL, RTM_RESOLVE:
            return false
        case RTM_ADD, RTM_DELETE, RTM_CHANGE:
            let hdrSize = MemoryLayout<rt_msghdr>.size
            guard length >= hdrSize else { return true }
            var hdr = rt_msghdr()
            _ = withUnsafeMutableBytes(of: &hdr) { dst in
                bytes.withUnsafeBytes { src in memcpy(dst.baseAddress!, src.baseAddress!, hdrSize) }
            }
            let ignoredFlags = RTF_HOST | RTF_WASCLONED | RTF_LLINFO
            return (hdr.rtm_flags & ignoredFlags) == 0
        default:
            return true
        }
    }

    func start() {
        queue.sync {
            guard !running else { return }
            running = true
            var context = SCDynamicStoreContext(version: 0, info: Unmanaged.passUnretained(self).toOpaque(), retain: nil, release: nil, copyDescription: nil)
            dynamicStore = SCDynamicStoreCreate(nil, "local.trayscale.routing.network" as CFString, { _, _, context in
                guard let context else { return }
                Unmanaged<NetworkObserver>.fromOpaque(context).takeUnretainedValue().changed?()
            }, &context)
            if let store = dynamicStore {
                let keys = ["State:/Network/Global/IPv4", "State:/Network/Global/IPv6", DNSObserver.tailscaleGlobalDNSKey] as CFArray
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
                    var relevant = false
                    var drained = 0
                    for _ in 0..<64 {
                        let amount = buffer.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, $0.count) }
                        if amount <= 0 { break }
                        drained += 1
                        if !relevant && NetworkObserver.shouldWakeForRouteMessage(buffer, length: amount) {
                            relevant = true
                        }
                    }
                    // If the burst hit the 64-message drain cap, wake conservatively.
                    if relevant || drained == 64 { self?.changed?() }
                }
                source.setCancelHandler { Darwin.close(fd) }
                routeSource = source; source.resume()
            }
        }
    }

    func stop() {
        queue.sync {
            guard running else { return }
            running = false
            if let store = dynamicStore { SCDynamicStoreSetDispatchQueue(store, nil) }
            routeSource?.cancel(); routeSource = nil; dynamicStore = nil
        }
    }
}

private final class PowerObserver {
    private static let messageCanSystemSleep: UInt32 = 0xE0000270
    private static let messageSystemWillSleep: UInt32 = 0xE0000280
    private static let messageSystemHasPoweredOn: UInt32 = 0xE0000300

    var onWake: (() -> Void)?
    private var rootPort: io_connect_t = 0
    private var notificationPort: IONotificationPortRef?
    private var notifier: io_object_t = 0
    private let queue = DispatchQueue(label: "local.trayscale.routing.power", qos: .utility)

    func start() {
        let context = Unmanaged.passUnretained(self).toOpaque()
        queue.sync {
            rootPort = IORegisterForSystemPower(context, &notificationPort, { refcon, _, messageType, messageArg in
                guard let refcon else { return }
                let observer = Unmanaged<PowerObserver>.fromOpaque(refcon).takeUnretainedValue()
                if messageType == PowerObserver.messageCanSystemSleep || messageType == PowerObserver.messageSystemWillSleep {
                    // IOAllowPowerChange requires the rootPort returned by IORegisterForSystemPower,
                    // never the callback's io_service_t parameter.
                    let port = observer.rootPort
                    if port != 0 {
                        let rc = IOAllowPowerChange(port, Int(bitPattern: messageArg))
                        if rc != KERN_SUCCESS {
                            HelperLog.write("IOAllowPowerChange failed (rc=\(rc)).")
                        }
                    }
                } else if messageType == PowerObserver.messageSystemHasPoweredOn {
                    observer.onWake?()
                }
            }, &notifier)
            if rootPort != 0, let port = notificationPort {
                IONotificationPortSetDispatchQueue(port, queue)
            }
        }
    }

    func stop() {
        // Serialize teardown on the callback queue so rootPort is never closed mid-callback.
        queue.sync {
            if let port = notificationPort { IONotificationPortSetDispatchQueue(port, nil) }
            if notifier != 0 { IODeregisterForSystemPower(&notifier); notifier = 0 }
            if rootPort != 0 { IOServiceClose(rootPort); rootPort = 0 }
            if let port = notificationPort { IONotificationPortDestroy(port); notificationPort = nil }
        }
    }

    deinit { stop() }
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
        // Keep the socket restricted to the configured UID (0600) inside a
        // root-owned 0755 directory; never widen to 0666.
        guard bound == 0 else {
            Darwin.close(fd); throw HelperFailure.invalid("Cannot initialize the protected helper socket.")
        }
        guard chown(RouteHelperLocation.socketPath, uid, 0) == 0,
              chmod(RouteHelperLocation.socketPath, 0o600) == 0, listen(fd, 8) == 0,
              fcntl(fd, F_SETFL, O_NONBLOCK) == 0, fcntl(fd, F_SETFD, FD_CLOEXEC) == 0 else {
            Darwin.close(fd); _ = unlink(RouteHelperLocation.socketPath)
            throw HelperFailure.invalid("Cannot initialize the protected helper socket.")
        }
        let readSource = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        readSource.setEventHandler { [weak self] in
            guard let self else { return }
            while true {
                let peer = accept(fd, nil, nil)
                if peer < 0 { break }
                // Set FD_CLOEXEC and authenticate peer credentials synchronously
                // before acquiring worker capacity or dispatching work.
                guard fcntl(peer, F_SETFD, FD_CLOEXEC) == 0 else { Darwin.close(peer); continue }
                var peerUID: uid_t = uid_t.max
                var peerGID: gid_t = gid_t.max
                guard getpeereid(peer, &peerUID, &peerGID) == 0,
                      peerUID == self.uid || peerUID == 0 else {
                    Darwin.close(peer)
                    continue
                }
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
        // Darwin accept() inherits O_NONBLOCK from the listener. This handler
        // uses bounded blocking reads, so clear that flag before receiving.
        let flags = fcntl(fd, F_GETFL)
        guard flags >= 0, fcntl(fd, F_SETFL, flags & ~O_NONBLOCK) == 0 else { return }
        var timeout = timeval(tv_sec: 2, tv_usec: 0)
        var noSignal: Int32 = 1
        guard setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size)) == 0,
              setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size)) == 0,
              setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSignal, socklen_t(MemoryLayout<Int32>.size)) == 0 else { return }
        let began = ProcessInfo.processInfo.systemUptime
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 2048)
        while ProcessInfo.processInfo.systemUptime - began < 3 {
            let amount = buffer.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, $0.count) }
            if amount < 0 && errno == EINTR { continue }
            guard amount > 0 else { return }
            data.append(contentsOf: buffer.prefix(amount))
            guard data.count <= RouteHelperLocation.maximumMessageBytes else { return }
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
                        let written = Darwin.write(fd, raw.baseAddress!.advanced(by: sent), raw.count - sent)
                        if written < 0 && errno == EINTR { continue }
                        if written <= 0 { break }
                        sent += written
                    }
                }
                return
            }
        }
    }

    func stop() { source?.cancel(); source = nil; _ = unlink(RouteHelperLocation.socketPath) }
}

private enum RIBFixtureBuilder {
    static func pad4(_ bytes: [UInt8]) -> [UInt8] {
        let step = max(4, (bytes.count + 3) & ~3)
        return bytes + [UInt8](repeating: 0, count: step - bytes.count)
    }

    static func sockaddrIn(_ octets: [UInt8]) -> [UInt8] {
        [16, UInt8(AF_INET), 0, 0] + octets + [0, 0, 0, 0, 0, 0, 0, 0]
    }

    static func sockaddrIn6(_ bytes: [UInt8], scopeID: UInt32 = 0) -> [UInt8] {
        var result: [UInt8] = [28, UInt8(AF_INET6), 0, 0, 0, 0, 0, 0] + bytes
        var scope = scopeID
        withUnsafeBytes(of: &scope) { result.append(contentsOf: $0) }
        return result
    }

    static func sockaddrLink() -> [UInt8] {
        [20, UInt8(AF_LINK), 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0]
    }

    static func record(flags: Int32, index: UInt16, dst: [UInt8]?, gw: [UInt8]?, mask: [UInt8]?) -> Data {
        var addrs: Int32 = 0
        var payload: [UInt8] = []
        if let dst { addrs |= Int32(RTA_DST); payload += pad4(dst) }
        if let gw { addrs |= Int32(RTA_GATEWAY); payload += pad4(gw) }
        if let mask { addrs |= Int32(RTA_NETMASK); payload += pad4(mask) }
        var hdr = rt_msghdr2()
        hdr.rtm_msglen = UInt16(MemoryLayout<rt_msghdr2>.size + payload.count)
        hdr.rtm_version = UInt8(RTM_VERSION)
        hdr.rtm_type = UInt8(RTM_GET2)
        hdr.rtm_index = index
        hdr.rtm_flags = flags
        hdr.rtm_addrs = addrs
        var out = Data()
        withUnsafeBytes(of: &hdr) { out.append(contentsOf: $0) }
        out.append(contentsOf: payload)
        return out
    }
}

private func helperSelfTest() throws {
    let ifMap: [UInt16: String] = [4: "en0", 12: "utun8", 14: "ppp0", 15: "utun1"]
    var rib = Data()
    // 1. Ordinary IPv4 default with zero-length mask (sa_len == 0).
    rib.append(RIBFixtureBuilder.record(flags: RTF_UP | RTF_GATEWAY | RTF_STATIC | RTF_PRCLONING, index: 4,
        dst: RIBFixtureBuilder.sockaddrIn([0, 0, 0, 0]),
        gw: RIBFixtureBuilder.sockaddrIn([192, 0, 2, 1]),
        mask: []))
    // 2. Scoped marked IPv4 default.
    rib.append(RIBFixtureBuilder.record(flags: RTF_UP | RTF_GATEWAY | RTF_STATIC | RTF_IFSCOPE | RTF_PROTO2, index: 4,
        dst: RIBFixtureBuilder.sockaddrIn([0, 0, 0, 0]),
        gw: RIBFixtureBuilder.sockaddrIn([192, 0, 2, 1]),
        mask: []))
    // 3. Truncated 0xff-family mask for 128.0.0.0/1 (sa_len == 5, byte[4] == 0x80).
    rib.append(RIBFixtureBuilder.record(flags: RTF_UP | RTF_STATIC | RTF_PROTO2, index: 12,
        dst: RIBFixtureBuilder.sockaddrIn([128, 0, 0, 0]),
        gw: RIBFixtureBuilder.sockaddrLink(),
        mask: [5, 0xff, 0, 0, 0x80]))
    // 4. RTF_GATEWAY + AF_LINK (ppp0 default).
    rib.append(RIBFixtureBuilder.record(flags: RTF_UP | RTF_GATEWAY | RTF_IFSCOPE, index: 14,
        dst: RIBFixtureBuilder.sockaddrIn([0, 0, 0, 0]),
        gw: RIBFixtureBuilder.sockaddrLink(),
        mask: []))
    // 5. RTF_HOST zero-address route must NOT be treated as 0.0.0.0/0.
    rib.append(RIBFixtureBuilder.record(flags: RTF_UP | RTF_HOST, index: 4,
        dst: RIBFixtureBuilder.sockaddrIn([0, 0, 0, 0]),
        gw: RIBFixtureBuilder.sockaddrLink(),
        mask: nil))
    // 6. RTF_BLACKHOLE in 0.0.0.0/1 slot must be preserved as unusable (not discarded).
    rib.append(RIBFixtureBuilder.record(flags: RTF_UP | RTF_STATIC | RTF_BLACKHOLE, index: 15,
        dst: RIBFixtureBuilder.sockaddrIn([0, 0, 0, 0]),
        gw: RIBFixtureBuilder.sockaddrLink(),
        mask: [5, 0xff, 0, 0, 0x80]))
    // 7. IPv6 default with KAME embedded link-local scope matching rtm_index=4 (0x00, 0x04).
    let fe80Embedded: [UInt8] = [0xfe, 0x80, 0x00, 0x04, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1]
    rib.append(RIBFixtureBuilder.record(flags: RTF_UP | RTF_GATEWAY | RTF_IFSCOPE | RTF_PROTO2, index: 4,
        dst: RIBFixtureBuilder.sockaddrIn6([UInt8](repeating: 0, count: 16)),
        gw: RIBFixtureBuilder.sockaddrIn6(fe80Embedded, scopeID: 0),
        mask: []))
    // 8. IPv6 default with contradictory embedded scope (0x00, 0x09) vs rtm_index=4 -> unusable.
    let fe80BadScope: [UInt8] = [0xfe, 0x80, 0x00, 0x09, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1]
    rib.append(RIBFixtureBuilder.record(flags: RTF_UP | RTF_GATEWAY, index: 4,
        dst: RIBFixtureBuilder.sockaddrIn6([UInt8](repeating: 0, count: 16)),
        gw: RIBFixtureBuilder.sockaddrIn6(fe80BadScope, scopeID: 0),
        mask: []))
    // 9. IPv6 8000::/1 with truncated 0xff-family mask (sa_len == 9, byte[8] == 0x80).
    var dst8000 = [UInt8](repeating: 0, count: 16); dst8000[0] = 0x80
    rib.append(RIBFixtureBuilder.record(flags: RTF_UP | RTF_STATIC | RTF_PROTO2, index: 12,
        dst: RIBFixtureBuilder.sockaddrIn6(dst8000),
        gw: RIBFixtureBuilder.sockaddrLink(),
        mask: [9, 0xff, 0, 0, 0, 0, 0, 0, 0x80]))
    // 10. RTF_GATEWAY + AF_LINK on a /1 split must be marked unusable (never impersonates -iface split).
    rib.append(RIBFixtureBuilder.record(flags: RTF_UP | RTF_GATEWAY | RTF_STATIC | RTF_PROTO2, index: 12,
        dst: RIBFixtureBuilder.sockaddrIn([0, 0, 0, 0]),
        gw: RIBFixtureBuilder.sockaddrLink(),
        mask: [5, 0xff, 0, 0, 0x80]))

    // Verify nonzero-index Data slices parse identically without trapping.
    let prefixed = Data([0xAA, 0xBB]) + rib
    let sliced = prefixed[2...]
    let parsed = try DarwinRIBReader.parse(sliced) { ifMap[$0] }
    guard parsed.count == 9 else {
        throw HelperFailure.invalid("Binary RIB fixture count mismatch: got \(parsed.count).")
    }
    guard parsed.contains(where: { $0.usable && !$0.helperMarker && $0.spec == RouteSpec(family: .ipv4, prefix: "0.0.0.0/0", gateway: "192.0.2.1", interface: "en0", scoped: false) }),
          parsed.contains(where: { $0.usable && $0.helperMarker && $0.spec == RouteSpec(family: .ipv4, prefix: "0.0.0.0/0", gateway: "192.0.2.1", interface: "en0", scoped: true) }),
          parsed.contains(where: { $0.usable && $0.helperMarker && $0.spec == RouteSpec(family: .ipv4, prefix: "128.0.0.0/1", gateway: nil, interface: "utun8", scoped: false) }),
          parsed.contains(where: { $0.usable && $0.spec == RouteSpec(family: .ipv4, prefix: "0.0.0.0/0", gateway: nil, interface: "ppp0", scoped: true) }),
          parsed.contains(where: { !$0.usable && $0.spec.prefix == "0.0.0.0/1" && $0.spec.interface == "utun1" }),
          parsed.contains(where: { !$0.usable && !$0.helperMarker && $0.spec.prefix == "0.0.0.0/1" && $0.spec.interface == "utun8" }),
          parsed.contains(where: { $0.usable && $0.helperMarker && $0.spec == RouteSpec(family: .ipv6, prefix: "::/0", gateway: "fe80::1", interface: "en0", scoped: true) }),
          parsed.contains(where: { !$0.usable && $0.spec.family == .ipv6 && $0.spec.isDefault && !$0.spec.scoped }),
          parsed.contains(where: { $0.usable && $0.helperMarker && $0.spec == RouteSpec(family: .ipv6, prefix: "8000::/1", gateway: nil, interface: "utun8", scoped: false) }) else {
        throw HelperFailure.invalid("Binary RIB fixture assertions failed.")
    }

    // A live daemon default looks like an unscoped static link#N route.
    // A different index, a missing or truncated link, and gateway, scoped,
    // blocked or helper-marked routes must never open the exception.
    var link = RIBFixtureBuilder.sockaddrLink()
    link[2] = 12
    let nativeFlags = RTF_UP | RTF_STATIC
    let directCases: [(Int32, [UInt8]?, Bool)] = [
        (nativeFlags, link, true),
        (nativeFlags, nil, false),
        (nativeFlags, [4, UInt8(AF_LINK), 12, 0], false),
        (nativeFlags, [8, UInt8(AF_LINK), 15, 0, 0, 0, 0, 0], false),
        (RTF_UP, link, false),
        (nativeFlags | RTF_GATEWAY, link, false),
        (nativeFlags | RTF_IFSCOPE, link, false),
        (nativeFlags | RTF_REJECT, link, false),
        (nativeFlags | RTF_PROTO2, link, false)
    ]
    for (flags, gateway, expected) in directCases {
        let fixture = RIBFixtureBuilder.record(flags: flags, index: 12,
            dst: RIBFixtureBuilder.sockaddrIn6([UInt8](repeating: 0, count: 16)), gw: gateway, mask: [])
        guard try DarwinRIBReader.parse(fixture, ifNameLookup: { ifMap[$0] }).first?.directIPv6Default == expected else {
            throw HelperFailure.invalid("Direct IPv6 default validation failed.")
        }
    }

    // Unresolved interface index on a scoped route must fail closed.
    var rejectedScopedUnknown = false
    do {
        let badScoped = RIBFixtureBuilder.record(flags: RTF_UP | RTF_GATEWAY | RTF_IFSCOPE, index: 99,
            dst: RIBFixtureBuilder.sockaddrIn([0, 0, 0, 0]),
            gw: RIBFixtureBuilder.sockaddrIn([192, 0, 2, 1]), mask: [])
        _ = try DarwinRIBReader.parse(badScoped) { ifMap[$0] }
    } catch { rejectedScopedUnknown = true }
    guard rejectedScopedUnknown else { throw HelperFailure.invalid("Unresolved scoped interface did not fail closed.") }

    // Malformed/truncated RIB must fail closed without trapping across all cut points.
    let truncated = Data(rib.prefix(20))
    var rejectedTruncated = false
    do { _ = try DarwinRIBReader.parse(truncated) { ifMap[$0] } } catch { rejectedTruncated = true }
    guard rejectedTruncated else { throw HelperFailure.invalid("Truncated RIB dump was not rejected.") }

    // Fuzz/bounds checks on DarwinRIBReader.parse: corrupted lengths, versions, types, and masks.
    let singleRec = RIBFixtureBuilder.record(flags: RTF_UP | RTF_GATEWAY | RTF_STATIC, index: 4,
        dst: RIBFixtureBuilder.sockaddrIn([0, 0, 0, 0]),
        gw: RIBFixtureBuilder.sockaddrIn([192, 0, 2, 1]),
        mask: [])
    for cut in 1..<singleRec.count {
        var threw = false
        do { _ = try DarwinRIBReader.parse(Data(singleRec.prefix(cut))) { ifMap[$0] } } catch { threw = true }
        guard threw else { throw HelperFailure.invalid("Truncated RIB record at byte \(cut) did not fail closed.") }
    }
    var badLenZero = Array(singleRec); badLenZero[0] = 0; badLenZero[1] = 0
    var badLenHuge = Array(singleRec); badLenHuge[0] = 0xff; badLenHuge[1] = 0xff
    var badVersion = Array(singleRec); badVersion[2] = 99
    var badType = Array(singleRec); badType[3] = 99
    var badSaLen = Array(singleRec); badSaLen[MemoryLayout<rt_msghdr2>.size] = 250
    for malformed in [badLenZero, badLenHuge, badVersion, badType, badSaLen] {
        var threw = false
        do { _ = try DarwinRIBReader.parse(Data(malformed)) { ifMap[$0] } } catch { threw = true }
        guard threw else { throw HelperFailure.invalid("Corrupted RIB binary record did not fail closed.") }
    }
    // Non-contiguous IPv4 netmask (e.g. 0xa0) must be ignored rather than misclassified as /0 or /1.
    let nonContig = RIBFixtureBuilder.record(flags: RTF_UP | RTF_STATIC, index: 12,
        dst: RIBFixtureBuilder.sockaddrIn([0, 0, 0, 0]),
        gw: RIBFixtureBuilder.sockaddrLink(),
        mask: [5, 0xff, 0, 0, 0xa0])
    guard try DarwinRIBReader.parse(nonContig, ifNameLookup: { ifMap[$0] }).isEmpty else {
        throw HelperFailure.invalid("Non-contiguous netmask was misclassified.")
    }

    // Live read-only sysctl(NET_RT_DUMP2) smoke check on this Mac.
    _ = try DarwinRIBReader.readCurrent()

    for address in ["0.0.0.0", "0.1.2.3", "127.0.0.1", "169.254.10.1", "224.0.0.1", "255.255.255.255",
                    "192.168.1.5", "172.31.0.7", "100.64.2.3", "10.0.0.9", "192.0.0.2"] {
        let usable = ["192.168.1.5", "172.31.0.7", "100.64.2.3", "10.0.0.9", "192.0.0.2"].contains(address)
        let candidate = InterfaceAddress(name: "en0", family: .ipv4, address: address, up: true)
        guard PhysicalNetwork.hasUsableAddress(on: "en0", family: .ipv4, interfaces: [candidate]) == usable else {
            throw HelperFailure.invalid("Incorrect IPv4 physical address classification for \(address).")
        }
    }
    guard IPAddress.normalize("192.168.1.1%en0", family: .ipv4) == nil,
          IPAddress.normalize("192.168.1.1\u{0}ignored", family: .ipv4) == nil else {
        throw HelperFailure.invalid("Invalid IPv4 router accepted.")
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
    for badIPv6 in ["::", "::1", "ff02::1", "::ffff:127.0.0.1", "fec0::1", "fe80::1"] {
        guard !PhysicalNetwork.usableIPv6Address(badIPv6) else {
            throw HelperFailure.invalid("Invalid physical IPv6 address accepted: \(badIPv6).")
        }
    }
    for badGW in ["::", "::1", "ff02::1", "::ffff:192.0.2.1", "fec0::1"] {
        guard !PhysicalNetwork.usableIPv6Gateway(badGW) else {
            throw HelperFailure.invalid("Invalid physical IPv6 gateway accepted: \(badGW).")
        }
    }
    guard PhysicalNetwork.usableIPv6Gateway("fe80::1"),
          PhysicalNetwork.usableIPv6Gateway("fd00::1"),
          PhysicalNetwork.usableIPv6Gateway("2606:4700::1") else {
        throw HelperFailure.invalid("Valid physical IPv6 gateway rejected.")
    }

    // PF_ROUTE message filter must suppress ARP/host/cloned chatter while waking
    // on non-host route updates, interface/address events, or truncated records.
    func routeMsg(type: Int32, flags: Int32) -> [UInt8] {
        var hdr = rt_msghdr()
        hdr.rtm_msglen = UInt16(MemoryLayout<rt_msghdr>.size)
        hdr.rtm_version = UInt8(RTM_VERSION)
        hdr.rtm_type = UInt8(type)
        hdr.rtm_flags = flags
        var out = [UInt8](repeating: 0, count: MemoryLayout<rt_msghdr>.size)
        _ = out.withUnsafeMutableBytes { dst in
            withUnsafeBytes(of: &hdr) { src in memcpy(dst.baseAddress!, src.baseAddress!, src.count) }
        }
        return out
    }
    let arpAdd = routeMsg(type: RTM_ADD, flags: RTF_UP | RTF_HOST | RTF_WASCLONED | RTF_LLINFO)
    let defaultAdd = routeMsg(type: RTM_ADD, flags: RTF_UP | RTF_GATEWAY | RTF_STATIC)
    let defaultDel = routeMsg(type: RTM_DELETE, flags: RTF_UP | RTF_GATEWAY)
    let missMsg = routeMsg(type: RTM_MISS, flags: 0)
    let ifInfoMsg = routeMsg(type: RTM_IFINFO, flags: 0)
    let newAddrMsg = routeMsg(type: RTM_NEWADDR, flags: 0)
    guard !NetworkObserver.shouldWakeForRouteMessage(arpAdd, length: arpAdd.count),
          !NetworkObserver.shouldWakeForRouteMessage(missMsg, length: missMsg.count),
          NetworkObserver.shouldWakeForRouteMessage(defaultAdd, length: defaultAdd.count),
          NetworkObserver.shouldWakeForRouteMessage(defaultDel, length: defaultDel.count),
          NetworkObserver.shouldWakeForRouteMessage(ifInfoMsg, length: ifInfoMsg.count),
          NetworkObserver.shouldWakeForRouteMessage(newAddrMsg, length: newAddrMsg.count),
          NetworkObserver.shouldWakeForRouteMessage([1, 2], length: 2) else {
        throw HelperFailure.invalid("PF_ROUTE message filter self-test failed.")
    }

    let prefsID = try JSONDecoder().decode(DaemonPreferences.self, from: Data(#"{"WantRunning":true,"ExitNodeID":"node-a"}"#.utf8))
    let peerFixtures: [(String, Bool)] = [
        (#"{"BackendState":"Running"}"#, false),
        (#"{"BackendState":"Running","Peer":{"a":{"ID":"node-a","ExitNode":true}}}"#, false),
        (#"{"BackendState":"Running","Peer":{"a":{"ID":"node-a","ExitNode":true,"AllowedIPs":["0.0.0.0/0"]}}}"#, false),
        (#"{"BackendState":"Running","Peer":{"a":{"ID":"node-a","ExitNode":true,"AllowedIPs":["0.0.0.0/0","::/0"]}}}"#, true),
        // Contradiction 1: prefs select node-a, but only node-b is marked ExitNode=true with ::/0.
        (#"{"BackendState":"Running","Peer":{"b":{"ID":"node-b","ExitNode":true,"AllowedIPs":["0.0.0.0/0","::/0"]}}}"#, false),
        // Contradiction 2: node-a has ::/0 but ExitNode=false while node-b is ExitNode=true.
        (#"{"BackendState":"Running","Peer":{"a":{"ID":"node-a","ExitNode":false,"AllowedIPs":["0.0.0.0/0","::/0"]},"b":{"ID":"node-b","ExitNode":true,"AllowedIPs":["0.0.0.0/0"]}}}"#, false)
    ]
    for (json, expected) in peerFixtures {
        guard try JSONDecoder().decode(HelperDaemonStatus.self, from: Data(json.utf8)).exitNodeAllowsIPv6(prefs: prefsID) == expected else {
            throw HelperFailure.invalid("Exit Node AllowedIPs self-test failed.")
        }
    }

    let path = PhysicalPath(family: .ipv4, gateway: "192.0.2.1", interface: "en0")
    var journal = HelperJournal(enabled: true, wasManaging: true, recoveryUntilWall: Date().timeIntervalSince1970 + 30)
    // Empty physical paths must never falsely settle recovery.
    journal.finishRecoveryIfSettled(deselectedOrStopped: true, stabilized: true, expired: false, paths: [], observed: parsed)
    guard journal.wasManaging else { throw HelperFailure.invalid("Recovery ended with empty physical paths.") }
    let v6 = PhysicalPath(family: .ipv6, gateway: "fe80::1", interface: "en0")
    let v6Only = ObservedRoute(spec: v6.defaultRoute(scoped: false), helperMarker: false, usable: true)
    journal.finishRecoveryIfSettled(deselectedOrStopped: true, stabilized: true, expired: false, paths: [v6], observed: [v6Only])
    guard journal.mayRepairDefault(now: 10, until: 45) else {
        throw HelperFailure.invalid("An IPv6-only snapshot ended recovery before IPv4 DHCP completed.")
    }
    let ambiguous = ObservedRoute(spec: path.defaultRoute(scoped: false), helperMarker: false, usable: true)
    journal.finishRecoveryIfSettled(deselectedOrStopped: true, stabilized: true, expired: false, paths: [path], observed: parsed + [ambiguous])
    guard journal.wasManaging else { throw HelperFailure.invalid("Recovery ended with ambiguous IPv4 defaults.") }
    // Unstabilized tick must retain recovery window even when default appears present.
    journal.finishRecoveryIfSettled(deselectedOrStopped: true, stabilized: false, expired: false, paths: [path], observed: parsed)
    guard journal.wasManaging else { throw HelperFailure.invalid("Recovery ended before stabilization window elapsed.") }
    journal.finishRecoveryIfSettled(deselectedOrStopped: true, stabilized: true, expired: false, paths: [path], observed: [])
    guard journal.wasManaging else { throw HelperFailure.invalid("Recovery ended with a missing default.") }
    journal.finishRecoveryIfSettled(deselectedOrStopped: true, stabilized: true, expired: false, paths: [path], observed: parsed)
    guard !journal.wasManaging && journal.recoveryUntilWall == nil,
          !journal.mayRepairDefault(now: 5, until: 45) else {
        throw HelperFailure.invalid("Stabilized observed defaults did not finish recovery.")
    }
    journal.wasManaging = true
    journal.enabled = false
    journal.finishRecoveryIfSettled(deselectedOrStopped: false, stabilized: false, expired: true, paths: [path], observed: [])
    guard !journal.wasManaging else { throw HelperFailure.invalid("Disabled recovery did not expire.") }
    guard journal.isIdle else { throw HelperFailure.invalid("Settled disabled helper is not idle.") }
    journal.ownedRoutes = [path.defaultRoute(scoped: true)]
    guard !journal.isIdle else { throw HelperFailure.invalid("Disabled helper skipped route cleanup.") }
    journal.ownedRoutes = []
    journal.pendingAction = RouteAction(kind: .add, route: path.defaultRoute(scoped: true), reason: "fixture")
    guard !journal.isIdle else { throw HelperFailure.invalid("Disabled helper skipped a pending journal action.") }

    guard HelperLog.singleLine("a\r\nb\t\u{1b}\u{2028}x", limit: 7) == "a  b   " else {
        throw HelperFailure.invalid("Log bounds or single-line sanitization failed.")
    }
    // Verify v2.4 <-> v2.6 backward compatibility of RouteHelperStatus and sequence tracking.
    let v24JSON = Data(#"{"protocolVersion":1,"enabled":true,"phase":"partial","message":"legacy","ipv4Active":true,"ipv6Active":false,"updatedAt":123}"#.utf8)
    let decodedV24 = try JSONDecoder().decode(RouteHelperStatus.self, from: v24JSON)
    guard !decodedV24.observedSinceReconcile(previousUpdate: 123, now: 124),
          !decodedV24.observedSinceReconcile(previousUpdate: 120, now: 130),
          decodedV24.observedSinceReconcile(previousUpdate: 120, now: 124),
          decodedV24.observationSequence == nil else {
        throw HelperFailure.invalid("Stale preflight snapshot was accepted.")
    }
    var sequenced = decodedV24
    sequenced.observationSequence = 7
    guard sequenced.observedSinceReconcile(previousUpdate: 123, previousSequence: 6, now: 123),
          !sequenced.observedSinceReconcile(previousUpdate: 120, previousSequence: 7, now: 123) else {
        throw HelperFailure.invalid("Monotonic observationSequence check failed.")
    }
    guard decodedV24.helperVersion == nil && decodedV24.physicalIPv6Observed == nil && decodedV24.tailscaleDefaultResolverObserved == nil else {
        throw HelperFailure.invalid("v2.4 helper status failed to decode cleanly.")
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
    // Verify fsynced atomic journal write and O_NOFOLLOW/fstat private file read.
    let journalFile = temporary.appendingPathComponent("state.json").path
    let sampleJournal = HelperJournal(enabled: true, ownedRoutes: [path.defaultRoute(scoped: true)], wasManaging: true)
    try SecureFiles.atomicWrite(try JSONEncoder().encode(sampleJournal), to: journalFile, expectedUID: geteuid(), verifyParents: false)
    guard try SecureFiles.info(journalFile).st_mode & 0o777 == 0o600 else {
        throw HelperFailure.invalid("Atomic journal write did not enforce mode 0600.")
    }
    let reloadedJournal = try SecureFiles.read(HelperJournal.self, at: journalFile, expectedUID: geteuid(), verifyParents: false)
    guard reloadedJournal == sampleJournal else {
        throw HelperFailure.invalid("Atomic journal round-trip mismatch.")
    }
    let symFile = temporary.appendingPathComponent("link.json").path
    _ = symlink(journalFile, symFile)
    var rejectedSymlink = false
    do { _ = try SecureFiles.read(HelperJournal.self, at: symFile, expectedUID: geteuid(), verifyParents: false) }
    catch { rejectedSymlink = true }
    guard rejectedSymlink else {
        throw HelperFailure.invalid("Symlink was not rejected by O_NOFOLLOW SecureFiles.read.")
    }
    // Verify daemon transient failure grace holds only when owned utun is live and within grace.
    let split = RouteSpec(family: .ipv4, prefix: "0.0.0.0/1", gateway: nil, interface: "utun4", scoped: false)
    let liveTun = [InterfaceAddress(name: "utun4", family: .ipv4, address: "100.64.0.1", up: true)]
    let downTun = [InterfaceAddress(name: "utun4", family: .ipv4, address: "100.64.0.1", up: false)]
    var hold = DaemonRouteHold()
    let deadline = hold.beginObservation(at: 100)
    guard deadline == 103,
          hold.retryDelay(now: 102.5, deadline: deadline, enabled: true, ownedRoutes: [split], interfaces: liveTun) == 0.4,
          hold.beginObservation(at: 102.9) == deadline,
          hold.retryDelay(now: 102.95, deadline: deadline, enabled: true, ownedRoutes: [split], interfaces: liveTun) == deadline - 102.95,
          hold.beginObservation(at: 103) == deadline,
          hold.retryDelay(now: 103, deadline: deadline, enabled: true, ownedRoutes: [split], interfaces: liveTun) == nil,
          hold.beginObservation(at: 104) == 107,
          hold.retryDelay(now: 104.5, deadline: 107, enabled: true, ownedRoutes: [split], interfaces: downTun) == nil,
          hold.retryDelay(now: 104.5, deadline: 107, enabled: true, ownedRoutes: [split], interfaces: []) == nil,
          hold.retryDelay(now: 104.5, deadline: 107, enabled: false, ownedRoutes: [split], interfaces: liveTun) == nil,
          hold.retryDelay(now: 104.5, deadline: 107, enabled: true, ownedRoutes: [], interfaces: liveTun) == nil,
          hold.beginObservation(at: 108) == 111 else {
        throw HelperFailure.invalid("Daemon transient failure grace check failed.")
    }
    // Queries inside a grace window are cut short at its deadline so the hold
    // stays close to the intended duration instead of grace + a full timeout.
    guard MacRoutingAdapter.daemonQueryBudget(now: 100, deadline: nil) == MacRoutingAdapter.daemonQueryMaxSeconds,
          MacRoutingAdapter.daemonQueryBudget(now: 100, deadline: 110) == MacRoutingAdapter.daemonQueryMaxSeconds,
          MacRoutingAdapter.daemonQueryBudget(now: 100, deadline: 101) == 1,
          MacRoutingAdapter.daemonQueryBudget(now: 100, deadline: 100.1) == nil,
          MacRoutingAdapter.daemonQueryBudget(now: 100, deadline: 99) == nil else {
        throw HelperFailure.invalid("Daemon query budget check failed.")
    }

    // Verify real macOS /var/run parent traversal (0775 root:daemon) succeeds for both socket locations.
    let socketDirectory = URL(fileURLWithPath: RouteHelperLocation.socketPath).deletingLastPathComponent().path
    try SecureFiles.trustedParents(of: socketDirectory)
    try SecureFiles.trustedParents(of: "/var/run/tailscaled.socket")
    print("PASS: helper protocol, binary RIB parser, IPv6 egress gating, recovery journal, logging and socket directory permissions")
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
                    let observation = try adapter.daemon(generation: { 0 })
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
            observer.changed = {
                let status = controller.snapshot()
                if status.enabled || status.phase != "disabled" { controller.schedule() }
            }
            let client = TailscaleClient(configuration: RuntimeConfiguration(tailscalePath: "/usr/bin/false", socketPath: configuration.tailscaleSocket), executor: adapter.executor)
            let watcher = TailscaleBusWatcher(client: client, executor: adapter.executor,
                requireRootPeer: true,
                beforeConnection: { try SecureFiles.validateDaemonSocket(configuration.tailscaleSocket) })
            watcher.onEvent = { event in controller.noteDaemonEvent(event) }
            watcher.onError = { _ in controller.noteDaemonStreamError() }
            // Keep both NetworkObserver (PF_ROUTE + SCDynamicStore) and the IPN
            // watcher suspended while disabled & idle so the dormant helper
            // holds zero network or daemon sockets. Serialize state convergence
            // on a dedicated queue so rapid enable/disable cannot invert order.
            let monitoringQueue = DispatchQueue(label: "local.trayscale.routing.monitor", qos: .utility)
            let syncMonitoring: (Bool) -> Void = { _ in
                monitoringQueue.async {
                    if controller.isMonitoringActive {
                        observer.start()
                        if (try? SecureFiles.validateDaemonSocket(configuration.tailscaleSocket)) != nil { watcher.start() }
                        else { watcher.stop() }
                    } else {
                        observer.stop()
                        watcher.stop()
                    }
                }
            }
            let refreshWatcherIfActive = {
                monitoringQueue.async {
                    guard controller.isMonitoringActive else { return }
                    if (try? SecureFiles.validateDaemonSocket(configuration.tailscaleSocket)) != nil { watcher.start() }
                    else { watcher.stop() }
                }
            }
            controller.onMonitoringChanged = syncMonitoring
            if controller.needsInitialMonitoring { syncMonitoring(true) }
            let power = PowerObserver()
            power.onWake = {
                monitoringQueue.async {
                    guard controller.isMonitoringActive else { return }
                    if (try? SecureFiles.validateDaemonSocket(configuration.tailscaleSocket)) != nil {
                        watcher.start()
                        watcher.reconnect()
                    } else {
                        watcher.stop()
                    }
                    controller.noteSystemWake()
                }
            }
            power.start()
            let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
            timer.schedule(deadline: .now() + 1, repeating: 15, leeway: .seconds(1))
            timer.setEventHandler { controller.schedule(); refreshWatcherIfActive() }
            timer.resume()
            var signals: [DispatchSourceSignal] = []
            for number in [SIGTERM, SIGINT] {
                signal(number, SIG_IGN)
                let source = DispatchSource.makeSignalSource(signal: number, queue: .main)
                source.setEventHandler {
                    server.stop(); power.stop(); timer.cancel()
                    controller.shutdown { clean in
                        monitoringQueue.sync { observer.stop(); watcher.stop() }
                        adapter.executor.cancelAllAndWait(timeout: 1)
                        HelperLog.write("Routing service stopped (clean=\(clean)).")
                        exit(clean ? 0 : 1)
                    }
                }
                source.resume(); signals.append(source)
            }
            controller.schedule()
            withExtendedLifetime((server, observer, power, watcher, timer, signals)) { dispatchMain() }
        } catch {
            HelperLog.write("Trayscale routing helper: " + error.localizedDescription)
            exit(1)
        }
    }
}
