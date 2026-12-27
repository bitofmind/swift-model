import IssueReporting

/// Something held in a way that isn't allowed, since every model has a single owner: the
/// property that first holds it. Reported as an issue, once per anchored hierarchy.
struct OwnershipViolation: Hashable, Sendable {
    enum Kind: Sendable {
        /// A model held by a second property once the write (or the enclosing transaction)
        /// completed. That property only points at it.
        case secondOwner
        /// A model anchored in one hierarchy stored in a property of another.
        case crossTree
    }

    var kind: Kind
    /// The type of the model it is about.
    var model: String
    /// The places involved, e.g. `"TwoLists.left"`, the owner first.
    var places: [String]

    var message: String {
        switch kind {
        case .secondOwner:
            let others = places.dropFirst().joined(separator: " and ")
            return "\(model) is held by \(places.joined(separator: " and ")). A model has a single owner: \(places[0]) owns it, so \(others) should point at it with @ModelRef."
        case .crossTree:
            return "\(model), anchored in another hierarchy (\(places[0])), is stored in \(places[1]). A model has a single owner and can't be owned across anchored hierarchies: point at it with @ModelRef."
        }
    }
}

extension AnyContext {
    func reportOwnershipViolation(_ kind: OwnershipViolation.Kind, model: String, places: [String]) {
        let violation = OwnershipViolation(kind: kind, model: model, places: places)
        // Once per hierarchy: a holder written per frame would otherwise report on every write.
        if rootParent.insertReportedOwnershipViolation(violation) {
            reportIssue(violation.message)
        }
    }

    /// The property that owns `self`, as `"ParentType.property"`. Takes the hierarchy lock.
    var owningPlaces: [String] {
        parent?.places(of: self) ?? []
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

    /// `"Type.property"` for the place `containerPath` / `modelRef` names here.
    func storedPlaceName(at containerPath: AnyKeyPath, as modelRef: ModelRef) -> String {
        let path = containerPath == selfPath ? modelRef.elementPath : containerPath
        return storedPropertyName(of: path).map { "\(typeDescription).\($0)" } ?? typeDescription
    }
}
