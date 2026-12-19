import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

@main
struct RoutePolicyTests {
    static var failures = 0
    static let lan = PhysicalPath(family: .ipv4, gateway: "192.0.2.1", interface: "en0")
    static let lan6 = PhysicalPath(family: .ipv6, gateway: "fe80::1", interface: "en0")
    static let tun = "utun4"

    static func expect(_ condition: @autoclosure () -> Bool, _ message: String) {
        if condition() { print("PASS: \(message)") }
        else { failures += 1; print("FAIL: \(message)") }
    }

    static func halves(_ family: RouteFamily = .ipv4, _ interface: String = RoutePolicyTests.tun) -> [RouteSpec] {
        let prefixes = family == .ipv4 ? ["0.0.0.0/1", "128.0.0.0/1"] : ["::/1", "8000::/1"]
        return prefixes.map { RouteSpec(family: family, prefix: $0, gateway: nil, interface: interface, scoped: false) }
    }

    // A deterministic fake kernel. Mutations happen only when a test explicitly
    // reports success, then the entire state is reobserved for the next plan.
    struct Harness {
        var enabled = true
        var running = true
        var selected = true
        var exitNodeAllowsIPv6 = true
        var tunnel: String? = RoutePolicyTests.tun
        var directIPv6DefaultInterface: String?
        var paths = [RoutePolicyTests.lan]
        var previous: [PhysicalPath] = []
        var repair = true
        var routes: [RouteSpec] = [RoutePolicyTests.lan.defaultRoute(scoped: false)]
        var unusable: [RouteSpec] = []
        var owned: [RouteSpec] = []
        var repairFamilies: Set<RouteFamily>? = nil
        var blockedFamilies: Set<RouteFamily> = []

        func plan() -> RoutePlan {
            RoutePolicy.plan(input: RoutePolicyInput(enabled: enabled, daemonRunning: running,
                exitNodeSelected: selected, tailscaleInterface: tunnel, physicalPaths: paths,
                existingRoutes: routes, ownedRoutes: owned, previousPhysicalPaths: previous,
                repairPhysicalDefault: repair, exitNodeAllowsIPv6: exitNodeAllowsIPv6,
                unusableRoutes: unusable, repairFamilies: repairFamilies, blockedFamilies: blockedFamilies,
                directIPv6DefaultInterface: directIPv6DefaultInterface))
        }

        mutating func settle() -> [RouteAction] {
            var history: [RouteAction] = []
            for _ in 0..<64 {
                let next = plan()
                owned = next.retainedOwnership
                guard let action = next.actions.first else { return history }
                history.append(action)
                let outcome: RouteActionOutcome
                switch action.kind {
                case .add:
                    if routes.contains(action.route) { outcome = .alreadyPresent }
                    else { routes.append(action.route); outcome = .added }
                case .delete:
                    if routes.contains(action.route) {
                        routes.removeAll { $0 == action.route }
                        outcome = .deleted
                    } else { outcome = .notFound }
                }
                owned = RoutePolicy.updatedOwnership(current: owned, action: action, outcome: outcome)
            }
            RoutePolicyTests.failures += 1
            print("FAIL: reconciliation failed to converge within a bounded number of snapshots")
            return history
        }
    }

    static func main() throws {
        testInitialActivationAndIdempotence()
        testSelectionPreflight()
        testIPv4RouteCombinations()
        testDualStackAndIPv4Only()
        testIPv4OnlyExitNode()
        testBorrowedRoutes()
        testPartialBorrowing()
        testRepairDeletedDefault()
        testExitClearTeardownOrder()
        testRepairRequiresExplicitGate()
        testConflictingDefault()
        testConflictingScopedDefault()
        testConflictingSplit()
        testPhysicalPathChange()
        testTunnelReplacement()
        testNoNetworkAndDaemonStop()
        testExternalReplacementReleasesOwnership()
        testOutcomeAccounting()
        try testRestartCleanup()
        try testCanonicalizationAndJournalGuard()
        testAmbiguousPaths()
        try testJournalObservationRecovery()
        testIPv6ConflictPreservesIPv4()
        testDualStackHandoffWithDirectTunnelDefault()
        testIPv6ScopedLossAndBlockedBackoffPreserveIPv4()
        testUnusableSlotBlocksBorrowAndOwnership()
        testChaosInvariants()
        print("\n\(failures == 0 ? "All route policy checks passed." : "\(failures) route policy checks failed.")")
        exit(failures == 0 ? 0 : 1)
    }

    static func testIPv4RouteCombinations() {
        // Exercise all four IPv4 slots both before and after selection.
        // No ledger entry in this matrix authorizes deleting a route.
        let expected = [lan.defaultRoute(scoped: false), lan.defaultRoute(scoped: true)] + halves()
        var failuresByState = [Int]()
        for mask in 0..<625 {
            var state = Harness()
            state.repair = false
            state.routes = []
            var value = mask
            var slots = [Int]()
            for route in expected {
                let kind = value % 5
                slots.append(kind)
                value /= 5
                switch kind {
                case 0: break // absent
                case 1: state.routes.append(route)
                case 2: state.unusable.append(route)
                case 3: state.routes += [route, route]
                default:
                    state.routes.append(RouteSpec(family: .ipv4, prefix: route.prefix,
                        gateway: route.isDefault ? "192.0.2.9" : nil,
                        interface: route.isDefault ? route.interface : "utun9", scoped: route.scoped))
                }
            }
            let conflict = slots.contains { $0 >= 2 }
            let active = state.plan()
            state.selected = false
            let idle = state.plan()
            if !idle.actions.isEmpty || idle.readyForSelection != (!conflict && slots[0] == 1)
                || active.conflictedFamilies.contains(.ipv4) != conflict
                || active.effectiveFamilies.contains(.ipv4) != slots.allSatisfy({ $0 == 1 })
                || active.actions.contains(where: { $0.kind != .add || conflict ||
                    ($0.route.isSplit && (slots[0] != 1 || slots[1] != 1)) }) {
                failuresByState.append(mask)
            }
        }
        expect(failuresByState.isEmpty,
               "625 IPv4 route combinations, idle and selected, failed \(failuresByState.count) masks \(failuresByState.prefix(4))")
    }

    static func testSelectionPreflight() {
        var idle = Harness()
        idle.selected = false
        idle.repair = false
        let clean = idle.plan()
        expect(clean.readyForSelection && clean.actions.isEmpty && clean.desiredRoutes.isEmpty && clean.effectiveFamilies.isEmpty,
               "preflight never requests route changes before selection")
        idle.routes = []
        idle.repairFamilies = [.ipv4]
        expect(!idle.plan().readyForSelection && idle.plan().actions.isEmpty,
               "missing physical default blocks selection and a family filter cannot authorize repair")
        let physical = lan.defaultRoute(scoped: false)
        let other = PhysicalPath(family: .ipv4, gateway: "192.0.2.99", interface: "en0")
        for foreign in [halves(.ipv4, "utun7")[0], other.defaultRoute(scoped: true), other.defaultRoute(scoped: false)] {
            idle.routes = foreign.isDefault && !foreign.scoped ? [foreign] : [physical, foreign]
            let plan = idle.plan()
            expect(plan.phase == .conflict && plan.conflictedFamilies == [.ipv4] && plan.actions.isEmpty,
                   "preflight detects a foreign IPv4 \(foreign.prefix) without mutating it (scoped=\(foreign.scoped))")
        }
        idle.routes = [physical]
        idle.unusable = [halves()[1]]
        expect(idle.plan().phase == .conflict, "preflight rejects a blocked IPv4 split slot")
        idle.unusable = [halves(.ipv6)[1]]
        expect(idle.plan().readyForSelection, "an IPv6 conflict does not block IPv4 selection")
        idle.enabled = false
        idle.unusable = [halves()[1]]
        expect(idle.plan().phase == .disabled, "preflight stays dormant when routing is disabled")
    }

    static func testInitialActivationAndIdempotence() {
        let connectedLAN = RouteSpec(family: .ipv4, prefix: "192.0.2.0/24", gateway: nil, interface: "en0", scoped: false)
        let subnetRoute = RouteSpec(family: .ipv4, prefix: "10.20.0.0/16", gateway: nil, interface: "utun9", scoped: false)
        var state = Harness()
        state.routes += [connectedLAN, subnetRoute]
        let first = state.plan()
        expect(first.actions.first?.route == lan.defaultRoute(scoped: true),
               "prepare the physical scoped default before any split route")
        expect(!first.actions.contains { $0.kind == .add && $0.route.isSplit },
               "a planned prerequisite is not mistaken for an observed prerequisite")
        expect(first.effectiveFamilies.isEmpty, "routing is not active before the OS has applied it")
        let actions = state.settle()
        expect(actions.count == 3 && state.owned.count == 3, "IPv4 activation adds and owns exactly one scoped default and two halves")
        expect(state.plan().phase == .active && state.plan().actions.isEmpty,
               "an already-converged route table needs no repeated mutation")
        expect(state.plan().effectiveFamilies == [.ipv4], "IPv4 activation reports its actual family")
        expect(state.routes.contains(connectedLAN) && state.routes.contains(subnetRoute),
               "connected LAN and unrelated subnet routes are preserved")
        expect(!state.owned.contains(lan.defaultRoute(scoped: false)), "the ordinary OS default is never owned")
    }

    static func testDualStackAndIPv4Only() {
        var dual = Harness()
        dual.paths.append(lan6)
        dual.routes.append(lan6.defaultRoute(scoped: false))
        _ = dual.settle()
        expect(dual.plan().effectiveFamilies == [.ipv4, .ipv6] && dual.plan().ipv6Active,
               "both families activate only with both current physical gateways")
        expect(dual.owned.count == 6, "dual-stack ownership includes two physical prerequisites and four halves")

        dual.previous = dual.paths
        dual.paths = [lan]
        let changes = dual.settle()
        expect(!changes.contains { $0.kind == .add && $0.route.family == .ipv6 },
               "a previous IPv6 gateway never authorizes new IPv6 routes")
        expect(dual.plan().effectiveFamilies == [.ipv4] && !dual.plan().ipv6Active,
               "loss of a trusted IPv6 path is reported as IPv4-only")
        expect(dual.plan().issues.contains { $0.contains("IPv4 only") }, "IPv4-only mode is explicit in diagnostics")
        expect(!dual.owned.contains { $0.family == .ipv6 }, "owned IPv6 routes are cleaned up when their path disappears")
        expect(dual.routes.contains(lan6.defaultRoute(scoped: false)), "IPv6 cleanup does not delete the OS default")
    }

    static func testIPv4OnlyExitNode() {
        var state = Harness()
        state.paths.append(lan6)
        _ = state.settle()
        state.exitNodeAllowsIPv6 = false
        let normal6 = lan6.defaultRoute(scoped: false)
        state.routes.removeAll { $0 == normal6 }
        let actions = state.settle()
        expect(actions.first?.route == normal6 && state.routes.contains(normal6),
               "switching to an IPv4-only exit preserves physical IPv6 default repair")
        expect(state.plan().effectiveFamilies == [.ipv4] && !state.owned.contains { $0.family == .ipv6 },
               "an IPv4-only exit on a dual-stack underlay withdraws all managed IPv6 routes")
    }

    static func testBorrowedRoutes() {
        var state = Harness()
        let borrowed = [lan.defaultRoute(scoped: true)] + halves()
        state.routes += borrowed
        expect(state.plan().phase == .active && state.plan().actions.isEmpty,
               "exact preexisting routes can satisfy routing without being recreated")
        expect(Set(state.plan().borrowedRoutes) == Set(borrowed) && state.plan().retainedOwnership.isEmpty,
               "preexisting routes are borrowed, not silently claimed")
        state.enabled = false
        expect(state.settle().isEmpty && state.routes.count == 4,
               "disabling the feature does not delete borrowed routes")
    }

    static func testPartialBorrowing() {
        var state = Harness()
        state.routes += [lan.defaultRoute(scoped: true), halves()[0]]
        let created = state.settle()
        expect(created.count == 1 && state.owned == [halves()[1]], "only the missing half becomes owned")
        state.enabled = false
        let cleanup = state.settle()
        expect(cleanup.count == 1 && cleanup[0].route == halves()[1], "cleanup deletes only the half this session actually added")
        expect(state.routes.contains(halves()[0]) && state.routes.contains(lan.defaultRoute(scoped: true)),
               "borrowed partial configuration survives cleanup")
    }

    static func testRepairDeletedDefault() {
        var state = Harness()
        _ = state.settle()
        let normal = lan.defaultRoute(scoped: false)
        state.routes.removeAll { $0 == normal }
        let pending = state.plan()
        expect(pending.actions.contains { $0.kind == .add && $0.route == normal && !$0.managedOwnership },
               "external deletion produces a non-owned repair from the current physical path")
        _ = state.settle()
        expect(state.routes.contains(normal) && state.plan().phase == .active,
               "missing default repair converges back to active split routing")
        expect(!state.owned.contains(normal), "successful repair never claims the normal default")
        state.enabled = false
        let cleanup = state.settle()
        expect(!cleanup.contains { $0.kind == .delete && $0.route == normal },
               "later disable cannot undo a repaired physical default")
        expect(state.routes == [normal] && state.owned.isEmpty, "cleanup leaves the repaired OS default in place")
    }

    static func testExitClearTeardownOrder() {
        var cleared = Harness()
        _ = cleared.settle()
        cleared.selected = false
        let normal = lan.defaultRoute(scoped: false)
        cleared.routes.removeAll { $0 == normal }
        let deletions = halves() + [lan.defaultRoute(scoped: true)]

        var missing = cleared
        let actions = missing.settle()
        expect(actions.map(\.route) == [normal] + deletions && actions.map(\.kind) == [.add, .delete, .delete, .delete],
               "clearing an exit restores the missing default before deleting either split and the scoped default")

        var conflict = cleared
        let foreign = PhysicalPath(family: .ipv4, gateway: "198.51.100.1", interface: "en7").defaultRoute(scoped: false)
        conflict.routes.append(foreign)
        let cleanup = conflict.settle()
        expect(cleanup.map(\.route) == deletions && cleanup.allSatisfy { $0.kind == .delete } && conflict.routes == [foreign],
               "clearing with a foreign default only removes owned routes in teardown order")
        expect(conflict.plan().phase == .conflict && conflict.plan().issues.first?.contains("conflicts") == true,
               "a cleared exit reports the conflicting default in its status message")

        var ungated = cleared
        ungated.repair = false
        let ordinary = ungated.settle()
        expect(ordinary.map(\.route) == deletions && ordinary.allSatisfy { $0.kind == .delete } && ungated.routes.isEmpty,
               "clearing without a repair request removes the splits then the scoped default")
    }

    static func testRepairRequiresExplicitGate() {
        var state = Harness()
        state.enabled = false
        state.repair = false
        state.routes = []
        expect(state.plan().actions.isEmpty && state.plan().phase == .disabled,
               "merely installing an inactive helper does not repair or create routes")
        state.repair = true
        expect(state.plan().actions.first?.managedOwnership == false,
               "a recent-session explicit repair gate may restore a currently missing default")
    }

    static func testConflictingDefault() {
        var state = Harness()
        _ = state.settle()
        let other = RouteSpec(family: .ipv4, prefix: "default", gateway: "198.51.100.1", interface: "en7", scoped: false)
        state.routes.removeAll { $0 == lan.defaultRoute(scoped: false) }
        state.routes.append(other)
        expect(state.plan().phase == .conflict, "a nonmissing conflicting ordinary default is a conflict")
        let history = state.settle()
        expect(history.filter { $0.kind == .delete && $0.route.isSplit }.count == 2,
               "a prerequisite conflict suspends the owned split routes")
        expect(!history.contains { $0.route == other } && state.routes.contains(other),
               "a foreign default is neither deleted nor overwritten")
        expect(!history.contains { $0.kind == .add }, "the policy does not fight a conflicting normal default")
    }

    static func testConflictingScopedDefault() {
        var state = Harness()
        let foreign = RouteSpec(family: .ipv4, prefix: "default", gateway: "192.0.2.99", interface: "en0", scoped: true)
        state.routes += [foreign] + halves()
        state.owned = halves()
        let history = state.settle()
        expect(state.plan().phase == .conflict, "an occupied scoped-default slot with another gateway blocks activation")
        expect(state.routes.contains(foreign) && history.allSatisfy { $0.kind == .delete && $0.route.isSplit },
               "scoped conflict cleanup touches owned split routes only")
    }

    static func testConflictingSplit() {
        var state = Harness()
        let foreign = halves(.ipv4, "utun8")[0]
        state.routes += [lan.defaultRoute(scoped: true), foreign, halves()[1]]
        state.owned = [halves()[1]]
        let history = state.settle()
        expect(state.plan().phase == .conflict && history.count == 1, "a foreign split prevents partial takeover")
        expect(state.routes.contains(foreign) && !state.routes.contains(halves()[1]),
               "conflict cleanup preserves the foreign tunnel and releases our half")
    }

    static func testPhysicalPathChange() {
        var state = Harness()
        _ = state.settle()
        let next = PhysicalPath(family: .ipv4, gateway: "198.51.100.1", interface: "en5")
        state.previous = [lan]
        state.paths = [next]
        state.routes.removeAll { $0 == lan.defaultRoute(scoped: false) }
        // Model a network change during which macOS's default is temporarily absent.
        let history = state.settle()
        expect(state.plan().phase == .active, "interface/gateway transition converges using the new current path")
        expect(history.contains { $0.kind == .add && $0.route == next.defaultRoute(scoped: false) },
               "default repair uses the current gateway after a network transition")
        expect(!history.contains { $0.kind == .add && $0.route.gateway == lan.gateway },
               "a cached baseline never resurrects the previous gateway")
        expect(!state.routes.contains(lan.defaultRoute(scoped: true)) && state.routes.contains(next.defaultRoute(scoped: true)),
               "only the newly current physical interface retains an owned scoped default")
        expect(!history.contains { $0.kind == .delete && !$0.route.scoped && $0.route.isDefault },
               "network changes never delete an ordinary physical default")
    }

    static func testTunnelReplacement() {
        var state = Harness()
        _ = state.settle()
        state.tunnel = "utun12"
        let history = state.settle()
        expect(state.plan().phase == .active && halves(.ipv4, "utun12").allSatisfy { state.routes.contains($0) },
               "utun replacement installs halves on the actual current interface")
        expect(halves().allSatisfy { !state.routes.contains($0) }, "old owned utun halves are removed")
        expect(history.filter { $0.kind == .delete }.allSatisfy { $0.route.isSplit },
               "utun replacement leaves unchanged physical prerequisites alone")
    }

    static func testNoNetworkAndDaemonStop() {
        var state = Harness()
        _ = state.settle()
        state.previous = state.paths
        state.paths = []
        let history = state.settle()
        expect(state.plan().phase == .waiting && state.owned.isEmpty, "loss of network cleans up owned routing and waits")
        expect(history.allSatisfy { $0.kind == .delete }, "no-network recovery never adds a stale cached gateway")

        var stopped = Harness()
        _ = stopped.settle()
        stopped.running = false
        _ = stopped.settle()
        expect(stopped.owned.isEmpty && stopped.plan().phase == .waiting,
               "a stopped daemon cannot retain owned split/default-scope routes")
    }

    static func testExternalReplacementReleasesOwnership() {
        var state = Harness()
        _ = state.settle()
        let old = halves()[0]
        let replacement = halves(.ipv4, "utun99")[0]
        state.routes.removeAll { $0 == old }
        state.routes.append(replacement)
        let plan = state.plan()
        expect(!plan.retainedOwnership.contains(old) && !plan.retainedOwnership.contains(replacement),
               "externally replaced routes release ownership rather than transferring it")
        let history = state.settle()
        expect(!history.contains { $0.route == replacement }, "the external replacement is never removed by stale cleanup metadata")
        expect(state.routes.contains(replacement) && state.plan().phase == .conflict,
               "external takeover remains visible as a conflict")
    }

    static func testOutcomeAccounting() {
        let action = RouteAction(kind: .add, route: halves()[0], reason: "fixture")
        expect(RoutePolicy.updatedOwnership(current: [], action: action, outcome: .failed).isEmpty,
               "failed add does not claim route ownership")
        expect(RoutePolicy.updatedOwnership(current: [], action: action, outcome: .alreadyPresent).isEmpty,
               "an EEXIST race winner remains borrowed, not owned")
        let owned = RoutePolicy.updatedOwnership(current: [], action: action, outcome: .added)
        expect(owned == [action.route], "only a successful actual add claims the managed route")
        let remove = RouteAction(kind: .delete, route: action.route, reason: "fixture")
        expect(RoutePolicy.updatedOwnership(current: owned, action: remove, outcome: .failed) == owned,
               "a failed deletion retains ownership for a later retry")
        expect(RoutePolicy.updatedOwnership(current: owned, action: remove, outcome: .notFound).isEmpty,
               "an already-absent route releases ownership")
        let repair = RouteAction(kind: .add, route: lan.defaultRoute(scoped: false), reason: "fixture", managedOwnership: false)
        expect(RoutePolicy.updatedOwnership(current: [], action: repair, outcome: .added).isEmpty,
               "an actual successful OS-default repair is deliberately not cleanup-owned")
    }

    static func testRestartCleanup() throws {
        var original = Harness()
        _ = original.settle()
        let data = try JSONEncoder().encode(original.owned)
        let restored = try JSONDecoder().decode([RouteSpec].self, from: data)
        var restarted = Harness()
        restarted.enabled = false
        restarted.routes = original.routes
        restarted.owned = restored
        let history = restarted.settle()
        expect(history.count == 3 && restarted.owned.isEmpty, "a restarted helper can clean its exact persisted ownership ledger")
        expect(restarted.routes == [lan.defaultRoute(scoped: false)], "restart cleanup preserves the OS's ordinary default")
        expect(restarted.plan().phase == .disabled, "completed restart cleanup reaches disabled state")
    }

    static func testCanonicalizationAndJournalGuard() throws {
        expect(RouteSpec(family: .ipv4, prefix: "default", gateway: lan.gateway, interface: "en0", scoped: false)
                == lan.defaultRoute(scoped: false), "default aliases share a canonical collision slot")
        expect(RouteSpec(family: .ipv4, prefix: "128.0/1", gateway: nil, interface: tun, scoped: false) == halves()[1],
               "abbreviated IPv4 half routes normalize to their canonical prefix")
        expect(RouteSpec(family: .ipv6, prefix: "8000:0:0:0:0:0:0:0/1", gateway: nil, interface: tun, scoped: false)
                == halves(.ipv6)[1], "expanded IPv6 half routes normalize to their canonical prefix")
        let aliased = Data(#"{"family":"ipv4","prefix":"0/1","interface":"utun4","scoped":false}"#.utf8)
        let decoded = try JSONDecoder().decode(RouteSpec.self, from: aliased)
        expect(decoded == halves()[0],
               "journal decoding also normalizes the small supported prefix set")
        var state = Harness()
        state.enabled = false
        state.owned = [lan.defaultRoute(scoped: false)]
        expect(state.plan().retainedOwnership.isEmpty && state.plan().actions.isEmpty,
               "even a bad journal cannot make an ordinary OS default cleanup-owned")
    }

    static func testAmbiguousPaths() {
        var state = Harness()
        state.paths.append(PhysicalPath(family: .ipv4, gateway: "198.51.100.1", interface: "en5"))
        expect(state.plan().phase == .waiting && state.plan().actions.isEmpty,
               "ambiguous current IPv4 paths do not choose an arbitrary gateway")
        state.paths = [PhysicalPath(family: .ipv4, gateway: "192.0.2.1", interface: tun)]
        expect(state.plan().phase == .waiting && state.plan().actions.isEmpty,
               "the tunnel itself cannot be accepted as its own physical escape path")
        state.paths = [lan]
        state.tunnel = nil
        expect(state.plan().phase == .waiting && !state.plan().actions.contains { $0.route.isSplit },
               "without an identified live Tailscale interface no split routes are added")
    }

    static func testJournalObservationRecovery() throws {
        let route = halves()[0]
        let other = halves()[1]
        let add = RouteAction(kind: .add, route: route, reason: "saved write-ahead fixture")
        let remove = RouteAction(kind: .delete, route: route, reason: "saved delete fixture")
        let marked = RouteObservation(route: route, helperMarker: true)
        let unmarked = RouteObservation(route: route, helperMarker: false)

        let beforeSyscall = RouteJournalPolicy.recover(ownedRoutes: [], pendingAction: add, observations: [])
        expect(beforeSyscall.ownedRoutes.isEmpty && beforeSyscall.pendingAction == nil && !beforeSyscall.needsObservation,
               "saved intent before syscall does not claim a route that is observed absent")

        let afterSyscall = RouteJournalPolicy.recover(ownedRoutes: [], pendingAction: add, observations: [marked])
        expect(afterSyscall.ownedRoutes == [route] && afterSyscall.pendingAction == nil,
               "an exact marked route recovers a managed add applied before journal acknowledgement")
        let unrelatedMarker = RouteJournalPolicy.recover(ownedRoutes: [], pendingAction: nil, observations: [marked])
        expect(unrelatedMarker.ownedRoutes.isEmpty,
               "a protocol marker alone never makes an unrelated route ours")

        // Inject a command timeout even though the fake kernel completed the add.
        // Persist/reload the pending state before resolving it from a new snapshot.
        let timeout = RouteJournalPolicy.recordOutcome(ownedRoutes: [], action: add, outcome: .failed)
        expect(timeout.pendingAction == add && timeout.ownedRoutes.isEmpty && timeout.needsObservation,
               "uncertain add failure retains intent without falsely claiming success")
        let persisted = try JSONEncoder().encode(timeout)
        let restarted = try JSONDecoder().decode(RouteJournalUpdate.self, from: persisted)
        let unavailable = RouteJournalPolicy.recover(ownedRoutes: restarted.ownedRoutes,
            pendingAction: restarted.pendingAction, observations: nil)
        expect(unavailable.pendingAction == add && unavailable.needsObservation,
               "failed route query cannot erase pending timeout recovery")
        let timeoutResolved = RouteJournalPolicy.recover(ownedRoutes: unavailable.ownedRoutes,
            pendingAction: unavailable.pendingAction, observations: [marked])
        expect(timeoutResolved.ownedRoutes == [route] && !timeoutResolved.needsObservation,
               "fresh marked observation resolves an applied-but-timed-out add")
        let failedWithoutMutation = RouteJournalPolicy.recover(ownedRoutes: timeout.ownedRoutes,
            pendingAction: timeout.pendingAction, observations: [])
        expect(failedWithoutMutation.ownedRoutes.isEmpty && failedWithoutMutation.pendingAction == nil,
               "fresh absent observation resolves a failed add without claiming ownership")

        let exists = RouteJournalPolicy.recordOutcome(ownedRoutes: [], action: add, outcome: .alreadyPresent)
        expect(exists.ownedRoutes.isEmpty && exists.pendingAction == nil,
               "acknowledged EEXIST borrows the existing route and clears add intent")
        let uncertainExists = RouteJournalPolicy.recover(ownedRoutes: [], pendingAction: add, observations: [unmarked])
        expect(uncertainExists.ownedRoutes.isEmpty && uncertainExists.pendingAction == nil,
               "an unmarked EEXIST race is borrowed even after an unacknowledged add")

        let markerRemoved = RouteJournalPolicy.recover(ownedRoutes: [route], pendingAction: nil, observations: [unmarked])
        expect(markerRemoved.ownedRoutes.isEmpty, "removal of the ownership marker releases an otherwise exact tuple")
        let changed = RouteObservation(route: halves(.ipv4, "utun99")[0], helperMarker: true)
        expect(RouteJournalPolicy.recover(ownedRoutes: [route], pendingAction: add, observations: [changed]).ownedRoutes.isEmpty,
               "an externally changed marked tuple is not adopted from stale intent")
        expect(RouteJournalPolicy.recover(ownedRoutes: [route], pendingAction: add,
            observations: [marked, unmarked]).ownedRoutes.isEmpty,
               "ambiguous marked/unmarked duplicate tuples grant no cleanup ownership")

        let afterDelete = RouteJournalPolicy.recover(ownedRoutes: [route], pendingAction: remove, observations: [])
        expect(afterDelete.ownedRoutes.isEmpty && afterDelete.pendingAction == nil,
               "delete applied before acknowledgement releases the now-absent owned route")
        let deleteFailed = RouteJournalPolicy.recordOutcome(ownedRoutes: [route], action: remove, outcome: .failed)
        expect(deleteFailed.ownedRoutes == [route] && deleteFailed.pendingAction == remove,
               "uncertain delete retains both ownership and intent until reobserved")
        let retryDelete = RouteJournalPolicy.recover(ownedRoutes: deleteFailed.ownedRoutes,
            pendingAction: deleteFailed.pendingAction, observations: [marked])
        expect(retryDelete.ownedRoutes == [route] && retryDelete.pendingAction == nil,
               "an unapplied delete remains owned for a fresh policy retry")
        let acknowledgedDelete = RouteJournalPolicy.recordOutcome(ownedRoutes: [route, other], action: remove, outcome: .deleted)
        expect(acknowledgedDelete.ownedRoutes == [other] && acknowledgedDelete.pendingAction == nil,
               "an acknowledged deletion changes only its exact ledger entry")

        let normal = lan.defaultRoute(scoped: false)
        let repair = RouteAction(kind: .add, route: normal, reason: "repair fixture", managedOwnership: false)
        let repaired = RouteJournalPolicy.recover(ownedRoutes: [normal], pendingAction: repair,
            observations: [RouteObservation(route: normal, helperMarker: true)])
        expect(repaired.ownedRoutes.isEmpty && repaired.pendingAction == nil,
               "normal default repair never becomes cleanup-owned during crash recovery")

        var cleanup = Harness()
        cleanup.enabled = false
        cleanup.routes += [route]
        cleanup.owned = timeoutResolved.ownedRoutes
        let actions = cleanup.settle()
        expect(actions.count == 1 && actions.first?.route == route && cleanup.owned.isEmpty,
               "recovered timeout ownership permits precise restart cleanup")

        let unusableMarked = RouteObservation(route: route, helperMarker: true, usable: false)
        expect(RouteJournalPolicy.recover(ownedRoutes: [route], pendingAction: add, observations: [unusableMarked]).ownedRoutes.isEmpty,
               "an unusable route in a managed slot never grants or retains cleanup ownership")
    }

    static func testDualStackHandoffWithDirectTunnelDefault() {
        let usb = PhysicalPath(family: .ipv4, gateway: "192.0.2.17", interface: "en8")
        let usb6 = PhysicalPath(family: .ipv6, gateway: "fe80::1", interface: "en8")
        let native = RouteSpec(family: .ipv6, prefix: "::/0", gateway: nil, interface: tun, scoped: false)
        var state = Harness()
        state.routes.append(native)
        state.directIPv6DefaultInterface = tun
        _ = state.settle()
        expect(state.plan().effectiveFamilies == [.ipv4], "a tunnel default alone cannot establish physical IPv6")
        state.paths = [usb, usb6]
        state.routes.removeAll { $0 == lan.defaultRoute(scoped: false) }
        state.routes.append(usb.defaultRoute(scoped: false))
        let initial = state
        let actions = state.settle()
        let additions = actions.filter { $0.kind == .add && $0.route.family == .ipv6 }.map(\.route)
        expect(additions == [usb6.defaultRoute(scoped: true)] + halves(.ipv6),
               "handoff prepares the scoped IPv6 underlay before the tunnel splits")
        expect(state.plan().effectiveFamilies == [.ipv4, .ipv6] && state.plan().conflictedFamilies.isEmpty,
               "the selected tunnel's verified direct default supports dual-stack routing")
        expect(!state.owned.contains(native) && !actions.contains { $0.route == native } && state.routes.contains(native),
               "the existing tunnel default never becomes a helper mutation or cleanup target")
        expect(state.settle().isEmpty, "repeated native tunnel observations are idempotent")

        var missing = initial
        missing.routes.removeAll { $0 == native }
        missing.repair = false
        _ = missing.settle()
        expect(!missing.plan().ipv6Active, "old tunnel evidence cannot activate IPv6 after the default disappears")
        var duplicate = initial
        duplicate.routes.append(native)
        _ = duplicate.settle()
        expect(duplicate.plan().conflictedFamilies == [.ipv6], "duplicate tunnel defaults stay ambiguous")
        var down = initial
        down.unusable.append(native)
        _ = down.settle()
        expect(down.plan().conflictedFamilies == [.ipv6], "an unusable occupant vetoes the direct tunnel exception")
        var wrong = initial
        wrong.directIPv6DefaultInterface = "utun99"
        _ = wrong.settle()
        expect(wrong.plan().conflictedFamilies == [.ipv6], "another tunnel cannot satisfy the selected default")
        var noAdvert = initial
        noAdvert.exitNodeAllowsIPv6 = false
        _ = noAdvert.settle()
        expect(!noAdvert.plan().ipv6Active && noAdvert.owned.allSatisfy { $0.family == .ipv4 },
               "an IPv4-only peer cannot use a direct IPv6 tunnel default")
        var foreign = initial
        foreign.routes.append(RouteSpec(family: .ipv6, prefix: "::/1", gateway: nil, interface: "utun99", scoped: false))
        _ = foreign.settle()
        expect(foreign.plan().conflictedFamilies == [.ipv6], "an existing foreign split still blocks IPv6")
        var change = state
        change.paths = [lan]
        change.routes = change.routes.filter { $0 != usb.defaultRoute(scoped: false) } + [lan.defaultRoute(scoped: false)]
        _ = change.settle()
        expect(change.plan().effectiveFamilies == [.ipv4] && change.routes.contains(native)
               && change.owned.allSatisfy { $0.family == .ipv4 },
               "moving back to IPv4 retires only managed IPv6 routes")

        state.selected = false
        let clear = state.settle()
        expect(!clear.contains { $0.route == native } && state.routes.contains(native) && state.owned.isEmpty,
               "a lingering tunnel default is preserved during deselection")
        state.routes.removeAll { $0 == native }
        let repair = state.settle()
        expect(repair.map(\.route) == [usb6.defaultRoute(scoped: false)] && state.owned.isEmpty,
               "repair uses only the new physical gateway after the tunnel default disappears")
    }

    static func testIPv6ConflictPreservesIPv4() {
        var state = Harness()
        state.paths.append(lan6)
        // Simulate tailscaled installing ::/0 -iface utun4 before physical IPv6 default appeared.
        let tunnelDefault6 = RouteSpec(family: .ipv6, prefix: "::/0", gateway: nil, interface: tun, scoped: false)
        state.routes.append(tunnelDefault6)
        let actions = state.settle()
        let settled = state.plan()
        expect(settled.phase == .active && settled.effectiveFamilies == [.ipv4] && !settled.ipv6Active,
               "an IPv6 tunnel default conflict preserves active IPv4 Exit Node routing")
        expect(settled.conflictedFamilies == [.ipv6],
               "IPv6 conflict is reported on the affected family only")
        expect(settled.issues.contains { $0.contains("Unexpected tunnel default on \(tun) conflicts with ipv6") },
               "unexpected tunnel default produces a specific diagnostic")
        expect(state.routes.contains(tunnelDefault6) && !actions.contains { $0.route == tunnelDefault6 },
               "helper never deletes or replaces an unowned tunnel default")

        // Also verify an IPv4-only Exit Node stays active on IPv4 when IPv6 has a foreign default.
        var ipv4Only = Harness()
        ipv4Only.paths.append(lan6)
        ipv4Only.exitNodeAllowsIPv6 = false
        let foreign6 = RouteSpec(family: .ipv6, prefix: "::/0", gateway: "fe80::99", interface: "en7", scoped: false)
        ipv4Only.routes.append(foreign6)
        _ = ipv4Only.settle()
        expect(ipv4Only.plan().phase == .active && ipv4Only.plan().effectiveFamilies == [.ipv4],
               "IPv4-only Exit Node stays active even when IPv6 default has a foreign route")
        expect(ipv4Only.routes.contains(foreign6), "foreign IPv6 default remains untouched")
    }

    static func testIPv6ScopedLossAndBlockedBackoffPreserveIPv4() {
        var state = Harness()
        state.paths.append(lan6)
        state.routes.append(lan6.defaultRoute(scoped: false))
        _ = state.settle()
        expect(state.plan().effectiveFamilies == [.ipv4, .ipv6], "dual-stack baseline activates both families")

        // Drop IPv6 scoped default while IPv4 remains healthy.
        state.routes.removeAll { $0 == lan6.defaultRoute(scoped: true) }
        let degraded = state.plan()
        expect(degraded.effectiveFamilies == [.ipv4], "losing IPv6 scoped prerequisite keeps IPv4 effective")
        expect(!degraded.actions.contains { $0.route.family == .ipv4 },
               "IPv6 prerequisite loss never suspends or mutates IPv4 routes")
        expect(degraded.actions.contains { $0.kind == .delete && $0.route.family == .ipv6 && $0.route.isSplit },
               "IPv6 prerequisite loss suspends only IPv6 split routes")

        // Blocking IPv6 (e.g. after repeated IPv6 mutation or repair failure) allows fresh IPv4 convergence
        // even when the physical IPv6 default is missing (B1 regression check).
        var backedOff = Harness()
        backedOff.paths.append(lan6)
        backedOff.blockedFamilies = [.ipv6]
        let backedOffActions = backedOff.settle()
        expect(!backedOffActions.contains { $0.route.family == .ipv6 },
               "IPv6 backoff suppresses failing IPv6 repairs so they cannot starve IPv4")
        expect(backedOff.plan().phase == .active && backedOff.plan().effectiveFamilies == [.ipv4] && !backedOff.owned.contains { $0.family == .ipv6 },
               "IPv6 failure backoff allows IPv4 Exit Node routing to converge cleanly")

        // Even before IPv6 is backed off, IPv4 activation/teardown runs ahead of missing IPv6 repair.
        var ipv4Priority = Harness()
        ipv4Priority.paths.append(lan6)
        // IPv4 has normal default, IPv6 is missing ::/0.
        let firstAction = ipv4Priority.plan().actions.first
        expect(firstAction?.route.family == .ipv4,
               "IPv4 convergence takes priority over a missing IPv6 physical-default repair")

        // Pausing repair for IPv4 (e.g. after retry cap) must still require observing a valid IPv4 default (S2 check).
        var cappedRepair = Harness()
        cappedRepair.routes = []
        cappedRepair.repairFamilies = []
        let cappedPlan = cappedRepair.plan()
        expect(!cappedPlan.actions.contains { $0.route.isSplit } && cappedPlan.effectiveFamilies.isEmpty,
               "pausing automatic default repair still requires observing a valid physical default before split activation")
    }

    static func testUnusableSlotBlocksBorrowAndOwnership() {
        var state = Harness()
        let blackholeHalf = halves()[0]
        state.unusable = [blackholeHalf]
        let plan = state.plan()
        expect(plan.phase == .conflict && plan.conflictedFamilies == [.ipv4],
               "an unusable route (e.g. BLACKHOLE/REJECT) in an IPv4 split slot triggers conflict")
        expect(!plan.borrowedRoutes.contains(blackholeHalf) && !plan.actions.contains { $0.route == blackholeHalf },
               "an unusable route is never borrowed, overwritten, or deleted")

        // Unusable route in IPv6 split slot must still leave IPv4 active.
        var v6Unusable = Harness()
        v6Unusable.paths.append(lan6)
        v6Unusable.routes.append(lan6.defaultRoute(scoped: false))
        v6Unusable.unusable = [halves(.ipv6)[0]]
        _ = v6Unusable.settle()
        expect(v6Unusable.plan().phase == .active && v6Unusable.plan().effectiveFamilies == [.ipv4]
               && v6Unusable.plan().conflictedFamilies == [.ipv6],
               "an unusable IPv6 split route blocks IPv6 while preserving active IPv4")
    }

    // Deterministic PRNG (SplitMix64) for reproducible stateful chaos verification.
    private struct SplitMix64 {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9e3779b97f4a7c15
            var z = state
            z = (z ^ (z >> 30)) &* 0xbf58476d1ce4e5b9
            z = (z ^ (z >> 27)) &* 0x94d049bb133111eb
            return z ^ (z >> 31)
        }
        mutating func int(_ bound: Int) -> Int { Int(next() % UInt64(bound)) }
        mutating func chance(_ percent: Int) -> Bool { int(100) < percent }
    }

    static func testChaosInvariants() {
        var rng = SplitMix64(state: 0x54524159_5343414c)
        let physV4 = [
            PhysicalPath(family: .ipv4, gateway: "192.0.2.1", interface: "en0"),
            PhysicalPath(family: .ipv4, gateway: "198.51.100.1", interface: "en5"),
            PhysicalPath(family: .ipv4, gateway: "203.0.113.1", interface: "en8")
        ]
        let physV6 = [
            PhysicalPath(family: .ipv6, gateway: "fe80::1", interface: "en0"),
            PhysicalPath(family: .ipv6, gateway: "fe80::2", interface: "en5"),
            PhysicalPath(family: .ipv6, gateway: "2001:db8::1", interface: "en8")
        ]
        let tunnels = ["utun0", "utun4", "utun9"]
        let foreignV4Split = halves(.ipv4, "utun99")[0]
        let foreignV6Split = halves(.ipv6, "utun99")[0]
        let foreignV4Def = PhysicalPath(family: .ipv4, gateway: "192.0.2.254", interface: "en7").defaultRoute(scoped: false)
        let connectedLAN = RouteSpec(family: .ipv4, prefix: "192.0.2.0/24", gateway: nil, interface: "en0", scoped: false)

        var invariantViolations = 0
        var totalSteps = 0

        for _ in 0..<500 {
            var state = Harness()
            state.routes = [physV4[0].defaultRoute(scoped: false), connectedLAN]
            state.owned = []
            state.unusable = []
            var helperMarked = Set<RouteSpec>()

            for _ in 0..<12 {
                totalSteps += 1
                // Randomly perturb environment: network, tunnel, daemon, conflicts, failures.
                state.enabled = rng.chance(85)
                state.running = rng.chance(85)
                state.selected = rng.chance(75)
                state.exitNodeAllowsIPv6 = rng.chance(70)
                state.repair = rng.chance(70)
                state.tunnel = rng.chance(90) ? tunnels[rng.int(tunnels.count)] : nil
                state.blockedFamilies = rng.chance(15) ? [.ipv6] : []

                let netMode = rng.int(5)
                let p4 = physV4[rng.int(physV4.count)]
                let p6 = physV6[rng.int(physV6.count)]
                switch netMode {
                case 0: state.paths = []
                case 1: state.paths = [p4]
                case 2: state.paths = [p4, p6]
                case 3: state.paths = [p4, physV4[(rng.int(2) + 1) % physV4.count]] // possibly ambiguous
                default: state.paths = [p4, p6]
                }

                // Randomly ensure/drop OS normal default or inject foreign/unusable routes.
                if rng.chance(40) {
                    state.routes.removeAll { $0.isDefault && !$0.scoped }
                    if rng.chance(75), let cur4 = state.paths.first(where: { $0.family == .ipv4 }) {
                        state.routes.append(cur4.defaultRoute(scoped: false))
                    }
                    if rng.chance(60), let cur6 = state.paths.first(where: { $0.family == .ipv6 }) {
                        state.routes.append(cur6.defaultRoute(scoped: false))
                    }
                }
                if rng.chance(15) && !state.routes.contains(foreignV4Split) { state.routes.append(foreignV4Split) }
                else if rng.chance(30) { state.routes.removeAll { $0 == foreignV4Split } }
                if rng.chance(15) && !state.routes.contains(foreignV6Split) { state.routes.append(foreignV6Split) }
                else if rng.chance(30) { state.routes.removeAll { $0 == foreignV6Split } }
                if rng.chance(10) && !state.routes.contains(foreignV4Def) { state.routes.append(foreignV4Def) }
                else if rng.chance(40) { state.routes.removeAll { $0 == foreignV4Def } }
                state.unusable = rng.chance(10) ? [halves(.ipv6, "utun7")[1]] : []

                // Reconcile step-by-step and verify every sacred invariant on every plan & action.
                var converged = false
                for _ in 0..<24 {
                    // Simulate journal observation recovery with helper markers.
                    let obs = state.routes.map { RouteObservation(route: $0, helperMarker: helperMarked.contains($0), usable: true) }
                        + state.unusable.map { RouteObservation(route: $0, helperMarker: false, usable: false) }
                    let rec = RouteJournalPolicy.recover(ownedRoutes: state.owned, pendingAction: nil, observations: obs)
                    state.owned = rec.ownedRoutes

                    let plan = state.plan()
                    state.owned = plan.retainedOwnership

                    // Invariant 1: Ordinary unscoped OS defaults are NEVER in retainedOwnership.
                    if state.owned.contains(where: { !$0.mayBeManaged }) { invariantViolations += 1 }
                    // Invariant 2: Connected LAN route is never targeted.
                    if plan.actions.contains(where: { $0.route == connectedLAN }) { invariantViolations += 1 }
                    // Invariant 3: Never delete an unowned or ordinary default route.
                    for act in plan.actions where act.kind == .delete {
                        if !state.owned.contains(act.route) || !act.route.mayBeManaged { invariantViolations += 1 }
                    }
                    // Invariant 4: Managed routes are never added on a conflicted or blocked family;
                    // physical default repairs are never added on a blocked family or occupied slot.
                    for act in plan.actions where act.kind == .add {
                        if state.blockedFamilies.contains(act.route.family) { invariantViolations += 1 }
                        if act.managedOwnership {
                            if plan.conflictedFamilies.contains(act.route.family) { invariantViolations += 1 }
                        } else {
                            let occupied = (state.routes + state.unusable).contains { $0.slot == act.route.slot }
                            if occupied || !act.route.isDefault || act.route.scoped { invariantViolations += 1 }
                        }
                        // Invariant 5: Never add split routes unless BOTH unscoped and scoped defaults are observed.
                        if act.route.isSplit {
                            let hasUnscoped = state.routes.contains { $0.family == act.route.family && $0.isDefault && !$0.scoped }
                            let hasScoped = state.routes.contains { $0.family == act.route.family && $0.isDefault && $0.scoped }
                            if !hasUnscoped || !hasScoped { invariantViolations += 1 }
                        }
                    }

                    guard let action = plan.actions.first else {
                        converged = true
                        break
                    }
                    // Simulate occasional subprocess failure/timeout + journal recovery.
                    if rng.chance(8) {
                        let applied = rng.chance(50)
                        if applied {
                            if action.kind == .add {
                                if !state.routes.contains(action.route) {
                                    state.routes.append(action.route)
                                    if action.managedOwnership { helperMarked.insert(action.route) }
                                }
                            } else {
                                state.routes.removeAll { $0 == action.route }
                                helperMarked.remove(action.route)
                            }
                        }
                        let upd = RouteJournalPolicy.recordOutcome(ownedRoutes: state.owned, action: action, outcome: .failed)
                        // Query failure (nil) must preserve pending intent.
                        let stillPending = RouteJournalPolicy.recover(ownedRoutes: upd.ownedRoutes, pendingAction: upd.pendingAction, observations: nil)
                        if stillPending.pendingAction != action { invariantViolations += 1 }
                        let freshObs = state.routes.map { RouteObservation(route: $0, helperMarker: helperMarked.contains($0), usable: true) }
                            + state.unusable.map { RouteObservation(route: $0, helperMarker: false, usable: false) }
                        let resolved = RouteJournalPolicy.recover(ownedRoutes: stillPending.ownedRoutes, pendingAction: stillPending.pendingAction, observations: freshObs)
                        state.owned = resolved.ownedRoutes
                        if resolved.pendingAction != nil { invariantViolations += 1 }
                        continue
                    }

                    let outcome: RouteActionOutcome
                    switch action.kind {
                    case .add:
                        if state.routes.contains(action.route) { outcome = .alreadyPresent }
                        else {
                            state.routes.append(action.route)
                            if action.managedOwnership { helperMarked.insert(action.route) }
                            outcome = .added
                        }
                    case .delete:
                        if state.routes.contains(action.route) {
                            state.routes.removeAll { $0 == action.route }
                            helperMarked.remove(action.route)
                            outcome = .deleted
                        } else { outcome = .notFound }
                    }
                    state.owned = RoutePolicy.updatedOwnership(current: state.owned, action: action, outcome: outcome)
                }
                if !converged { invariantViolations += 1 }
            }

            // Invariant 6: Clean disable removes 100% of owned routes and preserves foreign + LAN routes.
            let foreignBefore = state.routes.filter { !helperMarked.contains($0) }
            state.enabled = false
            state.repair = false
            state.blockedFamilies = []
            _ = state.settle()
            if !state.owned.isEmpty { invariantViolations += 1 }
            for kept in foreignBefore {
                if !state.routes.contains(kept) { invariantViolations += 1 }
            }
            if !state.routes.contains(connectedLAN) { invariantViolations += 1 }
        }
        expect(invariantViolations == 0,
               "500 randomized multi-step chaos scenarios (\(totalSteps) transitions) upheld all safety invariants (violations=\(invariantViolations))")
    }
}
