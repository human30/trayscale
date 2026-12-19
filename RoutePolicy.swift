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

struct RouteSlot: Hashable {
    let family: RouteFamily
    let prefix: String
    let scopedInterface: String?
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

    var slot: RouteSlot {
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
    // Fresh RIB evidence of a single static, direct IPv6 default with a
    // matching link index. A nil gateway in a RouteSpec alone is insufficient.
    let directIPv6DefaultInterface: String?
    // CURRENT validated SystemConfiguration paths only. Cached paths must not
    // be passed here after a network transition or when no network is present.
    let physicalPaths: [PhysicalPath]
    // Usable live routes (RTF_UP, non-blackhole, non-reject).
    let existingRoutes: [RouteSpec]
    // Unusable routes occupying managed slots (e.g. BLACKHOLE, REJECT, down,
    // or unrecognized gateway). They block borrowing/activation/repair and are
    // never claimed or deleted.
    let unusableRoutes: [RouteSpec]
    let ownedRoutes: [RouteSpec]
    // Historical context may help diagnostics, but never authorizes a repair.
    let previousPhysicalPaths: [PhysicalPath]
    let repairPhysicalDefault: Bool
    // Optional per-family repair gate. nil uses `repairPhysicalDefault` for all families.
    let repairFamilies: Set<RouteFamily>?
    // Families temporarily paused by the adapter after repeated mutation failures.
    let blockedFamilies: Set<RouteFamily>

    init(enabled: Bool, daemonRunning: Bool, exitNodeSelected: Bool,
         tailscaleInterface: String?, physicalPaths: [PhysicalPath],
         existingRoutes: [RouteSpec], ownedRoutes: [RouteSpec],
         previousPhysicalPaths: [PhysicalPath] = [], repairPhysicalDefault: Bool = false,
         exitNodeAllowsIPv6: Bool = true, unusableRoutes: [RouteSpec] = [],
         repairFamilies: Set<RouteFamily>? = nil, blockedFamilies: Set<RouteFamily> = [],
         directIPv6DefaultInterface: String? = nil) {
        self.enabled = enabled
        self.daemonRunning = daemonRunning
        self.exitNodeSelected = exitNodeSelected
        self.exitNodeAllowsIPv6 = exitNodeAllowsIPv6
        self.tailscaleInterface = tailscaleInterface
        self.directIPv6DefaultInterface = directIPv6DefaultInterface
        self.physicalPaths = physicalPaths
        self.existingRoutes = existingRoutes
        self.unusableRoutes = unusableRoutes
        self.ownedRoutes = ownedRoutes
        self.previousPhysicalPaths = previousPhysicalPaths
        self.repairPhysicalDefault = repairPhysicalDefault
        self.repairFamilies = repairFamilies
        self.blockedFamilies = blockedFamilies
    }
}

struct RoutePlan {
    let phase: RoutePhase
    let readyForSelection: Bool
    // Execute ONLY the first action, then take another complete snapshot and
    // replan. No action may rely on an earlier action merely having been planned.
    let actions: [RouteAction]
    // Persist this before execution: absence/replacement releases ownership.
    let retainedOwnership: [RouteSpec]
    let borrowedRoutes: [RouteSpec]
    let desiredRoutes: [RouteSpec]
    let effectiveFamilies: [RouteFamily]
    let conflictedFamilies: [RouteFamily]
    let physicalFamilies: [RouteFamily]
    let issues: [String]

    var ipv6Active: Bool { effectiveFamilies.contains(.ipv6) }
}

enum RoutePolicy {
    static func plan(input: RoutePolicyInput) -> RoutePlan {
        // Keep the multiplicity of kernel observations until ambiguity has
        // been checked. Even identical tuples can have different owners.
        let existing = input.existingRoutes
        let unusable = input.unusableRoutes
        let usableObserved = Set(existing)
        var unusableSlots = Set(unusable.map(\.slot))
        var seenSlots = Set<RouteSlot>()
        for route in existing where !seenSlots.insert(route.slot).inserted {
            unusableSlots.insert(route.slot)
        }

        // A missing, unusable, or externally replaced route is no longer ours.
        // Restrict the ledger to the two managed route classes even when reading a journal.
        let retained = unique(input.ownedRoutes.filter {
            $0.mayBeManaged && usableObserved.contains($0) && !unusableSlots.contains($0.slot)
        })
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
        // IPv4 underlay remains the overall session prerequisite.
        let sessionCanPrepare = requested && tun != nil && paths[.ipv4] != nil
        if input.enabled {
            if !input.daemonRunning { issues.append("Waiting for the Tailscale daemon to be running.") }
            else if !input.exitNodeSelected { issues.append("Waiting for an Exit Node selection.") }
            else if tun == nil { issues.append("Waiting for the current Tailscale tunnel interface.") }
            else if paths[.ipv4] == nil { issues.append("Waiting for a current physical IPv4 gateway; stale gateways will not be restored.") }
        }

        let allowedRepairs = input.repairPhysicalDefault
            ? (input.repairFamilies ?? Set(RouteFamily.allCases)) : []
        let preflight = input.enabled && input.daemonRunning && !input.exitNodeSelected
            && !input.blockedFamilies.contains(.ipv4) && tun != nil && paths[.ipv4] != nil
        var readyForSelection = false

        func usableOccupants(_ route: RouteSpec) -> [RouteSpec] {
            existing.filter { $0.slot == route.slot }
        }

        func slotOccupied(_ route: RouteSpec) -> Bool {
            !usableOccupants(route).isEmpty || unusableSlots.contains(route.slot)
        }

        func hasForeignConflict(_ route: RouteSpec) -> Bool {
            if unusableSlots.contains(route.slot) { return true }
            return usableOccupants(route).contains { $0 != route && !owned.contains($0) }
        }

        func tunnelDefaultOccupies(_ route: RouteSpec) -> Bool {
            guard route.isDefault, !route.scoped, let tunnel = tun else { return false }
            return (existing + unusable).contains {
                $0.slot == route.slot && $0.interface == tunnel
            }
        }

        // Evaluate desired routes, repairs, conflicts, prerequisites, and
        // retirement independently per address family so IPv6 interference
        // never tears down or blocks healthy IPv4 Exit Node routing.
        var familyScopedDefaults: [RouteFamily: [RouteSpec]] = [:]
        var familySplits: [RouteFamily: [RouteSpec]] = [:]
        var familyDesired: [RouteFamily: [RouteSpec]] = [:]
        var familyRepairs: [RouteFamily: [RouteSpec]] = [:]
        var familyConflicted: [RouteFamily: Bool] = [:]
        var familyPrereqsReady: [RouteFamily: Bool] = [:]
        var familyRetire: [RouteFamily: [RouteSpec]] = [:]
        var conflictMessages: [String] = []

        for family in RouteFamily.allCases {
            let canPrepareFamily: Bool
            if family == .ipv4 {
                canPrepareFamily = sessionCanPrepare && !input.blockedFamilies.contains(.ipv4)
            } else {
                canPrepareFamily = sessionCanPrepare && paths[.ipv6] != nil
                    && input.exitNodeAllowsIPv6 && !input.blockedFamilies.contains(.ipv6)
            }

            let scopedDefaults: [RouteSpec]
            let splits: [RouteSpec]
            // Look for conflicts before allowing a selection. These prospective
            // routes must never become desired, borrowed or effective while idle.
            let checkingSelection = preflight && family == .ipv4
            if canPrepareFamily || checkingSelection, let path = paths[family], let tunnel = tun {
                scopedDefaults = [path.defaultRoute(scoped: true)]
                splits = family.splitPrefixes.map {
                    RouteSpec(family: family, prefix: $0, gateway: nil, interface: tunnel, scoped: false)
                }
            } else {
                scopedDefaults = []
                splits = []
            }
            let prospective = unique(scopedDefaults + splits)
            let desired = canPrepareFamily ? prospective : []
            let desiredSet = Set(desired)
            // On Darwin the daemon can already occupy ::/0 when a dual-stack
            // connection appears. Keep its direct route intact. Prepare the
            // scoped underlay and both splits only for the same live tunnel.
            let directDefault: RouteSpec?
            if family == .ipv6, canPrepareFamily, let tunnel = tun,
               input.directIPv6DefaultInterface == tunnel {
                let candidate = RouteSpec(family: .ipv6, prefix: "::/0", gateway: nil,
                                          interface: tunnel, scoped: false)
                let occupants = input.existingRoutes.filter { $0.slot == candidate.slot }
                directDefault = occupants == [candidate] && !unusableSlots.contains(candidate.slot) ? candidate : nil
            } else {
                directDefault = nil
            }
            let repairs: [RouteSpec]
            if directDefault == nil, allowedRepairs.contains(family), !input.blockedFamilies.contains(family),
               let path = paths[family] {
                repairs = [path.defaultRoute(scoped: false)]
            } else {
                repairs = []
            }
            let requiredNormalDefault: [RouteSpec]
            if let directDefault {
                requiredNormalDefault = [directDefault]
            } else if canPrepareFamily || checkingSelection, let path = paths[family] {
                requiredNormalDefault = [path.defaultRoute(scoped: false)]
            } else {
                requiredNormalDefault = []
            }

            let conflictTargets = unique(prospective + repairs + requiredNormalDefault).filter { hasForeignConflict($0) }
            let isConflicted = !conflictTargets.isEmpty
            if checkingSelection && !isConflicted {
                readyForSelection = requiredNormalDefault.allSatisfy { usableObserved.contains($0) }
                if !readyForSelection {
                    issues.insert("Waiting for a usable physical IPv4 default before Exit Node selection.", at: 0)
                }
            }
            for target in conflictTargets {
                if tunnelDefaultOccupies(target), let tunnel = tun {
                    conflictMessages.append(
                        "Unexpected tunnel default on \(tunnel) conflicts with \(target.family.rawValue) \(target.prefix). It will not be replaced."
                    )
                } else if unusableSlots.contains(target.slot) {
                    conflictMessages.append(
                        "An ambiguous or unusable route occupies \(target.family.rawValue) \(target.prefix)"
                            + (target.scoped ? " scoped to \(target.interface)." : ".")
                            + " It will not be replaced."
                    )
                } else {
                    conflictMessages.append(
                        "Existing unowned route conflicts with \(target.family.rawValue) \(target.prefix)"
                            + (target.scoped ? " scoped to \(target.interface)." : ".")
                            + " It will not be replaced."
                    )
                }
            }

            // The normal default and the scoped physical path must both be
            // observed even if automatic repair is paused by a retry cap.
            let prereqs = unique(scopedDefaults + repairs + requiredNormalDefault)
            let prereqsReady = canPrepareFamily && !isConflicted && prereqs.allSatisfy { route in
                usableObserved.contains(route) && !unusableSlots.contains(route.slot)
                    && usableOccupants(route).allSatisfy { $0 == route }
            }
            let retire = retained.filter { $0.family == family && !desiredSet.contains($0) }

            familyScopedDefaults[family] = scopedDefaults
            familySplits[family] = splits
            familyDesired[family] = desired
            familyRepairs[family] = repairs
            familyConflicted[family] = isConflicted
            familyPrereqsReady[family] = prereqsReady
            familyRetire[family] = retire
        }

        if sessionCanPrepare {
            if !input.exitNodeAllowsIPv6 {
                issues.append("IPv4 only: the selected Exit Node does not advertise ::/0.")
            } else if paths[.ipv6] == nil {
                issues.append("IPv4 only: no current trusted physical IPv6 gateway is available.")
            }
        }
        issues = conflictMessages + issues

        // Action ordering runs IPv4 (repair -> teardown -> activation) completely
        // ahead of IPv6 so IPv6 repair or cleanup failures can never starve IPv4.
        var actions: [RouteAction] = []
        for family in RouteFamily.allCases {
            for repair in familyRepairs[family] ?? [] where !slotOccupied(repair) {
                actions.append(RouteAction(kind: .add, route: repair,
                                           reason: "Repair a missing physical default from the current SystemConfiguration path.",
                                           managedOwnership: false))
            }
            let desired = familyDesired[family] ?? []
            let scopedDefaults = familyScopedDefaults[family] ?? []
            let splits = familySplits[family] ?? []
            let isConflicted = familyConflicted[family] ?? false
            let prereqsReady = familyPrereqsReady[family] ?? false
            let retire = familyRetire[family] ?? []
            let retireSet = Set(retire)
            let suspended = desired.isEmpty || !prereqsReady || isConflicted

            let splitDeletes = retained.filter {
                $0.family == family && $0.isSplit && (suspended || retireSet.contains($0))
            }
            let otherDeletes = retire.filter { !$0.isSplit }

            actions += unique(splitDeletes).map {
                RouteAction(kind: .delete, route: $0,
                            reason: suspended ? "Suspend owned split routing until the current physical path is ready."
                                : "Remove an owned route for the previous tunnel.")
            }
            actions += unique(otherDeletes).map {
                RouteAction(kind: .delete, route: $0, reason: "Remove an owned route for the previous physical path.")
            }

            if !desired.isEmpty && !isConflicted {
                for route in scopedDefaults where !slotOccupied(route) {
                    actions.append(RouteAction(kind: .add, route: route,
                                               reason: "Prepare an interface-scoped physical default before split routing."))
                }
                if prereqsReady && retire.isEmpty {
                    for route in splits where !slotOccupied(route) {
                        actions.append(RouteAction(kind: .add, route: route,
                                                   reason: "Route this address-family half through the current Tailscale interface."))
                    }
                }
            }
        }

        let allDesired = unique((familyDesired[.ipv4] ?? []) + (familyDesired[.ipv6] ?? []))
        let borrowed = allDesired.filter {
            usableObserved.contains($0) && !owned.contains($0) && !unusableSlots.contains($0.slot)
        }
        let effective = RouteFamily.allCases.filter { family in
            let prereqsReady = familyPrereqsReady[family] ?? false
            let isConflicted = familyConflicted[family] ?? false
            let retire = familyRetire[family] ?? []
            let splits = familySplits[family] ?? []
            return prereqsReady && !isConflicted && retire.isEmpty
                && splits.count == 2
                && splits.allSatisfy { usableObserved.contains($0) && !unusableSlots.contains($0.slot) }
        }
        let conflictedFamilies = RouteFamily.allCases.filter { familyConflicted[$0] == true }
        let physicalFamilies = RouteFamily.allCases.filter { paths[$0] != nil }

        let ipv4Conflict = familyConflicted[.ipv4] == true
        let ipv6Conflict = familyConflicted[.ipv6] == true
        let phase: RoutePhase
        if ipv4Conflict {
            phase = .conflict
        } else if !input.enabled {
            phase = actions.isEmpty ? .disabled : .waiting
        } else if !sessionCanPrepare {
            phase = ipv6Conflict && actions.isEmpty ? .conflict : .waiting
        } else if effective.contains(.ipv4) {
            let ipv4Pending = actions.contains { $0.route.family == .ipv4 }
            phase = (!ipv4Pending && actions.isEmpty) ? .active : .degraded
        } else {
            phase = .degraded
        }

        return RoutePlan(phase: phase, readyForSelection: readyForSelection && actions.isEmpty,
                         actions: actions, retainedOwnership: retained,
                         borrowedRoutes: borrowed, desiredRoutes: allDesired,
                         effectiveFamilies: effective, conflictedFamilies: conflictedFamilies,
                         physicalFamilies: physicalFamilies, issues: issues)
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

// The OS adapter supplies the marker and usability separately from the route
// tuple. A marker alone is not ownership: only a prior durable ledger entry or
// a saved managed add intent can authorize recovery of an exact marked usable route.
struct RouteObservation: Hashable, Codable {
    let route: RouteSpec
    let helperMarker: Bool
    let usable: Bool

    init(route: RouteSpec, helperMarker: Bool, usable: Bool = true) {
        self.route = route
        self.helperMarker = helperMarker
        self.usable = usable
    }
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
            let slotOccupants = observations.filter { $0.route.slot == route.slot }
            // Ambiguous duplicate tuples or any unusable/unmarked route in the
            // same slot do not grant deletion authority over another writer's route.
            return !matches.isEmpty && matches.count == 1
                && slotOccupants.count == 1
                && matches.allSatisfy { $0.helperMarker && $0.usable }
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
