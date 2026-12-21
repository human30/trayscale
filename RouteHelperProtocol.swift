import Foundation

// Shared, bounded protocol. Requests contain no commands, filesystem paths,
// gateways, or route prefixes. The root helper discovers those independently.
enum RouteHelperAction: String, Codable {
    case status, enable, disable, reconcile
}

struct RouteHelperRequest: Codable {
    var version: Int = 1
    let action: RouteHelperAction

    init(action: RouteHelperAction) { self.action = action }
}

struct RouteHelperStatus: Codable {
    var protocolVersion: Int = 1
    var enabled: Bool = false
    var phase: String = "disabled"
    var message: String = "Managed routing is disabled."
    var helperVersion: String? = nil
    var daemonVersion: String?
    var tunnelInterface: String?
    var physicalInterface: String?
    var ipv4Active: Bool = false
    var ipv6Active: Bool = false
    var physicalIPv6Observed: Bool? = nil
    var ipv6Conflict: Bool? = nil
    var tailscaleDefaultResolverObserved: Bool? = nil
    var dnsAdvisory: String? = nil
    var observationSequence: UInt64? = nil
    var updatedAt: TimeInterval = Date().timeIntervalSince1970

    // A reconcile reply acknowledges the request with the *previous* snapshot.
    // Accept a subsequent observation only, even if the old one was recent.
    func observedSinceReconcile(previousUpdate: TimeInterval, now: TimeInterval) -> Bool {
        observedSinceReconcile(previousUpdate: previousUpdate, previousSequence: nil, now: now)
    }

    func observedSinceReconcile(previousUpdate: TimeInterval, previousSequence: UInt64?, now: TimeInterval) -> Bool {
        let age = now - updatedAt
        guard age >= -1 && age <= 5 else { return false }
        if let seq = observationSequence, let prevSeq = previousSequence {
            return seq != prevSeq
        }
        return updatedAt != previousUpdate
    }
}

struct RouteHelperResponse: Codable {
    var version: Int = 1
    let ok: Bool
    let status: RouteHelperStatus?
    let error: String?

    init(ok: Bool, status: RouteHelperStatus? = nil, error: String? = nil) {
        self.ok = ok
        self.status = status
        self.error = error
    }
}

enum RouteHelperLocation {
    // Independent version for the privileged routing helper. Bump only when
    // helper, route policy, or protocol behavior changes so UI-only app
    // releases do not require reinstalling the root service.
    static let helperVersion = "2.7.0"
    static let socketPath = "/var/run/trayscale-routing/control.sock"
    static let configPath = "/Library/Application Support/TrayscaleRouting/config.json"
    static let statePath = "/Library/Application Support/TrayscaleRouting/state.json"
    static let maximumMessageBytes = 64 * 1024
    static let helperLabel = "local.trayscale.routing"
}
