import SwiftCompilerPlugin
import SwiftSyntax
import SwiftSyntaxBuilder
import SwiftSyntaxMacros

// MARK: - Shared helpers

/// Builds the `_read` / `nonmutating set` / `nonmutating _modify` accessors (or `_read` +
/// `nonmutating set` for willSet/didSet).
///
/// Normal properties use `_read` + `nonmutating _modify` for efficient coroutine-based access
/// and proper observation coalescing, plus a `nonmutating set` for whole-value assignment.
/// The setter matters in a user-written init: a property with no default value has no
/// storage until it is assigned, and `_modify` would have to *read* it first to yield — the
/// setter routes `self.x = value` straight into the construction frame instead.
/// Properties with `willSet`/`didSet` use only `nonmutating set`.
///
/// Both setter paths route pre-anchor writes into the Reference (`_storePendingIfNeeded` /
/// the `[write:]` subscript setter) for user-written inits where the setter fires instead of
/// the init accessor.
///
/// The accessors identify the property to `_ModelSourceBox` by its tracked **index** (the
/// same declaration-order index `@_ModelTracked(index, count:)` carries — the `_State` field
/// order, so `_State._trackedPropertyKeyPaths[index]` is this property's key path), and hand it
/// the projection and write-back as closures (`{ $0.count }` / `{ $0.count = $1 }`): the anchored
/// hot path never forms the `\_State.count` key path. It is still passed, last, as an
/// `@autoclosure` for the consumers that are keyed by key path (the construction frame in a
/// user-written init, a `TestAccess`, undo, the gap shadow) — evaluated only when one of them
/// asks. The init accessors are key-path based as before: they run once per construction.
///
/// Note on the macro-expansion snapshots: once a `set` accessor is present, swift-macro-testing
/// renders the property as computed and drops its `= default` initializer from the expansion
/// text (`var count = 0 {` becomes `var count {`). That is a rendering choice of the test
/// expander only — the compiler keeps the initializer, and the init accessors still fire for
/// defaulted properties (pinned at runtime by `PendingConstructionBoundaryTests`).
///
/// `isFunctionType` properties get a plain `get` instead of `_read`: swift-frontend SIGSEGVs
/// during IRGen when emitting a `_read` (yield-once) coroutine that yields a *function value by
/// value* whose parameter or result is passed indirectly by the Swift calling convention (an
/// aggregate of >4 fields). This is a platform-general `-Onone` bug — reproduced on both
/// `aarch64-unknown-linux-android28` and `arm64-apple-macosx` debug builds (optimised builds
/// inline the coroutine away and don't crash, which is why it first surfaced only in a downstream
/// app's debug Android cross-compile). A plain `get` (which returns a copy of the closure — trivial for
/// a 2-word value) sidesteps it; it calls the same `_$modelSource[read:]` subscript, so observation
/// is unchanged, and the write path (`_modify`, which yields an *address*, not a value) is unaffected.
///
/// The carve-out applies on every compiler version. It was originally gated to Swift 6.3 on the
/// assumption the bug would be fixed in 6.4, but Swift 6.4 (Xcode 27.0) still crashes with the
/// same `ScalarPairTypeInfo<FuncTypeInfo,…>::loadAsTake` signature, and a version gate that
/// re-enables the crash on every new toolchain is worse than a `get` that costs a closure copy.
/// It can't be scoped per-target anyway (the macro runs on the host and can't see the target, and
/// `#if` can't switch between accessor *kinds* inside an accessor block), and it shouldn't be: the
/// bug isn't platform-specific. Revisit only once a toolchain is confirmed to compile the
/// function-typed `_read` (see `testModelClosureProperty` for the expansion).
private func makeGetSet(
    identifier: String,
    index: Int,
    didSet: CodeBlockItemListSyntax?,
    willSet: CodeBlockItemListSyntax?,
    isFunctionType: Bool,
    isExistential: Bool
) -> [AccessorDeclSyntax] {
    // The argument lists shared by every read / write call of this property. An `any`
    // existential property goes through the existential subscripts, which manage a `Model`
    // the value holds as a child (see `ModelSourceBox[existentialWrite:]`).
    let prefix = isExistential ? "existential" : ""
    let readArgs = "\(prefix.isEmpty ? "read" : "\(prefix)Read"): \(index), access: _$modelAccess, get: { $0.\(identifier) }, path: \\_State.\(identifier)"
    let writeArgs = "\(prefix.isEmpty ? "write" : "\(prefix)Write"): \(index), access: _$modelAccess, get: { $0.\(identifier) }, set: { $0.\(identifier) = $1 }, path: \\_State.\(identifier)"

    let readCoroutine: AccessorDeclSyntax =
    """
    _read {
        yield _$modelSource[\(raw: readArgs)]
    }
    """

    let readAccessor: AccessorDeclSyntax
    if isFunctionType {
        readAccessor =
        """
        get {
            _$modelSource[\(raw: readArgs)]
        }
        """
    } else {
        readAccessor = readCoroutine
    }

    let writeAccessor: AccessorDeclSyntax
    if didSet != nil || willSet != nil {
        writeAccessor =
        """
        nonmutating set {
            guard !_$modelSource._storePendingIfNeeded(\\.\(raw: identifier), newValue) else { return }
            let oldValue = _$modelSource[\(raw: readArgs)]
            _ = oldValue
            \(willSet?.trimmed ?? "")
            _$modelSource[\(raw: writeArgs)] = newValue
            \(didSet?.trimmed ?? "")
        }
        """
    } else {
        writeAccessor =
        """
        nonmutating set {
            _$modelSource[\(raw: writeArgs)] = newValue
        }
        """
        let modifyAccessor: AccessorDeclSyntax =
        """
        nonmutating _modify {
            yield &_$modelSource[\(raw: writeArgs)]
        }
        """
        return [readAccessor, writeAccessor, modifyAccessor]
    }

    return [readAccessor, writeAccessor]
}

/// Accessors for a `@ModelRef` property, stored as `ModelRef<T>` in `_State`. They read and
/// write the whole `ModelRef` through the ordinary tracked subscripts (so observation, test
/// tracking and undo see the reference, compared by identity) and unwrap / wrap at the edge.
/// No `_modify`: a reference is replaced, never mutated in place.
private func makeRefGetSet(
    identifier: String,
    index: Int,
    didSet: CodeBlockItemListSyntax?,
    willSet: CodeBlockItemListSyntax?
) -> [AccessorDeclSyntax] {
    let readArgs = "read: \(index), access: _$modelAccess, get: { $0.\(identifier) }, path: \\_State.\(identifier)"
    let writeArgs = "write: \(index), access: _$modelAccess, get: { $0.\(identifier) }, set: { $0.\(identifier) = $1 }, path: \\_State.\(identifier)"

    let readAccessor: AccessorDeclSyntax =
    """
    get {
        _$modelSource[\(raw: readArgs)].wrappedValue
    }
    """

    let writeAccessor: AccessorDeclSyntax
    if didSet != nil || willSet != nil {
        writeAccessor =
        """
        nonmutating set {
            guard !_$modelSource._storePendingIfNeeded(\\.\(raw: identifier), SwiftModel.ModelRef(wrappedValue: newValue)) else { return }
            let oldValue = _$modelSource[\(raw: readArgs)].wrappedValue
            _ = oldValue
            \(willSet?.trimmed ?? "")
            _$modelSource[\(raw: writeArgs)] = SwiftModel.ModelRef(wrappedValue: newValue)
            \(didSet?.trimmed ?? "")
        }
        """
    } else {
        writeAccessor =
        """
        nonmutating set {
            _$modelSource[\(raw: writeArgs)] = SwiftModel.ModelRef(wrappedValue: newValue)
        }
        """
    }
    return [readAccessor, writeAccessor]
}

/// Extracts identifier, willSet, didSet from a `VariableDeclSyntax`.
private func extractPropertyInfo(
    _ property: VariableDeclSyntax
) -> (identifier: String, willSet: CodeBlockItemListSyntax?, didSet: CodeBlockItemListSyntax?)? {
    guard property.isValidForObservation, let identifierToken = property.identifier else { return nil }
    let identifier = identifierToken.text
    if property.hasMacroApplication("_ModelIgnored") { return nil }

    var didSet: CodeBlockItemListSyntax?
    var willSet: CodeBlockItemListSyntax?
    for binding in property.bindings {
        guard let accessors = binding.accessorBlock?.accessors.as(AccessorDeclListSyntax.self) else { continue }
        for accessor in accessors {
            if accessor.accessorSpecifier.text == "didSet" { didSet = accessor.body?.statements }
            if accessor.accessorSpecifier.text == "willSet" { willSet = accessor.body?.statements }
        }
    }

    return (identifier, willSet, didSet)
}

/// Extracts the (index, count) arguments from `@_ModelTracked(index, count: count)`.
private func extractPositionArgs(_ node: AttributeSyntax) -> (index: Int, count: Int)? {
    guard let args = node.arguments?.as(LabeledExprListSyntax.self),
          args.count >= 2 else { return nil }
    let argArray = Array(args)
    guard let indexExpr = argArray[0].expression.as(IntegerLiteralExprSyntax.self),
          let countExpr = argArray[1].expression.as(IntegerLiteralExprSyntax.self),
          let index = Int(indexExpr.literal.text),
          let count = Int(countExpr.literal.text) else {
        return nil
    }
    return (index, count)
}

// MARK: - Position roles

private enum PositionRole {
    case only       // count == 1: initializes both _$modelAccess and _$modelSource
    case first      // index == 0: initializes _$modelAccess
    case middle(Int) // 0 < index < count-1: initializes _$privateN (Void peer)
    case last       // index == count-1: initializes _$modelSource

    init(index: Int, count: Int) {
        if count == 1 {
            self = .only
        } else if index == 0 {
            self = .first
        } else if index == count - 1 {
            self = .last
        } else {
            self = .middle(index)
        }
    }
}

// MARK: - Unified tracked macro

/// Accessor macro for `@Model` tracked properties.
///
/// Applied by `@Model`'s `MemberAttributeMacro` as `@_ModelTracked(index, count: count)`.
/// Position-aware init accessors enable the compiler-synthesized memberwise init,
/// which is always visible to `#Preview` (unlike macro-generated explicit inits).
public struct ModelTrackedMacro: AccessorMacro, PeerMacro {

    public static func expansion<C: MacroExpansionContext, D: DeclSyntaxProtocol>(
        of node: AttributeSyntax, providingAccessorsOf declaration: D, in context: C
    ) throws -> [AccessorDeclSyntax] {
        guard let property = declaration.as(VariableDeclSyntax.self),
              let (identifier, willSet, didSet) = extractPropertyInfo(property),
              let (index, count) = extractPositionArgs(node)
        else { return [] }

        let role = PositionRole(index: index, count: count)
        let initAccessor: AccessorDeclSyntax
        // A `@ModelRef` property is stored as `ModelRef<T>` in `_State`.
        let isRef = property.isModelRef
        let stored = isRef ? "SwiftModel.ModelRef(wrappedValue: newValue)" : "newValue"

        switch role {
        case .only:
            initAccessor =
            """
            @storageRestrictions(initializes: _$modelAccess, _$modelSource)
            init(newValue) {
                _$modelAccess = _ModelAccessBox()
                _ModelSourceBox<Self>._threadLocalStoreFirst(\\.\(raw: identifier), \(raw: stored))
                _$modelSource = ._popFromThreadLocal(Self._makeState)
            }
            """
        case .first:
            initAccessor =
            """
            @storageRestrictions(initializes: _$modelAccess)
            init(newValue) {
                _$modelAccess = _ModelAccessBox()
                _ModelSourceBox<Self>._threadLocalStoreFirst(\\.\(raw: identifier), \(raw: stored))
            }
            """
        case .middle(let idx):
            initAccessor =
            """
            @storageRestrictions(initializes: _$private\(raw: idx))
            init(newValue) {
                _$private\(raw: idx) = ()
                _ModelSourceBox<Self>._threadLocalStoreOrLatest(\\.\(raw: identifier), \(raw: stored))
            }
            """
        case .last:
            initAccessor =
            """
            @storageRestrictions(initializes: _$modelSource)
            init(newValue) {
                _$modelSource = _ModelSourceBox<Self>._threadLocalStoreAndPop(\\.\(raw: identifier), \(raw: stored), Self._makeState)
            }
            """
        }

        if isRef {
            return [initAccessor] + makeRefGetSet(identifier: identifier, index: index, didSet: didSet, willSet: willSet)
        }
        return [initAccessor] + makeGetSet(identifier: identifier, index: index, didSet: didSet, willSet: willSet, isFunctionType: property.hasFunctionType, isExistential: property.hasExistentialType)
    }

    public static func expansion<C: MacroExpansionContext, D: DeclSyntaxProtocol>(
        of node: AttributeSyntax, providingPeersOf declaration: D, in context: C
    ) throws -> [DeclSyntax] {
        guard let property = declaration.as(VariableDeclSyntax.self),
              property.isValidForObservation,
              property.identifier != nil,
              let (index, count) = extractPositionArgs(node)
        else { return [] }

        let role = PositionRole(index: index, count: count)

        // Only middle properties need a Void peer for init-accessor ordering.
        guard case .middle(let idx) = role else { return [] }

        return ["var _$private\(raw: idx): Void"]
    }

}
