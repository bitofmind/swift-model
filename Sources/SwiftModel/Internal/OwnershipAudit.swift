import Foundation
import IssueReporting

/// Ownership audit: logs the places where a model is held in a way that single
/// ownership (planned for 2.0) will treat differently. It only logs; it never
/// changes behaviour and never fails a test.
///
/// Turn it on for a whole process with the environment variable
/// `SWIFT_MODEL_OWNERSHIP=audit`. Findings go to standard error, once per distinct
/// finding. Set `SWIFT_MODEL_OWNERSHIP_LOG=<path>` (which also turns the audit on) to
/// append them to a file instead, one tab-separated line each, so the runs of several
/// test processes can be collected in one place.
///
/// Internal tests turn it on per anchor with `ModelOption.auditOwnership`.
///
/// `ModelOption.singleOwnership` (or `SWIFT_MODEL_OWNERSHIP=single`) runs the same
/// checks, but reports the findings single ownership does not allow (`isViolation`) with
/// `reportIssue`, once per anchored hierarchy. The other findings are logged as above.
enum OwnershipAudit {
    enum Kind: String, Sendable {
        /// A model held by two or more owning properties once the write (or the
        /// enclosing transaction) completed.
        case secondOwner
        /// A model anchored in one tree stored in a property of another tree.
        case crossTree
        /// A default dependency model (`liveValue`/`testValue`) first read below a
        /// dependency override: today it takes that reader's dependencies.
        case dependencyFirstReader
        /// The same dependency-model instance injected at two models.
        case dependencyInjectedTwice
        /// A model stored in a property that is also injected as a dependency.
        case childInjectedAsDependency
        /// A dependency model (injected or default) that is also stored in a property.
        case dependencyStoredInProperty

        /// Whether single ownership does not allow it, so that `.singleOwnership`
        /// reports it as an issue rather than logging it.
        var isViolation: Bool {
            switch self {
            case .secondOwner, .crossTree: return true
            case .dependencyFirstReader, .dependencyInjectedTwice, .childInjectedAsDependency, .dependencyStoredInProperty: return false
            }
        }
    }

    struct Finding: Hashable, Sendable {
        var kind: Kind
        /// The model type the finding is about.
        var model: String
        /// The places involved, e.g. `"TwoLists.left"`, in the order they were reached.
        var places: [String]

        var message: String {
            switch kind {
            case .secondOwner:
                return "\(model) is held by \(places.joined(separator: " and ")). With single ownership only \(places[0]) keeps it alive and decides where it sits; the others only point at it. Use @ModelRef where a place only points at it."
            case .crossTree:
                return "\(model), anchored in another tree (\(places[0])), is stored in \(places[1]). With single ownership this store is dropped. Use @ModelRef to point at it."
            case .dependencyFirstReader:
                return "\(model) is a default dependency model first read by \(places[0]), below a dependency override at \(places[1]). It takes that reader's dependencies today; with single ownership it takes the root's."
            case .dependencyInjectedTwice:
                return "The same \(model) instance is injected as a dependency at \(places.joined(separator: " and ")). With single ownership one instance has one host: injected in the same change it is configured where those places meet; injected later, it only refers to the instance \(places[0]) hosts and goes when that one goes."
            case .childInjectedAsDependency:
                return "\(model) is held by \(places[0]) and also injected as a dependency at \(places[1]). With single ownership the property owns it and the injection only points at it."
            case .dependencyStoredInProperty:
                return "\(model), a dependency model of \(places[1]), is also stored in \(places[0]). With single ownership it stays where the dependency put it, and the property only points at it."
            }
        }

        /// The message of the issue `.singleOwnership` reports for a violation.
        var issueMessage: String {
            switch kind {
            case .secondOwner:
                let others = places.dropFirst().joined(separator: " and ")
                return "\(model) is held by \(places.joined(separator: " and ")). A model has a single owner (ModelOption.singleOwnership): \(places[0]) owns it, so \(others) should point at it with @ModelRef."
            case .crossTree:
                return "\(model), anchored in another hierarchy (\(places[0])), is stored in \(places[1]). A model has a single owner (ModelOption.singleOwnership) and can't be owned across anchored hierarchies: point at it with @ModelRef."
            default:
                return message
            }
        }
    }

    private static let environment = ProcessInfo.processInfo.environment
    private static let logPath: String? = environment["SWIFT_MODEL_OWNERSHIP_LOG"]

    private static let mode: String? = environment["SWIFT_MODEL_OWNERSHIP"]?.lowercased()

    /// True when the environment turns the audit on for every anchor in the process.
    static let isEnabledByEnvironment: Bool = mode == "audit" || mode == "single" || logPath != nil

    /// True when `SWIFT_MODEL_OWNERSHIP=single` turns `ModelOption.singleOwnership` on for
    /// every anchor in the process.
    static let isSingleByEnvironment: Bool = mode == "single"

    private static let reported = LockedValue<Set<Finding>>([])
    private static let recorded = LockedValue<[Finding]>([])

    /// Every finding reported under `ModelOption.auditOwnership`, for tests. Not
    /// deduplicated, so a test sees its own findings even when another test reported
    /// the same one first. Tests filter by their own (private) model type names.
    static var recordedFindings: [Finding] { recorded.value }

    static func record(_ finding: Finding) {
        recorded.withValueInPlace { $0.append(finding) }
    }

    static func report(_ finding: Finding, recordForTesting: Bool) {
        if recordForTesting {
            record(finding)
        }
        let isNew = reported.withValueInPlace { $0.insert(finding).inserted }
        guard isNew else { return }
        emit(finding)
    }

    private static func emit(_ finding: Finding) {
        if let logPath {
            let line = ([finding.kind.rawValue, finding.model] + finding.places).joined(separator: "\t") + "\n"
            reported.withValueInPlace { _ in // serialize file appends
                if let file = fopen(logPath, "a") {
                    fputs(line, file)
                    fclose(file)
                }
            }
        } else {
            FileHandle.standardError.write(Data("SwiftModel ownership audit: \(finding.message)\n".utf8))
        }
    }
}

extension AnyContext {
    /// Whether this tree checks ownership: it logs findings, or under single ownership
    /// reports the violations.
    var auditsOwnership: Bool {
        options.contains(.auditOwnership) || options.contains(.singleOwnership) || OwnershipAudit.isEnabledByEnvironment
    }

    /// Whether this tree reports ownership violations as issues.
    var enforcesSingleOwnership: Bool {
        options.contains(.singleOwnership) || OwnershipAudit.isSingleByEnvironment
    }

    func reportOwnership(_ kind: OwnershipAudit.Kind, model: String, places: [String]) {
        let finding = OwnershipAudit.Finding(kind: kind, model: model, places: places)
        guard kind.isViolation, enforcesSingleOwnership else {
            OwnershipAudit.report(finding, recordForTesting: options.contains(.auditOwnership))
            return
        }
        if options.contains(.auditOwnership) {
            OwnershipAudit.record(finding)
        }
        // Once per hierarchy: a holder written per frame would otherwise report on every write.
        if rootParent.insertReportedOwnershipViolation(finding) {
            reportIssue(finding.issueMessage)
        }
    }

    /// The type of the nearest context from `self` up to (not including) the root
    /// that applies its own dependency overrides, or nil.
    func nearestOwnDependencyOverride() -> String? {
        let root = rootParent
        var current: AnyContext? = self
        while let context = current, context !== root {
            if context.hasOwnDependencyOverrides { return context.typeDescription }
            current = context.parents.first
        }
        return nil
    }

    /// The properties that hold `self`, as `"ParentType.property"`, dependency
    /// readers excluded. One parent can hold it in several properties. Takes each
    /// parent's lock in turn; call without holding any hierarchy lock.
    var owningPlaces: [String] {
        var seen: Set<ObjectIdentifier> = []
        return parents.flatMap { parent -> [String] in
            guard seen.insert(ObjectIdentifier(parent)).inserted else { return [] }
            return parent.places(of: self)
        }
    }

    /// `"ParentType.property"` for each property of `self` that holds `child`
    /// (just the type name when a property can't be named). Takes `self`'s lock;
    /// call without holding another hierarchy lock.
    func places(of child: AnyContext) -> [String] {
        // A collection is registered under its own property path. A single child is
        // registered under the model's `self` path, with the property as the
        // element path (never a cursor path there, which `==` must not touch).
        let root = selfPath
        let paths: [AnyKeyPath] = lock {
            children.flatMap { containerPath, elements in
                elements.filter { $0.value === child }.map { ref, _ in
                    containerPath == root ? ref.elementPath : containerPath
                }
            }
        }
        return paths.map { path in
            storedPropertyName(of: path).map { "\(typeDescription).\($0)" } ?? typeDescription
        }
    }

    /// The first of `places(of:)`.
    func placeDescription(of child: AnyContext) -> String {
        places(of: child).first ?? typeDescription
    }

    /// After a write that stored an already-live `child` under `containerPath` as
    /// `modelRef`: report it as cross-tree, or (once the write or its transaction has
    /// completed) as held by more than one property. Under `ModelOption.singleOwnership`
    /// the new place is then demoted to a reference (see `demoteToReference`).
    func auditStoredLiveChild(_ child: AnyContext, at containerPath: AnyKeyPath, as modelRef: ModelRef, callbacks: inout [() -> Void]) {
        guard auditsOwnership else { return }
        if child.lock !== lock {
            // Under single ownership a store across trees never gets here: it is a
            // reference from the start (`storesAsReferenceLocked`).
            let tree = child.rootParent.typeDescription
            callbacks.append { [self] in
                reportOwnership(.crossTree, model: child.typeDescription, places: [tree, placeDescription(of: child)])
            }
            return
        }
        if child.isDepContext {
            // A dependency model (injected or default) stored in a property.
            let injector = child.parents.first?.typeDescription ?? "?"
            callbacks.append { [self] in
                reportOwnership(.dependencyStoredInProperty, model: child.typeDescription, places: [placeDescription(of: child), injector])
            }
            return
        }
        // Checked once the write, or the transaction it is part of, has completed, so
        // that adding to a new place and removing from the old one in one
        // transaction (a move) is not reported.
        let weakChild = WeakParent(parent: child)
        let enforces = enforcesSingleOwnership
        onPostTransaction(callbacks: &callbacks) { [self] callbacks in
            callbacks.append { [self] in
                guard let child = weakChild.parent, !child.isDestructed else { return }
                if enforces {
                    guard child.isOwned(elsewhereThan: self, at: containerPath, as: modelRef) else { return }
                    // Name the places before the demotion removes this one.
                    var places = child.owningPlaces
                    let place = storedPlaceName(at: containerPath, as: modelRef)
                    if let index = places.firstIndex(of: place) {
                        places.append(places.remove(at: index))
                    }
                    demoteToReference(child, at: containerPath, as: modelRef)
                    if places.count >= 2 {
                        child.reportOwnership(.secondOwner, model: child.typeDescription, places: places)
                    }
                } else {
                    let places = child.owningPlaces
                    guard places.count >= 2 else { return }
                    child.reportOwnership(.secondOwner, model: child.typeDescription, places: places)
                }
            }
        }
    }

    /// `"Type.property"` for the place `containerPath` / `modelRef` names here.
    func storedPlaceName(at containerPath: AnyKeyPath, as modelRef: ModelRef) -> String {
        let path = containerPath == selfPath ? modelRef.elementPath : containerPath
        return storedPropertyName(of: path).map { "\(typeDescription).\($0)" } ?? typeDescription
    }

    /// Whether a property other than `place`'s `containerPath` / `modelRef` holds `self` as
    /// an owning child. Dependency readers don't count. Takes each parent's lock in turn;
    /// call without holding any hierarchy lock.
    func isOwned(elsewhereThan place: AnyContext, at containerPath: AnyKeyPath, as modelRef: ModelRef) -> Bool {
        parents.contains { parent in
            parent.lock {
                parent.children.contains { path, bucket in
                    bucket.contains { ref, child in
                        child === self && !(parent === place && path == containerPath && ref == modelRef)
                    }
                }
            }
        }
    }

    /// Under `ModelOption.singleOwnership`: turns the registration of `child` under
    /// `containerPath` / `modelRef` into a reference, because another place owns it. The
    /// property keeps holding the same live model, but this context stops being its parent
    /// (unless it also owns it through another property), so it no longer keeps it alive or
    /// decides where it sits. Call without holding a hierarchy lock.
    func demoteToReference(_ child: AnyContext, at containerPath: AnyKeyPath, as modelRef: ModelRef) {
        var callbacks: [() -> Void] = []
        lock {
            guard children[containerPath]?[modelRef] === child else { return }
            removeChild(child, at: containerPath, callbacks: &callbacks)
            referencedChildren[containerPath, default: [:]][modelRef] = ReferencedChild(referenceIdentity: child.referenceIdentity, context: child)
            let stillOwnsIt = children.values.contains { bucket in bucket.values.contains { $0 === child } }
            if !stillOwnsIt {
                child.removeParent(self, callbacks: &callbacks)
            }
            // Point the child's registration record back at a place that owns it, so the
            // owner's reconcile keeps taking the fast path for it.
            if child.lock === lock {
                for parent in child.parents {
                    if let (_, ref, position) = parent.registration(of: child) {
                        child.myModelRef = ref
                        child.setRegisteredPosition(position)
                        break
                    }
                }
            }
        }
        runPostLockCallbacks(callbacks)
    }

    /// Where `child` is registered among this context's children, if it is. Takes the lock.
    func registration(of child: AnyContext) -> (path: AnyKeyPath, ref: ModelRef, position: Int)? {
        lock {
            for (path, bucket) in children {
                if let position = bucket.values.firstIndex(where: { $0 === child }) {
                    return (path, bucket.keys[position], position)
                }
            }
            return nil
        }
    }
}
