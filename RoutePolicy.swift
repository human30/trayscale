import Foundation

// This file deliberately has no process, socket, privilege, or persistence code.
// The helper supplies a fresh, validated OS snapshot and executes at most one
// action before observing the OS again. A plan is not evidence of a mutation.

enum RouteFamily: String, Codable, CaseIterable, Hashable {
    case ipv4
    case ipv6

    var defaultPrefix: String { self == .ipv4 ? "0.0.0.0/0" : "::/0" }
    var splitPrefixes: [String] {
        self == .ipv4 ? ["0.0.0.0/1", "128.0.0.0/1"] : ["::/1", "8000::/1"]
    }
}

struct RouteSpec: Hashable, Codable {
    let family: RouteFamily
    let prefix: String
    // nil means an interface route. The adapter must canonicalize IP addresses
    // with inet_pton/inet_ntop and represent IPv6 scope in `interface` consistently.
    let gateway: String?
    let interface: String
    let scoped: Bool

    init(family: RouteFamily, prefix: String, gateway: String?, interface: String, scoped: Bool) {
        self.family = family
        self.prefix = Self.canonicalPrefix(prefix, family: family)
        self.gateway = gateway
        self.interface = interface
        self.scoped = scoped
    }

    private enum CodingKeys: String, CodingKey { case family, prefix, gateway, interface, scoped }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        self.init(family: try values.decode(RouteFamily.self, forKey: .family),
                  prefix: try values.decode(String.self, forKey: .prefix),
                  gateway: try values.decodeIfPresent(String.self, forKey: .gateway),
                  interface: try values.decode(String.self, forKey: .interface),
                  scoped: try values.decode(Bool.self, forKey: .scoped))
    }

    var isDefault: Bool { prefix == family.defaultPrefix }
    var isSplit: Bool { !scoped && gateway == nil && family.splitPrefixes.contains(prefix) }

    // Ordinary unscoped defaults are never cleanup-owned, including defaults
    // that this helper repaired. They belong to the OS's normal network path.
    var mayBeManaged: Bool {
        isSplit || (isDefault && scoped && gateway != nil)
    }

    fileprivate var slot: RouteSlot {
        RouteSlot(family: family, prefix: prefix, scopedInterface: scoped ? interface : nil)
    }

    fileprivate var sortKey: String {
        [family.rawValue, prefix, scoped ? "1" : "0", interface, gateway ?? ""].joined(separator: "|")
    }

    private static func canonicalPrefix(_ value: String, family: RouteFamily) -> String {
        let prefix = value.lowercased()
        if prefix == "default" { return family.defaultPrefix }
        switch family {
        case .ipv4:
            if ["0", "0/0", "0.0.0.0", "0.0.0.0/0"].contains(prefix) { return "0.0.0.0/0" }
            if ["0/1", "0.0/1", "0.0.0/1", "0.0.0.0/1"].contains(prefix) { return "0.0.0.0/1" }
            if ["128/1", "128.0/1", "128.0.0/1", "128.0.0.0/1"].contains(prefix) { return "128.0.0.0/1" }
        case .ipv6:
            if ["::", "::/0", "0::/0", "0:0:0:0:0:0:0:0/0"].contains(prefix) { return "::/0" }
            if ["::/1", "0::/1", "0:0:0:0:0:0:0:0/1"].contains(prefix) { return "::/1" }
            if ["8000::/1", "8000:0:0:0:0:0:0:0/1"].contains(prefix) { return "8000::/1" }
        }
        // Other OS routes remain observable but never become desired routes.
        return prefix
    }
}

private struct RouteSlot: Hashable {
    let family: RouteFamily
    let prefix: String
    let scopedInterface: String?
}

struct PhysicalPath: Hashable, Codable {
    let family: RouteFamily
    let gateway: String
    let interface: String

    init(family: RouteFamily, gateway: String, interface: String) {
        self.family = family
        self.gateway = gateway
        self.interface = interface
    }

    func defaultRoute(scoped: Bool) -> RouteSpec {
        RouteSpec(family: family, prefix: family.defaultPrefix, gateway: gateway,
                  interface: interface, scoped: scoped)
    }
}

enum RoutePhase: String, Codable {
    case disabled
    case waiting
    case active
    case degraded
    case conflict
}

enum RouteActionKind: String, Codable { case add, delete }

struct RouteAction: Equatable, Codable {
    let kind: RouteActionKind
    let route: RouteSpec
    let reason: String
    let managedOwnership: Bool

    init(kind: RouteActionKind, route: RouteSpec, reason: String, managedOwnership: Bool = true) {
        self.kind = kind
        self.route = route
        self.reason = reason
        self.managedOwnership = managedOwnership
    }
}

enum RouteActionOutcome: String, Codable {
    case added
    case deleted
    case alreadyPresent
    case notFound
    case failed
}

struct RoutePolicyInput {
    let enabled: Bool
    let daemonRunning: Bool
    let exitNodeSelected: Bool
    let exitNodeAllowsIPv6: Bool
    let tailscaleInterface: String?
    // CURRENT validated SystemConfiguration paths only. Cached paths must not
    // be passed here after a network transition or when no network is present.
    let physicalPaths: [PhysicalPath]
    let existingRoutes: [RouteSpec]
    let ownedRoutes: [RouteSpec]
    // Historical context may help diagnostics, but never authorizes a repair.
    let previousPhysicalPaths: [PhysicalPath]
    let repairPhysicalDefault: Bool

    init(enabled: Bool, daemonRunning: Bool, exitNodeSelected: Bool,
         tailscaleInterface: String?, physicalPaths: [PhysicalPath],
         existingRoutes: [RouteSpec], ownedRoutes: [RouteSpec],
         previousPhysicalPaths: [PhysicalPath] = [], repairPhysicalDefault: Bool = false,
         exitNodeAllowsIPv6: Bool = true) {
        self.enabled = enabled
        self.daemonRunning = daemonRunning
        self.exitNodeSelected = exitNodeSelected
        self.exitNodeAllowsIPv6 = exitNodeAllowsIPv6
        self.tailscaleInterface = tailscaleInterface
        self.physicalPaths = physicalPaths
        self.existingRoutes = existingRoutes
        self.ownedRoutes = ownedRoutes
        self.previousPhysicalPaths = previousPhysicalPaths
        self.repairPhysicalDefault = repairPhysicalDefault
    }
}

struct RoutePlan {
    let phase: RoutePhase
    // Execute ONLY the first action, then take another complete snapshot and
    // replan. No action may rely on an earlier action merely having been planned.
    let actions: [RouteAction]
    // Persist this before execution: absence/replacement releases ownership.
    let retainedOwnership: [RouteSpec]
    let borrowedRoutes: [RouteSpec]
    let desiredRoutes: [RouteSpec]
    let effectiveFamilies: [RouteFamily]
    let issues: [String]

    var ipv6Active: Bool { effectiveFamilies.contains(.ipv6) }
}

enum RoutePolicy {
    static func plan(input: RoutePolicyInput) -> RoutePlan {
        let existing = unique(input.existingRoutes)
        let observed = Set(existing)
        // A missing or externally replaced route is no longer ours. Restrict
        // the ledger to the two managed route classes even when reading a journal.
        let retained = unique(input.ownedRoutes.filter { $0.mayBeManaged && observed.contains($0) })
        let owned = Set(retained)
        var issues: [String] = []
        var paths: [RouteFamily: PhysicalPath] = [:]

        for family in RouteFamily.allCases {
            let candidates = Array(Set(input.physicalPaths.filter { $0.family == family }))
            if candidates.count > 1 {
                issues.append("Ambiguous current \(family.rawValue) physical path; no cached gateway will be restored.")
                continue
            }
            if let path = candidates.first {
                guard validInterface(path.interface), !path.gateway.isEmpty,
                      path.gateway.rangeOfCharacter(from: .whitespacesAndNewlines) == nil,
                      path.interface != input.tailscaleInterface,
                      !path.interface.hasPrefix("utun"), path.interface != "lo0" else {
                    issues.append("Current \(family.rawValue) physical path is not usable.")
                    continue
                }
                paths[family] = path
            }
        }

        let tun = input.tailscaleInterface.flatMap { validTailscaleInterface($0) ? $0 : nil }
        let requested = input.enabled && input.daemonRunning && input.exitNodeSelected
        let canPrepare = requested && tun != nil && paths[.ipv4] != nil
        if input.enabled {
            if !input.daemonRunning { issues.append("Waiting for the Tailscale daemon to be running.") }
            else if !input.exitNodeSelected { issues.append("Waiting for an Exit Node selection.") }
            else if tun == nil { issues.append("Waiting for the current Tailscale tunnel interface.") }
            else if paths[.ipv4] == nil { issues.append("Waiting for a current physical IPv4 gateway; stale gateways will not be restored.") }
        }

        let orderedPaths = RouteFamily.allCases.compactMap { paths[$0] }
        let exitPaths = orderedPaths.filter { $0.family == .ipv4 || input.exitNodeAllowsIPv6 }
        let scopedDefaults = canPrepare ? exitPaths.map { $0.defaultRoute(scoped: true) } : []
        let splits: [RouteSpec]
        if canPrepare, let tunnel = tun {
            splits = exitPaths.flatMap { path in
                path.family.splitPrefixes.map {
                    RouteSpec(family: path.family, prefix: $0, gateway: nil, interface: tunnel, scoped: false)
                }
            }
            if !input.exitNodeAllowsIPv6 {
                issues.append("IPv4 only: the selected Exit Node does not advertise ::/0.")
            } else if paths[.ipv6] == nil {
                issues.append("IPv4 only: no current trusted physical IPv6 gateway is available.")
            }
        } else { splits = [] }
        let desired = unique(scopedDefaults + splits)
        let desiredSet = Set(desired)
        let repairs = input.repairPhysicalDefault ? orderedPaths.map { $0.defaultRoute(scoped: false) } : []

        func occupants(_ route: RouteSpec) -> [RouteSpec] {
            existing.filter { $0.slot == route.slot }
        }

        func foreignConflicts(_ route: RouteSpec) -> [RouteSpec] {
            occupants(route).filter { $0 != route && !owned.contains($0) }
        }

        let conflictTargets = unique(desired + repairs).filter { !foreignConflicts($0).isEmpty }
        issues = conflictTargets.map { target in
            "Existing unowned route conflicts with \(target.family.rawValue) \(target.prefix)"
                + (target.scoped ? " scoped to \(target.interface)." : ".")
                + " It will not be replaced."
        } + issues
        let hasConflict = !conflictTargets.isEmpty

        // The physical defaults must be observed, not just successfully planned,
        // before either half-default is enabled. A global repair is optional,
        // and is never later removed by this helper.
        let prerequisites = scopedDefaults + repairs
        let prerequisitesReady = canPrepare && prerequisites.allSatisfy { route in
            observed.contains(route) && occupants(route).allSatisfy { $0 == route }
        }
        let retire = retained.filter { !desiredSet.contains($0) }
        let retireSet = Set(retire)
        let suspended = !canPrepare || !prerequisitesReady || hasConflict
        let splitDeletes = retained.filter { $0.isSplit && (suspended || retireSet.contains($0)) }
        let otherDeletes = retire.filter { !$0.isSplit }
        // Restore an empty ordinary default slot while the more-specific halves
        // still carry traffic. A foreign default occupies the slot and stays put.
        var actions = repairs.filter { occupants($0).isEmpty }.map {
            RouteAction(kind: .add, route: $0,
                        reason: "Repair a missing physical default from the current SystemConfiguration path.",
                        managedOwnership: false)
        }
        actions += unique(splitDeletes).map {
            RouteAction(kind: .delete, route: $0,
                        reason: suspended ? "Suspend owned split routing until the current physical path is ready."
                            : "Remove an owned route for the previous tunnel.")
        }
        actions += unique(otherDeletes).map {
            RouteAction(kind: .delete, route: $0, reason: "Remove an owned route for the previous physical path.")
        }

        if canPrepare && !hasConflict {
            for route in scopedDefaults where occupants(route).isEmpty {
                actions.append(RouteAction(kind: .add, route: route,
                                           reason: "Prepare an interface-scoped physical default before split routing."))
            }
            // Retire stale owned routes first, including those occupying the
            // desired split slot with an old utun interface. Replan after delete.
            if prerequisitesReady && retire.isEmpty {
                for route in splits where occupants(route).isEmpty {
                    actions.append(RouteAction(kind: .add, route: route,
                                               reason: "Route this address-family half through the current Tailscale interface."))
                }
            }
        }

        let borrowed = desired.filter { observed.contains($0) && !owned.contains($0) }
        let effective: [RouteFamily]
        if prerequisitesReady && !hasConflict && retire.isEmpty {
            effective = RouteFamily.allCases.filter { family in
                let familySplits = splits.filter { $0.family == family }
                return familySplits.count == 2 && familySplits.allSatisfy { observed.contains($0) }
            }
        } else { effective = [] }

        let phase: RoutePhase
        if hasConflict { phase = .conflict }
        else if !input.enabled { phase = actions.isEmpty ? .disabled : .waiting }
        else if !canPrepare { phase = .waiting }
        else if actions.isEmpty && effective.contains(.ipv4) { phase = .active }
        else { phase = .degraded }

        return RoutePlan(phase: phase, actions: actions, retainedOwnership: retained,
                         borrowedRoutes: borrowed, desiredRoutes: desired,
                         effectiveFamilies: effective, issues: issues)
    }

    // Call only after observing the actual syscall/command outcome. `alreadyPresent`
    // is deliberately distinct from `added`: a race winner's route is borrowed.
    static func updatedOwnership(current: [RouteSpec], action: RouteAction,
                                 outcome: RouteActionOutcome) -> [RouteSpec] {
        var routes = Set(current.filter { $0.mayBeManaged })
        switch (action.kind, outcome) {
        case (.add, .added):
            if action.managedOwnership && action.route.mayBeManaged { routes.insert(action.route) }
        case (.delete, .deleted), (.delete, .notFound):
            routes.remove(action.route)
        default: break
        }
        return unique(Array(routes))
    }

    private static func unique(_ routes: [RouteSpec]) -> [RouteSpec] {
        Array(Set(routes)).sorted { $0.sortKey < $1.sortKey }
    }

    private static func validInterface(_ name: String) -> Bool {
        !name.isEmpty && name.utf8.count <= 15 && name.utf8.allSatisfy {
            ($0 >= 65 && $0 <= 90) || ($0 >= 97 && $0 <= 122) || ($0 >= 48 && $0 <= 57)
                || $0 == 95 || $0 == 45 || $0 == 46
        }
    }

    private static func validTailscaleInterface(_ name: String) -> Bool {
        let suffix = name.dropFirst(4)
        return validInterface(name) && name.hasPrefix("utun") && !suffix.isEmpty
            && suffix.utf8.allSatisfy { $0 >= 48 && $0 <= 57 }
    }
}

// The OS adapter supplies the marker separately from the route tuple. A marker
// alone is not ownership: only a prior durable ledger entry or a saved managed
// add intent can authorize recovery of an exact marked route. The adapter must
// serialize helper instances and validate the root-owned journal independently.
struct RouteObservation: Hashable, Codable {
    let route: RouteSpec
    let helperMarker: Bool
}

struct RouteJournalUpdate: Equatable, Codable {
    let ownedRoutes: [RouteSpec]
    let pendingAction: RouteAction?
    // No further mutation should begin while an uncertain action still needs
    // an OS observation. This is independent of routine reobservation after each
    // successful operation, which RoutePolicy also requires.
    let needsObservation: Bool
}

enum RouteJournalPolicy {
    // A failed subprocess may have completed the kernel mutation before its
    // response timed out or it was cancelled. Retain durable intent until an
    // actual snapshot resolves the uncertainty; never turn failure into success.
    static func recordOutcome(ownedRoutes: [RouteSpec], action: RouteAction,
                              outcome: RouteActionOutcome) -> RouteJournalUpdate {
        let acknowledged: Bool
        switch (action.kind, outcome) {
        case (.add, .added), (.add, .alreadyPresent), (.delete, .deleted), (.delete, .notFound):
            acknowledged = true
        default:
            acknowledged = false
        }
        if acknowledged {
            return RouteJournalUpdate(ownedRoutes: RoutePolicy.updatedOwnership(current: ownedRoutes,
                action: action, outcome: outcome), pendingAction: nil, needsObservation: false)
        }
        return RouteJournalUpdate(ownedRoutes: managedUnique(ownedRoutes),
                                  pendingAction: action, needsObservation: true)
    }

    // nil means the query failed or no complete snapshot is available. An empty
    // array is a successful observation of no relevant routes; these must not be
    // confused or a transient query failure would erase crash recovery intent.
    static func recover(ownedRoutes: [RouteSpec], pendingAction: RouteAction?,
                        observations: [RouteObservation]?) -> RouteJournalUpdate {
        guard let observations else {
            return RouteJournalUpdate(ownedRoutes: managedUnique(ownedRoutes),
                                      pendingAction: pendingAction, needsObservation: true)
        }
        func markedExact(_ route: RouteSpec) -> Bool {
            let matches = observations.filter { $0.route == route }
            // Ambiguous duplicate tuples, one of which is unmarked, do not grant
            // deletion authority over another tool's indistinguishable route.
            return !matches.isEmpty && matches.allSatisfy { $0.helperMarker }
        }
        var retained = managedUnique(ownedRoutes).filter { markedExact($0) }
        if let pending = pendingAction, pending.kind == .add,
           pending.managedOwnership, pending.route.mayBeManaged, markedExact(pending.route) {
            retained.append(pending.route)
        }
        // An observed absent add was never applied (or is already gone); an
        // unmarked exact add is borrowed. An absent delete is already complete,
        // while an exact marked route remains owned for a fresh policy retry.
        return RouteJournalUpdate(ownedRoutes: managedUnique(retained),
                                  pendingAction: nil, needsObservation: false)
    }

    private static func managedUnique(_ routes: [RouteSpec]) -> [RouteSpec] {
        Array(Set(routes.filter { $0.mayBeManaged })).sorted { $0.sortKey < $1.sortKey }
    }
}
