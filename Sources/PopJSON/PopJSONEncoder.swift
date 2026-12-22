#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#elseif canImport(Android)
import Android
#elseif canImport(ucrt)
import ucrt
#endif
#if canImport(FoundationEssentials)
public import FoundationEssentials
#else
public import Foundation
#endif

/// High-performance, pure-Swift `Codable` JSON encoder that streams UTF-8 bytes
/// directly into a single contiguous raw buffer with zero intermediate DOM.
private struct EncoderOptionFlags: OptionSet, Sendable {
    let rawValue: UInt8

    static let keyStrategy = EncoderOptionFlags(rawValue: 1 << 0)
    static let nonConformingFloat = EncoderOptionFlags(rawValue: 1 << 1)
}

/// Immutable cold-path configuration storage allocated lazily only when a
/// non-default closure, key strategy, non-conforming float strategy, or
/// non-empty `userInfo` is configured.
private final class EncoderRareOptions: @unchecked Sendable {
    let customDate: (@Sendable (Date, any Encoder) throws -> Void)?
    let customData: (@Sendable (Data, any Encoder) throws -> Void)?
    let keyStrategy: PopJSONEncoder.KeyEncodingStrategy
    let nonConformingFloatStrategy: PopJSONEncoder.NonConformingFloatEncodingStrategy
    let userInfo: [CodingUserInfoKey: any Sendable]
    let bridgedUserInfo: [CodingUserInfoKey: Any]?

    init(
        customDate: (@Sendable (Date, any Encoder) throws -> Void)? = nil,
        customData: (@Sendable (Data, any Encoder) throws -> Void)? = nil,
        keyStrategy: PopJSONEncoder.KeyEncodingStrategy = .useDefaultKeys,
        nonConformingFloatStrategy: PopJSONEncoder.NonConformingFloatEncodingStrategy = .throw,
        userInfo: [CodingUserInfoKey: any Sendable] = [:]
    ) {
        self.customDate = customDate
        self.customData = customData
        self.keyStrategy = keyStrategy
        self.nonConformingFloatStrategy = nonConformingFloatStrategy
        self.userInfo = userInfo
        self.bridgedUserInfo = userInfo.isEmpty ? nil : userInfo.mapValues { $0 }
    }
}

public struct PopJSONEncoder: Sendable {
    /// The strategy to use for encoding `Date` values.
    public enum DateEncodingStrategy: Sendable {
        /// Defer to `Date` for encoding (seconds since Apple reference date).
        case deferredToDate
        /// Encode `Date` as a UNIX timestamp in seconds since 1970.
        case secondsSince1970
        /// Encode `Date` as a UNIX timestamp in milliseconds since 1970.
        case millisecondsSince1970
        /// Encode `Date` as an ISO-8601 formatted UTC string (`YYYY-MM-DDTHH:MM:SSZ`).
        case iso8601
        /// Encode `Date` using a custom closure.
        case custom(@Sendable (Date, any Encoder) throws -> Void)
    }

    /// The strategy to use for encoding `Data` values.
    public enum DataEncodingStrategy: Sendable {
        /// Encode `Data` as a standard RFC 4648 Base64 string.
        case base64
        /// Defer to `Data` for encoding (array of byte integers).
        case deferredToData
        /// Encode `Data` using a custom closure.
        case custom(@Sendable (Data, any Encoder) throws -> Void)
    }

    /// The strategy to use for automatically changing the value of keys before encoding.
    public enum KeyEncodingStrategy: Sendable {
        /// Use the keys specified by each type without conversion.
        case useDefaultKeys
        /// Convert from `camelCase` Swift keys to `snake_case` JSON keys (matching `Foundation`).
        case convertToSnakeCase
        /// Convert each key using a custom closure. As in Foundation, a string
        /// dictionary entry replaces the field or array index introducing the
        /// dictionary in this callback. The encoder's own codingPath stays intact.
        case custom(@Sendable ([any CodingKey]) -> any CodingKey)
    }

    /// The strategy to use for encoding non-conforming IEEE-754 floating-point values (`+∞`, `-∞`, `NaN`).
    public enum NonConformingFloatEncodingStrategy: Sendable, Equatable {
        /// Throw an `EncodingError.invalidValue` upon encountering non-conforming floating-point values.
        case `throw`
        /// Encode non-conforming floating-point values as the specified JSON strings.
        case convertToString(positiveInfinity: String, negativeInfinity: String, nan: String)
    }

    public struct OutputFormatting: OptionSet, Sendable {
        public let rawValue: UInt
        public init(rawValue: UInt) { self.rawValue = rawValue }

        /// Escape forward slashes (`/`) as `\/`.
        public static let escapeSlashes = OutputFormatting(rawValue: 1 << 0)
        /// Format output with newlines and 4-space indentation (or 2 spaces when `.indentationTwoSpaces` is also set).
        public static let prettyPrinted = OutputFormatting(rawValue: 1 << 1)
        /// Format output with newlines and 2-space indentation (implies `.prettyPrinted`).
        public static let indentationTwoSpaces = OutputFormatting(rawValue: 1 << 2)
        /// Sort object keys lexicographically by unescaped UTF-8 code units.
        public static let sortedKeys = OutputFormatting(rawValue: 1 << 3)
        /// Escape all non-ASCII Unicode scalars as `\uXXXX` (and UTF-16 surrogate pairs for non-BMP scalars).
        public static let escapeUnicode = OutputFormatting(rawValue: 1 << 4)
        /// Append a trailing LF (`\n`) byte at the end of the encoded JSON document.
        public static let newlineAtEnd = OutputFormatting(rawValue: 1 << 5)
    }

    private var rareOptions: EncoderRareOptions? = nil
    private var optionFlags: EncoderOptionFlags = []
    private var fastDateTag: FastDateStrategyTag = .deferredToDate
    private var fastDataTag: FastDataStrategyTag = .base64
    /// Formatting options controlling output readability, key order, and string escaping.
    public var outputFormatting: OutputFormatting = []

    /// The strategy to use in encoding dates. Defaults to `.deferredToDate`.
    public var dateEncodingStrategy: DateEncodingStrategy {
        get {
            switch fastDateTag {
            case .deferredToDate: return .deferredToDate
            case .secondsSince1970: return .secondsSince1970
            case .millisecondsSince1970: return .millisecondsSince1970
            case .iso8601: return .iso8601
            case .custom:
                if let fn = rareOptions?.customDate { return .custom(fn) }
                return .deferredToDate
            }
        }
        set {
            switch newValue {
            case .deferredToDate:
                fastDateTag = .deferredToDate
                if rareOptions != nil { updateRareOptions(customDate: .set(nil)) }
            case .secondsSince1970:
                fastDateTag = .secondsSince1970
                if rareOptions != nil { updateRareOptions(customDate: .set(nil)) }
            case .millisecondsSince1970:
                fastDateTag = .millisecondsSince1970
                if rareOptions != nil { updateRareOptions(customDate: .set(nil)) }
            case .iso8601:
                fastDateTag = .iso8601
                if rareOptions != nil { updateRareOptions(customDate: .set(nil)) }
            case .custom(let fn):
                fastDateTag = .custom
                updateRareOptions(customDate: .set(fn))
            }
        }
    }

    /// The strategy to use in encoding binary data. Defaults to `.base64`.
    public var dataEncodingStrategy: DataEncodingStrategy {
        get {
            switch fastDataTag {
            case .base64: return .base64
            case .deferredToData: return .deferredToData
            case .custom:
                if let fn = rareOptions?.customData { return .custom(fn) }
                return .base64
            }
        }
        set {
            switch newValue {
            case .base64:
                fastDataTag = .base64
                if rareOptions != nil { updateRareOptions(customData: .set(nil)) }
            case .deferredToData:
                fastDataTag = .deferredToData
                if rareOptions != nil { updateRareOptions(customData: .set(nil)) }
            case .custom(let fn):
                fastDataTag = .custom
                updateRareOptions(customData: .set(fn))
            }
        }
    }

    /// The strategy to use for encoding keys. Defaults to `.useDefaultKeys`.
    public var keyEncodingStrategy: KeyEncodingStrategy {
        get { rareOptions?.keyStrategy ?? .useDefaultKeys }
        set {
            if case .useDefaultKeys = newValue {
                optionFlags.remove(.keyStrategy)
                if rareOptions != nil { updateRareOptions(keyStrategy: .set(newValue)) }
            } else {
                optionFlags.insert(.keyStrategy)
                updateRareOptions(keyStrategy: .set(newValue))
            }
        }
    }

    /// The strategy to use in encoding non-conforming numbers. Defaults to `.throw`.
    public var nonConformingFloatEncodingStrategy: NonConformingFloatEncodingStrategy {
        get { rareOptions?.nonConformingFloatStrategy ?? .throw }
        set {
            if case .throw = newValue {
                optionFlags.remove(.nonConformingFloat)
                if rareOptions != nil { updateRareOptions(nonConformingFloatStrategy: .set(newValue)) }
            } else {
                optionFlags.insert(.nonConformingFloat)
                updateRareOptions(nonConformingFloatStrategy: .set(newValue))
            }
        }
    }

    /// Contextual user-provided information for use during encoding.
    public var userInfo: [CodingUserInfoKey: any Sendable] {
        get { rareOptions?.userInfo ?? [:] }
        set {
            if newValue.isEmpty && rareOptions == nil { return }
            updateRareOptions(userInfo: .set(newValue))
        }
    }

    private mutating func updateRareOptions(
        customDate: OptionPatch<(@Sendable (Date, any Encoder) throws -> Void)?> = .keep,
        customData: OptionPatch<(@Sendable (Data, any Encoder) throws -> Void)?> = .keep,
        keyStrategy: OptionPatch<KeyEncodingStrategy> = .keep,
        nonConformingFloatStrategy: OptionPatch<NonConformingFloatEncodingStrategy> = .keep,
        userInfo: OptionPatch<[CodingUserInfoKey: any Sendable]> = .keep
    ) {
        let cur = rareOptions
        let cd: (@Sendable (Date, any Encoder) throws -> Void)? = switch customDate {
        case .keep: cur?.customDate
        case .set(let v): v
        }
        let cb: (@Sendable (Data, any Encoder) throws -> Void)? = switch customData {
        case .keep: cur?.customData
        case .set(let v): v
        }
        let k: KeyEncodingStrategy = switch keyStrategy {
        case .keep: cur?.keyStrategy ?? .useDefaultKeys
        case .set(let v): v
        }
        let f: NonConformingFloatEncodingStrategy = switch nonConformingFloatStrategy {
        case .keep: cur?.nonConformingFloatStrategy ?? .throw
        case .set(let v): v
        }
        let u: [CodingUserInfoKey: any Sendable] = switch userInfo {
        case .keep: cur?.userInfo ?? [:]
        case .set(let v): v
        }
        if optionFlags.isEmpty && cd == nil && cb == nil && u.isEmpty {
            rareOptions = nil
        } else {
            rareOptions = EncoderRareOptions(
                customDate: cd,
                customData: cb,
                keyStrategy: k,
                nonConformingFloatStrategy: f,
                userInfo: u
            )
        }
    }

    public init() {}

    public func encode<T: Encodable>(_ value: T) throws -> Data {
        if rareOptions == nil && (outputFormatting.rawValue & PopJSONFormatter.postFormatMask) == 0 {
            return try Self.encodeCore(
                value,
                escapeSlashes: outputFormatting.contains(.escapeSlashes),
                escapeUnicode: outputFormatting.contains(.escapeUnicode),
                rarePtr: nil,
                originalPathKeys: nil,
                activeOptionFlags: [],
                fastDateTag: fastDateTag,
                fastDataTag: fastDataTag,
                formatting: []
            )
        }
        return try encodeSlow(value)
    }

    @inline(never)
    private func encodeSlow<T: Encodable>(_ value: T) throws -> Data {
        let rare = rareOptions
        let flags = optionFlags
        let fDate = fastDateTag
        let fData = fastDataTag
        let fmt = outputFormatting
        return try withExtendedLifetime(rare) {
            let rarePtr: UnsafeRawPointer? = rare.map { UnsafeRawPointer(Unmanaged.passUnretained($0).toOpaque()) }
            var originalPathKeys: [any CodingKey] = []
            return try withUnsafeMutablePointer(to: &originalPathKeys) { origKeysPtr in
                try Self.encodeCore(
                    value,
                    escapeSlashes: fmt.contains(.escapeSlashes),
                    escapeUnicode: fmt.contains(.escapeUnicode),
                    rarePtr: rarePtr,
                    originalPathKeys: flags.contains(.keyStrategy) ? origKeysPtr : nil,
                    activeOptionFlags: flags,
                    fastDateTag: fDate,
                    fastDataTag: fData,
                    formatting: fmt
                )
            }
        }
    }

    @inline(__always)
    private static func encodeCore<T: Encodable>(
        _ value: T,
        escapeSlashes: Bool,
        escapeUnicode: Bool,
        rarePtr: UnsafeRawPointer?,
        originalPathKeys: UnsafeMutablePointer<[any CodingKey]>?,
        activeOptionFlags: EncoderOptionFlags,
        fastDateTag: FastDateStrategyTag,
        fastDataTag: FastDataStrategyTag,
        formatting: OutputFormatting
    ) throws -> Data {
        try withUnsafeTemporaryAllocation(of: PopJSONEncodingState.ScopeMeta.self, capacity: 64) { metaBuf in
            try withUnsafeTemporaryAllocation(of: PopJSONEncodingState.EncodePathStep.self, capacity: 64) { pathBuf in
                var state = PopJSONEncodingState(
                    escapeSlashes: escapeSlashes,
                    escapeUnicode: escapeUnicode,
                    rareOptions: rarePtr,
                    originalPathKeys: originalPathKeys,
                    optionFlags: activeOptionFlags,
                    fastDateTag: fastDateTag,
                    fastDataTag: fastDataTag,
                    scopeMeta: metaBuf.baseAddress!,
                    inlinePath: pathBuf.baseAddress!
                )
                defer { state.deallocate() }
                return try withUnsafeMutablePointer(to: &state) { statePtr in
                    try PopJSONEncodingState.encodeRoot(value, state: statePtr)
                    if (formatting.rawValue & PopJSONFormatter.postFormatMask) == 0 {
                        return statePtr.pointee.raw.finishData()
                    }
                    return Self.finalizeFormatted(statePtr: statePtr, formatting: formatting)
                }
            }
        }
    }

    @inline(never)
    private static func finalizeFormatted(
        statePtr: UnsafeMutablePointer<PopJSONEncodingState>,
        formatting: OutputFormatting
    ) -> Data {
        PopJSONFormatter.finalizeCompactBuffer(&statePtr.pointee.raw, formatting: formatting)
    }
}

private protocol _PopJSONStringDictionaryEncodableMarker {
    func _encodePopStringDictionary(state: UnsafeMutablePointer<PopJSONEncodingState>, replacingParent: Bool) throws
}

extension Dictionary: _PopJSONStringDictionaryEncodableMarker where Key == String, Value: Encodable {
    fileprivate func _encodePopStringDictionary(state: UnsafeMutablePointer<PopJSONEncodingState>, replacingParent: Bool) throws {
        let (depth, _) = state.pointee.openObject()
        for (k, v) in self {
            let cp = state.pointee.checkpoint(depth: depth)
            _ = state.pointee.writeKeyedPrefixUnchecked(depth: depth, key: k)
            state.pointee.setOriginalKeyPathStep(
                at: depth, key: PopCodingKey(stringValue: k), replacingParent: replacingParent
            )
            do {
                try PopJSONEncodingState.encodeValue(v, state: state, source: .currentPath)
            } catch {
                state.pointee.rollback(to: cp, depth: depth)
                throw error
            }
        }
        state.pointee.closeToCount(depth)
    }
}

// MARK: - Stack-Hosted Single-Pass Encoding State (Zero Class Alloc / Zero ARC / Zero Exclusivity)

private struct PopJSONEncodingState {
    static let flagAwaitingValue: UInt8 = 1 << 0
    static let flagStructuralError: UInt8 = 1 << 1
    static let flagSlowScopeMask: UInt8 = flagAwaitingValue | flagStructuralError
    static let wideKeyTableThreshold = 16
    static let midScopeCompactMinBytes = 262_144

    struct ScopeMeta {
        var generation: UInt32
        var keyTableSlot: Int32
        var startOffset: Int
        var elementCount: Int
        var keyBloom: UInt64
    }

    struct OverflowScope {
        var isObject: Bool
        var hasElements: Bool
        var generation: UInt32
        var keyTableSlot: Int32
        var startOffset: Int
        var elementCount: Int
        var keyBloom: UInt64
    }

    struct EncodePathStep {
        // >= 0: byte offset of encoded `"..."` key in `raw.buffer`
        // -1: array index stored in `intValue`
        // -2: original CodingKey stored in `originalPathKeys[intValue]`
        // -3: dictionary key replacing the preceding step only in custom key callbacks
        var keyByteOffset: Int
        var intValue: Int
        var hasIntValue: Bool
    }

    struct DeadRange {
        var start: Int // relative to scope `startOffset`
        var end: Int   // relative to scope `startOffset` (includes trailing ',')
    }

    struct KeyBucket {
        var keyOffset: Int  // byte offset relative to scope `startOffset` (>= 1); 0 = empty
        var keyLen: Int32   // encoded key byte length including quotes
        var hash32: UInt32
    }

    struct EncoderKeyTable {
        var buckets: UnsafeMutablePointer<KeyBucket>?
        var capacity: Int
        var count: Int
        var deadRanges: UnsafeMutablePointer<DeadRange>?
        var deadCount: Int
        var deadCap: Int
        var deadBytes: Int
        var ownerDepth: Int // -1 when free in pool
    }

    struct KeyPrefix {
        let memberStart: Int
        let keyStart: Int
        let keyLen: Int
    }

    struct Checkpoint {
        let rawCount: Int
        let scopeDepth: Int
        let scopeIsObject: UInt64
        let scopeHasElements: UInt64
        let overflowCount: Int
        let activeOverflowHadElements: Bool
        let activeElementCount: Int
        let flags: UInt8
    }

    var raw: RawJSONBuffer
    let rareOptions: UnsafeRawPointer?
    let originalPathKeys: UnsafeMutablePointer<[any CodingKey]>?
    let optionFlags: EncoderOptionFlags
    let fastDateTag: FastDateStrategyTag
    let fastDataTag: FastDataStrategyTag

    // Zero-allocation LIFO scope stack for nesting depth <= 64 (100% trivial, zero ARC).
    var scopeDepth: Int = 0
    var scopeIsObject: UInt64 = 0
    var scopeHasElements: UInt64 = 0
    let scopeMeta: UnsafeMutablePointer<ScopeMeta>
    let inlinePath: UnsafeMutablePointer<EncodePathStep>
    var overflowScopes: UnsafeMutablePointer<OverflowScope>? = nil
    var overflowCount: Int = 0
    var overflowCap: Int = 0
    var overflowPath: UnsafeMutablePointer<EncodePathStep>? = nil
    var overflowPathCap: Int = 0
    var keyTablePool: UnsafeMutablePointer<EncoderKeyTable>? = nil
    var keyTablePoolCount: Int = 0
    var keyTablePoolCap: Int = 0
    var nextGeneration: UInt32 = 1
    var flags: UInt8 = 0
    var structuralErrorMessage: StaticString? = nil

    init(
        escapeSlashes: Bool,
        escapeUnicode: Bool,
        rareOptions: UnsafeRawPointer?,
        originalPathKeys: UnsafeMutablePointer<[any CodingKey]>?,
        optionFlags: EncoderOptionFlags,
        fastDateTag: FastDateStrategyTag,
        fastDataTag: FastDataStrategyTag,
        scopeMeta: UnsafeMutablePointer<ScopeMeta>,
        inlinePath: UnsafeMutablePointer<EncodePathStep>
    ) {
        self.raw = RawJSONBuffer(initialCapacity: 512, escapeSlashes: escapeSlashes, escapeUnicode: escapeUnicode)
        self.rareOptions = rareOptions
        self.originalPathKeys = originalPathKeys
        self.optionFlags = optionFlags
        self.fastDateTag = fastDateTag
        self.fastDataTag = fastDataTag
        self.scopeMeta = scopeMeta
        self.inlinePath = inlinePath
    }

    @inline(__always)
    var hasKeyStrategy: Bool { optionFlags.contains(.keyStrategy) }

    @inline(__always)
    var hasNonConformingFloat: Bool { optionFlags.contains(.nonConformingFloat) }

    @inline(__always)
    var rare: EncoderRareOptions? {
        rareOptions.map { Unmanaged<EncoderRareOptions>.fromOpaque($0).takeUnretainedValue() }
    }

    @inline(__always)
    var currentUserInfo: [CodingUserInfoKey: Any] {
        rare?.bridgedUserInfo ?? [:]
    }

    @inline(never)
    func transformKey<Key: CodingKey>(_ key: Key, depth: Int) -> String {
        switch rare?.keyStrategy ?? .useDefaultKeys {
        case .useDefaultKeys:
            return key.stringValue
        case .convertToSnakeCase:
            return PopJSONKeyTransform.convertToSnakeCase(key.stringValue)
        case .custom(let fn):
            var path = materializeCodingPath(depth: depth, forKeyStrategy: true)
            path.append(key)
            return fn(path).stringValue
        }
    }

    @inline(never)
    mutating func setOriginalKeyPathStep(at depth: Int, key: any CodingKey, replacingParent: Bool = false) {
        guard let keys = originalPathKeys else { return }
        if depth < keys.pointee.count {
            keys.pointee[depth] = key
        } else {
            while keys.pointee.count < depth {
                keys.pointee.append(PopCodingKey(intValue: 0))
            }
            keys.pointee.append(key)
        }
        setPathStep(at: depth, keyByteOffset: replacingParent ? -3 : -2, intValue: depth, hasIntValue: false)
    }

    mutating func deallocate() {
        raw.deallocate()
        if let ov = overflowScopes {
            free(ov)
            overflowScopes = nil
            overflowCount = 0
            overflowCap = 0
        }
        if let ovp = overflowPath {
            free(ovp)
            overflowPath = nil
            overflowPathCap = 0
        }
        if let pool = keyTablePool {
            for i in 0..<keyTablePoolCount {
                if let b = pool[i].buckets {
                    free(b)
                }
                if let d = pool[i].deadRanges {
                    free(d)
                }
            }
            free(pool)
            keyTablePool = nil
            keyTablePoolCount = 0
            keyTablePoolCap = 0
        }
    }

    @inline(__always)
    var hasStructuralError: Bool { (flags & Self.flagStructuralError) != 0 }

    @inline(__always)
    var awaitingValue: Bool {
        get { (flags & Self.flagAwaitingValue) != 0 }
        set {
            if newValue { flags |= Self.flagAwaitingValue }
            else { flags &= ~Self.flagAwaitingValue }
        }
    }

    @inline(never)
    private mutating func appendOverflowScope(_ scope: OverflowScope) {
        if overflowCount == overflowCap {
            let newCap = max(16, overflowCap &* 2)
            let bytes = newCap &* MemoryLayout<OverflowScope>.stride
            let ptr: UnsafeMutableRawPointer?
            if let existing = overflowScopes {
                ptr = realloc(existing, bytes)
            } else {
                ptr = malloc(bytes)
            }
            guard let ptr else { fatalError("PopJSONEncodingState overflow allocation failed") }
            overflowScopes = ptr.assumingMemoryBound(to: OverflowScope.self)
            overflowCap = newCap
        }
        overflowScopes![overflowCount] = scope
        overflowCount &+= 1
    }

    @inline(__always)
    mutating func setPathStep(at depth: Int, keyByteOffset: Int, intValue: Int, hasIntValue: Bool) {
        let step = EncodePathStep(keyByteOffset: keyByteOffset, intValue: intValue, hasIntValue: hasIntValue)
        if depth < 64 {
            inlinePath[depth] = step
        } else {
            setOverflowPathStep(at: depth, step: step)
        }
    }

    @inline(never)
    private mutating func setOverflowPathStep(at depth: Int, step: EncodePathStep) {
        let idx = depth &- 64
        if idx >= overflowPathCap {
            let newCap = max(16, max(overflowPathCap &* 2, idx &+ 1))
            let bytes = newCap &* MemoryLayout<EncodePathStep>.stride
            let ptr: UnsafeMutableRawPointer?
            if let existing = overflowPath {
                ptr = realloc(existing, bytes)
            } else {
                ptr = malloc(bytes)
            }
            guard let ptr else { fatalError("PopJSONEncodingState path allocation failed") }
            overflowPath = ptr.assumingMemoryBound(to: EncodePathStep.self)
            overflowPathCap = newCap
        }
        overflowPath![idx] = step
    }

    @inline(never)
    private static func decodeEncodedJSONKey(in buf: UnsafePointer<UInt8>, at keyStart: Int, limit: Int) -> String {
        guard keyStart >= 0 && keyStart < limit && buf[keyStart] == 0x22 else { return "" }
        let scanned = JSONByteScanner.skipCompactJSONString(in: buf, from: keyStart, limit: limit)
        let contentStart = keyStart &+ 1
        let contentLen = max(0, (scanned.end &- 1) &- contentStart)
        if contentLen == 0 { return "" }
        let src = buf.advanced(by: contentStart)
        if !scanned.hasEscapes {
            return String(decoding: UnsafeBufferPointer(start: src, count: contentLen), as: UTF8.self)
        }
        return withUnsafeTemporaryAllocation(of: UInt8.self, capacity: contentLen) { out in
            let outLen = JSONByteScanner.unescapeValidatedJSONString(src: src, length: contentLen, into: out.baseAddress!)
            return String(decoding: UnsafeBufferPointer(start: out.baseAddress!, count: outLen), as: UTF8.self)
        }
    }

    @inline(never)
    func materializeCodingPath(depth: Int, forKeyStrategy: Bool = false) -> [any CodingKey] {
        guard depth > 0 else { return [] }
        var path: [any CodingKey] = []
        path.reserveCapacity(depth)
        var i = 0
        while i < depth {
            let step: EncodePathStep
            if i < 64 {
                step = inlinePath[i]
            } else if let ovp = overflowPath, (i &- 64) < overflowPathCap {
                step = ovp[i &- 64]
            } else {
                step = EncodePathStep(keyByteOffset: -1, intValue: 0, hasIntValue: true)
            }
            if step.keyByteOffset >= 0 {
                let key = Self.decodeEncodedJSONKey(in: raw.buffer, at: step.keyByteOffset, limit: raw.count)
                path.append(PopCodingKey(stringValue: key, intValue: step.hasIntValue ? step.intValue : nil))
            } else if step.keyByteOffset <= -2, let orig = originalPathKeys {
                if forKeyStrategy && step.keyByteOffset == -3 { _ = path.popLast() }
                path.append(orig.pointee[step.intValue])
            } else {
                path.append(PopCodingKey(intValue: step.intValue))
            }
            i &+= 1
        }
        return path
    }

    // MARK: - Scope Management & Transactional Rollback

    @inline(__always)
    private func isObject(at depth: Int) -> Bool {
        if depth < 64 {
            return (scopeIsObject & (UInt64(1) &<< depth)) != 0
        }
        return overflowScopes![depth &- 64].isObject
    }

    @inline(__always)
    private func generation(at depth: Int) -> UInt32 {
        if depth < 64 {
            return scopeMeta[depth].generation
        }
        return overflowScopes![depth &- 64].generation
    }

    @inline(__always)
    private func startOffset(at depth: Int) -> Int {
        if depth < 64 {
            return scopeMeta[depth].startOffset
        }
        return overflowScopes![depth &- 64].startOffset
    }

    @inline(__always)
    func elementCountUnchecked(at depth: Int) -> Int {
        if depth < 64 {
            return scopeMeta[depth].elementCount
        }
        return overflowScopes![depth &- 64].elementCount
    }

    @inline(__always)
    func elementCount(at depth: Int, generation: UInt32) -> Int {
        guard isActiveScope(depth: depth, generation: generation) else {
            return 0
        }
        return elementCountUnchecked(at: depth)
    }

    @inline(__always)
    mutating func incrementElementCount(at depth: Int) {
        if depth < 64 {
            scopeMeta[depth].elementCount &+= 1
        } else {
            overflowScopes![depth &- 64].elementCount &+= 1
        }
    }

    @inline(__always)
    func isActiveScope(depth: Int, generation: UInt32) -> Bool {
        guard depth >= 0 && depth < scopeDepth && !hasStructuralError else {
            return false
        }
        if depth < 64 {
            return scopeMeta[depth].generation == generation
        }
        return overflowScopes![depth &- 64].generation == generation
    }

    @inline(never)
    func buildStructuralError() -> EncodingError {
        let msg = structuralErrorMessage ?? "Invalid JSON container structure"
        return EncodingError.invalidValue("", .init(codingPath: materializeCodingPath(depth: scopeDepth), debugDescription: "\(msg)"))
    }

    @inline(never)
    @discardableResult
    mutating func recordStructuralError(_ message: StaticString) -> EncodingError {
        if !hasStructuralError {
            flags |= Self.flagStructuralError
            structuralErrorMessage = message
        }
        return buildStructuralError()
    }

    @inline(never)
    private mutating func failInactiveScope() -> EncodingError {
        recordStructuralError("Cannot encode into a closed, superseded, or conflicting container")
    }

    @inline(__always)
    mutating func openObject() -> (depth: Int, generation: UInt32) {
        let start = raw.count
        raw.writeByte(0x7B) // '{'
        let d = scopeDepth
        let gen = nextGeneration
        nextGeneration = gen == UInt32.max ? 1 : (gen &+ 1)
        if d < 64 {
            let bit = UInt64(1) &<< d
            scopeIsObject |= bit
            scopeHasElements &= ~bit
            scopeMeta[d] = ScopeMeta(generation: gen, keyTableSlot: -1, startOffset: start, elementCount: 0, keyBloom: 0)
        } else {
            appendOverflowScope(OverflowScope(isObject: true, hasElements: false, generation: gen, keyTableSlot: -1, startOffset: start, elementCount: 0, keyBloom: 0))
        }
        scopeDepth = d &+ 1
        return (d, gen)
    }

    @inline(__always)
    mutating func openArray() -> (depth: Int, generation: UInt32) {
        let start = raw.count
        raw.writeByte(0x5B) // '['
        let d = scopeDepth
        let gen = nextGeneration
        nextGeneration = gen == UInt32.max ? 1 : (gen &+ 1)
        if d < 64 {
            let bit = UInt64(1) &<< d
            scopeIsObject &= ~bit
            scopeHasElements &= ~bit
            scopeMeta[d] = ScopeMeta(generation: gen, keyTableSlot: -1, startOffset: start, elementCount: 0, keyBloom: 0)
        } else {
            appendOverflowScope(OverflowScope(isObject: false, hasElements: false, generation: gen, keyTableSlot: -1, startOffset: start, elementCount: 0, keyBloom: 0))
        }
        scopeDepth = d &+ 1
        return (d, gen)
    }

    @inline(__always)
    mutating func acquireObject(slotDepth: Int, slotByteOffset: Int) -> (depth: Int, generation: UInt32) {
        if (flags & Self.flagSlowScopeMask) == 0 && scopeDepth == slotDepth && raw.count == slotByteOffset {
            return openObject()
        }
        return acquireObjectSlow(slotDepth: slotDepth, slotByteOffset: slotByteOffset)
    }

    @inline(never)
    private mutating func acquireObjectSlow(slotDepth: Int, slotByteOffset: Int) -> (depth: Int, generation: UInt32) {
        if hasStructuralError {
            return (-1, 0)
        }
        if scopeDepth == slotDepth {
            if raw.count == slotByteOffset {
                awaitingValue = false
                return openObject()
            }
            recordStructuralError("Cannot open a keyed container after encoding a value to the same encoder")
            return (-1, 0)
        }
        if scopeDepth > slotDepth && slotDepth >= 0 && isObject(at: slotDepth) && startOffset(at: slotDepth) == slotByteOffset {
            if scopeDepth > slotDepth &+ 1 {
                closeToCount(slotDepth &+ 1)
            } else if awaitingValue {
                raw.writeRawASCII("{}")
                awaitingValue = false
            }
            return (slotDepth, generation(at: slotDepth))
        }
        recordStructuralError("Cannot open a keyed container on a closed or conflicting encoder")
        return (-1, 0)
    }

    @inline(__always)
    mutating func acquireArray(slotDepth: Int, slotByteOffset: Int) -> (depth: Int, generation: UInt32) {
        if (flags & Self.flagSlowScopeMask) == 0 && scopeDepth == slotDepth && raw.count == slotByteOffset {
            return openArray()
        }
        return acquireArraySlow(slotDepth: slotDepth, slotByteOffset: slotByteOffset)
    }

    @inline(never)
    private mutating func acquireArraySlow(slotDepth: Int, slotByteOffset: Int) -> (depth: Int, generation: UInt32) {
        if hasStructuralError {
            return (-1, 0)
        }
        if scopeDepth == slotDepth {
            if raw.count == slotByteOffset {
                awaitingValue = false
                return openArray()
            }
            recordStructuralError("Cannot open an unkeyed container after encoding a value to the same encoder")
            return (-1, 0)
        }
        if scopeDepth > slotDepth && slotDepth >= 0 && !isObject(at: slotDepth) && startOffset(at: slotDepth) == slotByteOffset {
            if scopeDepth > slotDepth &+ 1 {
                closeToCount(slotDepth &+ 1)
            } else if awaitingValue {
                raw.writeRawASCII("{}")
                awaitingValue = false
            }
            return (slotDepth, generation(at: slotDepth))
        }
        recordStructuralError("Cannot open an unkeyed container on a closed or conflicting encoder")
        return (-1, 0)
    }

    @inline(__always)
    mutating func checkSingleValueSlot(slotDepth: Int, slotByteOffset: Int) throws {
        if !hasStructuralError && scopeDepth == slotDepth && raw.count == slotByteOffset {
            return
        }
        throw failSingleValueSlot()
    }

    @inline(never)
    private mutating func failSingleValueSlot() -> EncodingError {
        if hasStructuralError {
            return buildStructuralError()
        }
        return recordStructuralError("Cannot encode multiple or conflicting values to the same single-value container")
    }

    @inline(__always)
    mutating func closeToCount(_ targetCount: Int) {
        if awaitingValue {
            raw.writeRawASCII("{}")
            awaitingValue = false
        }
        while scopeDepth > targetCount {
            scopeDepth &-= 1
            let isObj: Bool
            let tableSlot: Int32
            let poppedStartOffset: Int
            if scopeDepth < 64 {
                let bit = UInt64(1) &<< scopeDepth
                isObj = (scopeIsObject & bit) != 0
                tableSlot = scopeMeta[scopeDepth].keyTableSlot
                poppedStartOffset = scopeMeta[scopeDepth].startOffset
            } else {
                overflowCount &-= 1
                let popped = overflowScopes![overflowCount]
                isObj = popped.isObject
                tableSlot = popped.keyTableSlot
                poppedStartOffset = popped.startOffset
            }
            if tableSlot >= 0 {
                releaseKeyTableSlot(tableSlot, objStart: poppedStartOffset)
            }
            raw.writeByte(isObj ? 0x7D : 0x5D)
        }
    }

    @inline(never)
    private mutating func releaseKeyTableSlot(_ slot: Int32, objStart: Int) {
        let idx = Int(slot)
        if keyTablePool![idx].deadCount > 0 {
            compactDeadRanges(slotIdx: idx, objStart: objStart)
        }
        keyTablePool![idx].ownerDepth = -1
    }

    @inline(never)
    private mutating func appendDeadRange(slotIdx: Int, range: DeadRange) {
        let count = keyTablePool![slotIdx].deadCount
        if count == keyTablePool![slotIdx].deadCap {
            let newCap = max(16, keyTablePool![slotIdx].deadCap &* 2)
            let bytes = newCap &* MemoryLayout<DeadRange>.stride
            let existing = keyTablePool![slotIdx].deadRanges
            let ptr = existing == nil ? malloc(bytes) : realloc(existing, bytes)
            guard let ptr else { fatalError("PopJSONEncodingState dead range allocation failed") }
            keyTablePool![slotIdx].deadRanges = ptr.assumingMemoryBound(to: DeadRange.self)
            keyTablePool![slotIdx].deadCap = newCap
        }
        keyTablePool![slotIdx].deadRanges![count] = range
        keyTablePool![slotIdx].deadCount = count &+ 1
        keyTablePool![slotIdx].deadBytes &+= range.end &- range.start
    }

    /// Single linear compaction pass executed when a wide object with overwritten
    /// keys closes, or mid-scope when dead bytes cross the bounded-memory watermark.
    @inline(never)
    private mutating func compactDeadRanges(slotIdx: Int, objStart: Int) {
        let deadCount = keyTablePool![slotIdx].deadCount
        guard deadCount > 0, let ranges = keyTablePool![slotIdx].deadRanges else { return }

        var sorted = true
        var i = 1
        while i < deadCount {
            if ranges[i].start < ranges[i &- 1].start {
                sorted = false
                break
            }
            i &+= 1
        }
        if !sorted {
            var buf = UnsafeMutableBufferPointer(start: ranges, count: deadCount)
            buf.sort { $0.start < $1.start }
        }

        let contentStart = objStart &+ 1
        var writePos = contentStart
        var readPos = contentStart
        var idx = 0
        while idx < deadCount {
            let rStart = objStart &+ ranges[idx].start
            let rEnd = objStart &+ ranges[idx].end
            let keepLen = rStart &- readPos
            if keepLen > 0 {
                if writePos != readPos {
                    memmove(raw.buffer.advanced(by: writePos), raw.buffer.advanced(by: readPos), keepLen)
                }
                writePos &+= keepLen
            }
            readPos = rEnd
            idx &+= 1
        }
        let tailLen = raw.count &- readPos
        if tailLen > 0 {
            if writePos != readPos {
                memmove(raw.buffer.advanced(by: writePos), raw.buffer.advanced(by: readPos), tailLen)
            }
            writePos &+= tailLen
        }
        raw.count = writePos
        keyTablePool![slotIdx].deadCount = 0
        keyTablePool![slotIdx].deadBytes = 0
    }

    /// Compacts accumulated dead spans while a wide object is still open and rebuilds
    /// its key-offset buckets in a single linear pass, capping peak buffer growth at
    /// O(live) while preserving O(n) amortized overwrite time.
    @inline(never)
    private mutating func compactDeadRangesMidScope(slotIdx: Int, objStart: Int, trailingKeyStart: Int) -> Int {
        let oldCount = raw.count
        compactDeadRanges(slotIdx: slotIdx, objStart: objStart)
        let removed = oldCount &- raw.count
        populateKeyTableBuckets(slotIdx: slotIdx, objStart: objStart, limit: raw.count)
        return trailingKeyStart &- removed
    }

    @inline(__always)
    mutating func prepareActiveScope(depth: Int, generation: UInt32) throws {
        if (flags & Self.flagSlowScopeMask) == 0 && scopeDepth == depth &+ 1 && depth >= 0 && depth < 64 && scopeMeta[depth].generation == generation {
            return
        }
        try prepareActiveScopeSlow(depth: depth, generation: generation)
    }

    @inline(never)
    private mutating func prepareActiveScopeSlow(depth: Int, generation: UInt32) throws {
        guard isActiveScope(depth: depth, generation: generation) else {
            throw failInactiveScope()
        }
        let targetCount = depth &+ 1
        if scopeDepth > targetCount {
            closeToCount(targetCount)
        } else if awaitingValue {
            raw.writeRawASCII("{}")
            awaitingValue = false
        }
    }

    @inline(__always)
    private mutating func markElementWrittenUnchecked(at depth: Int) -> Bool {
        if depth < 64 {
            let bit = UInt64(1) &<< depth
            let hadElement = (scopeHasElements & bit) != 0
            scopeHasElements |= bit
            return hadElement
        }
        let idx = depth &- 64
        let hadElement = overflowScopes![idx].hasElements
        overflowScopes![idx].hasElements = true
        return hadElement
    }

    @inline(__always)
    @discardableResult
    mutating func writeKeyedPrefixUnchecked(depth: Int, key: String) -> KeyPrefix {
        let memberStart = raw.count
        let needComma = markElementWrittenUnchecked(at: depth)
        raw.writeKeyElement(key, leadingComma: needComma)
        let keyStart = needComma ? (memberStart &+ 1) : memberStart
        let keyLen = (raw.count &- 1) &- keyStart
        return KeyPrefix(memberStart: memberStart, keyStart: keyStart, keyLen: keyLen)
    }

    @inline(__always)
    mutating func writeUnkeyedPrefixUnchecked(depth: Int) {
        if markElementWrittenUnchecked(at: depth) {
            raw.writeByte(0x2C) // ','
        }
    }

    @inline(__always)
    @discardableResult
    mutating func prepareKeyedElement(depth: Int, generation: UInt32, key: String) throws -> KeyPrefix {
        try prepareActiveScope(depth: depth, generation: generation)
        return writeKeyedPrefixUnchecked(depth: depth, key: key)
    }

    @inline(__always)
    mutating func prepareUnkeyedElement(depth: Int, generation: UInt32) throws {
        try prepareActiveScope(depth: depth, generation: generation)
        writeUnkeyedPrefixUnchecked(depth: depth)
    }

    // MARK: - Unified O(1) Key Deduplication (64-bit Bloom + Reusable Open-Addressed Key Table)

    @inline(__always)
    private static func encodedKeyBloomMask(buf: UnsafePointer<UInt8>, keyStart: Int, keyLen: Int) -> UInt64 {
        let innerLen = keyLen &- 2
        let b0: UInt = innerLen > 0 ? UInt(buf[keyStart &+ 1]) : 0
        let b1: UInt = innerLen > 0 ? UInt(buf[keyStart &+ innerLen]) : 0
        let bMid: UInt = innerLen > 2 ? UInt(buf[keyStart &+ 1 &+ (innerLen &>> 1)]) : b0
        let uLen = UInt(bitPattern: innerLen)
        let h1 = ((uLen &* 31) ^ (b0 &* 17) ^ b1) & 63
        let h2 = ((uLen &* 13) ^ (bMid &* 29) ^ (b1 &<< 3)) & 63
        return (UInt64(1) &<< h1) | (UInt64(1) &<< h2)
    }

    @inline(__always)
    private static func hashEncodedKey(buf: UnsafePointer<UInt8>, keyStart: Int, keyLen: Int) -> UInt64 {
        var h: UInt64 = 0xCBF2_9CE4_8422_2325
        var i = keyStart
        let end = keyStart &+ keyLen
        while i < end {
            h ^= UInt64(buf[i])
            h &*= 0x0000_0100_0000_01B3
            i &+= 1
        }
        return h ^ (h &>> 33)
    }

    /// Fast-path key tracking after a keyed member finishes writing:
    /// - Small unique objects (`<= 16` keys): 2-bit 64-bit bloom check in-register (zero scan, zero malloc).
    /// - Bloom collision / duplicate in small object: bounded `<= 16` member in-place excision.
    /// - Wide objects (`> 16` keys, single or reopened): O(1) open-addressed key-offset table from reusable pool.
    @inline(__always)
    @discardableResult
    mutating func finishKeyedMember(depth: Int, prefix: KeyPrefix) -> Int {
        if depth < 64 {
            let meta = scopeMeta.advanced(by: depth)
            let count = meta.pointee.elementCount
            if count == 0 {
                meta.pointee.elementCount = 1
                meta.pointee.keyBloom = Self.encodedKeyBloomMask(buf: raw.buffer, keyStart: prefix.keyStart, keyLen: prefix.keyLen)
                return prefix.keyStart
            }
            if meta.pointee.keyTableSlot < 0 && count < Self.wideKeyTableThreshold {
                let mask = Self.encodedKeyBloomMask(buf: raw.buffer, keyStart: prefix.keyStart, keyLen: prefix.keyLen)
                let prevBloom = meta.pointee.keyBloom
                if (prevBloom & mask) != mask {
                    meta.pointee.keyBloom = prevBloom | mask
                    meta.pointee.elementCount = count &+ 1
                    return prefix.keyStart
                }
            }
        }
        return finishKeyedMemberSlow(depth: depth, prefix: prefix)
    }

    @inline(__always)
    private static func skipEncodedJSONString(in buf: UnsafePointer<UInt8>, from start: Int, limit: Int) -> Int {
        JSONByteScanner.skipCompactJSONString(in: buf, from: start, limit: limit).end
    }

    @inline(__always)
    private static func skipEncodedJSONValue(in buf: UnsafePointer<UInt8>, from start: Int, limit: Int) -> Int {
        JSONByteScanner.skipCompactJSONValue(in: buf, from: start, limit: limit)
    }

    @inline(never)
    private mutating func acquireKeyTableSlot(forDepth depth: Int, minCapacity: Int) -> Int32 {
        var cap = 64
        while cap < minCapacity {
            cap &*= 2
        }
        if let pool = keyTablePool {
            for i in 0..<keyTablePoolCount where pool[i].ownerDepth < 0 {
                if pool[i].capacity < cap || pool[i].buckets == nil {
                    let byteSize = cap &* MemoryLayout<KeyBucket>.stride
                    let ptr = pool[i].buckets == nil ? malloc(byteSize) : realloc(pool[i].buckets, byteSize)
                    guard let ptr else { fatalError("PopJSONEncodingState key table allocation failed") }
                    pool[i].buckets = ptr.assumingMemoryBound(to: KeyBucket.self)
                    pool[i].capacity = cap
                }
                memset(pool[i].buckets!, 0, pool[i].capacity &* MemoryLayout<KeyBucket>.stride)
                pool[i].count = 0
                pool[i].deadCount = 0
                pool[i].deadBytes = 0
                pool[i].ownerDepth = depth
                return Int32(i)
            }
        }
        if keyTablePoolCount == keyTablePoolCap {
            let newCap = max(4, keyTablePoolCap &* 2)
            let bytes = newCap &* MemoryLayout<EncoderKeyTable>.stride
            let ptr = keyTablePool == nil ? malloc(bytes) : realloc(keyTablePool, bytes)
            guard let ptr else { fatalError("PopJSONEncodingState key table pool allocation failed") }
            keyTablePool = ptr.assumingMemoryBound(to: EncoderKeyTable.self)
            keyTablePoolCap = newCap
        }
        let byteSize = cap &* MemoryLayout<KeyBucket>.stride
        guard let bRaw = malloc(byteSize) else {
            fatalError("PopJSONEncodingState key table allocation failed")
        }
        memset(bRaw, 0, byteSize)
        let idx = keyTablePoolCount
        keyTablePool![idx] = EncoderKeyTable(
            buckets: bRaw.assumingMemoryBound(to: KeyBucket.self),
            capacity: cap,
            count: 0,
            deadRanges: nil,
            deadCount: 0,
            deadCap: 0,
            deadBytes: 0,
            ownerDepth: depth
        )
        keyTablePoolCount &+= 1
        return Int32(idx)
    }

    @inline(never)
    private mutating func rehashKeyTable(slotIdx: Int) {
        let oldCap = keyTablePool![slotIdx].capacity
        let newCap = oldCap &* 2
        let byteSize = newCap &* MemoryLayout<KeyBucket>.stride
        guard let newRaw = malloc(byteSize) else {
            fatalError("PopJSONEncodingState key table rehash allocation failed")
        }
        memset(newRaw, 0, byteSize)
        let newBuckets = newRaw.assumingMemoryBound(to: KeyBucket.self)
        let oldBuckets = keyTablePool![slotIdx].buckets!
        let newMask = newCap &- 1
        var i = 0
        while i < oldCap {
            let entry = oldBuckets[i]
            if entry.keyOffset != 0 {
                var pos = Int(entry.hash32) & newMask
                while newBuckets[pos].keyOffset != 0 {
                    pos = (pos &+ 1) & newMask
                }
                newBuckets[pos] = entry
            }
            i &+= 1
        }
        free(oldBuckets)
        keyTablePool![slotIdx].buckets = newBuckets
        keyTablePool![slotIdx].capacity = newCap
    }

    @inline(never)
    private mutating func populateKeyTableBuckets(slotIdx: Int, objStart: Int, limit: Int) {
        memset(keyTablePool![slotIdx].buckets!, 0, keyTablePool![slotIdx].capacity &* MemoryLayout<KeyBucket>.stride)
        var inserted = 0
        var pos = objStart &+ 1
        while pos < limit {
            if (inserted &+ 1) &* 2 > keyTablePool![slotIdx].capacity {
                rehashKeyTable(slotIdx: slotIdx)
            }
            let buckets = keyTablePool![slotIdx].buckets!
            let mask = keyTablePool![slotIdx].capacity &- 1
            let keyStart = pos
            let keyEnd = Self.skipEncodedJSONString(in: raw.buffer, from: keyStart, limit: limit)
            let kLen = keyEnd &- keyStart
            let h32 = UInt32(truncatingIfNeeded: Self.hashEncodedKey(buf: raw.buffer, keyStart: keyStart, keyLen: kLen))
            var b = Int(h32) & mask
            while buckets[b].keyOffset != 0 {
                b = (b &+ 1) & mask
            }
            buckets[b] = KeyBucket(keyOffset: keyStart &- objStart, keyLen: Int32(kLen), hash32: h32)
            inserted &+= 1
            pos = Self.skipEncodedJSONValue(in: raw.buffer, from: keyEnd &+ 1, limit: limit) &+ 1
        }
        keyTablePool![slotIdx].count = inserted
    }

    @inline(never)
    private mutating func buildKeyTableForScope(depth: Int, objStart: Int, limit: Int) -> Int32 {
        let elemCount = elementCountUnchecked(at: depth)
        let slot = acquireKeyTableSlot(forDepth: depth, minCapacity: max(64, elemCount &* 4))
        populateKeyTableBuckets(slotIdx: Int(slot), objStart: objStart, limit: limit)
        if depth < 64 {
            scopeMeta[depth].keyTableSlot = slot
        } else {
            overflowScopes![depth &- 64].keyTableSlot = slot
        }
        return slot
    }

    @inline(never)
    private mutating func finishKeyedMemberSlow(depth: Int, prefix: KeyPrefix) -> Int {
        guard depth >= 0 && depth < scopeDepth else {
            return prefix.keyStart
        }
        let objStart = startOffset(at: depth)
        let elemCount = elementCountUnchecked(at: depth)
        var tableSlot = depth < 64 ? scopeMeta[depth].keyTableSlot : overflowScopes![depth &- 64].keyTableSlot

        // Overflow depth first element fast case.
        if elemCount == 0 {
            let mask = Self.encodedKeyBloomMask(buf: raw.buffer, keyStart: prefix.keyStart, keyLen: prefix.keyLen)
            if depth < 64 {
                scopeMeta[depth].elementCount = 1
                scopeMeta[depth].keyBloom = mask
            } else {
                let idx = depth &- 64
                overflowScopes![idx].elementCount = 1
                overflowScopes![idx].keyBloom = mask
            }
            return prefix.keyStart
        }

        // Small objects (<= 16 keys): bounded linear scan on Bloom hit (or overflow bloom miss).
        if tableSlot < 0 && elemCount < Self.wideKeyTableThreshold {
            let mask = Self.encodedKeyBloomMask(buf: raw.buffer, keyStart: prefix.keyStart, keyLen: prefix.keyLen)
            if depth >= 64 {
                let idx = depth &- 64
                let prev = overflowScopes![idx].keyBloom
                if (prev & mask) != mask {
                    overflowScopes![idx].keyBloom = prev | mask
                    overflowScopes![idx].elementCount = elemCount &+ 1
                    return prefix.keyStart
                }
            }
            let scanStart = objStart &+ 1
            var curMemberStart = prefix.memberStart
            var curKeyStart = prefix.keyStart
            let newKeyLen = prefix.keyLen
            var replaced = false
            var pos = scanStart
            while pos < curMemberStart {
                let mStart = pos
                let kEnd = Self.skipEncodedJSONString(in: raw.buffer, from: mStart, limit: curMemberStart)
                let kLen = kEnd &- mStart
                let matches = (kLen == newKeyLen)
                    && memcmp(raw.buffer.advanced(by: mStart), raw.buffer.advanced(by: curKeyStart), kLen) == 0
                pos = Self.skipEncodedJSONValue(in: raw.buffer, from: kEnd &+ 1, limit: curMemberStart)
                let removeEnd = pos &+ 1
                if matches {
                    let removed = removeEnd &- mStart
                    let tailLen = raw.count &- removeEnd
                    if tailLen > 0 {
                        memmove(raw.buffer.advanced(by: mStart), raw.buffer.advanced(by: removeEnd), tailLen)
                    }
                    raw.count &-= removed
                    curMemberStart &-= removed
                    curKeyStart &-= removed
                    replaced = true
                    break
                } else {
                    pos = removeEnd
                }
            }
            if !replaced {
                if depth < 64 {
                    scopeMeta[depth].keyBloom |= mask
                    scopeMeta[depth].elementCount = elemCount &+ 1
                } else {
                    let idx = depth &- 64
                    overflowScopes![idx].keyBloom |= mask
                    overflowScopes![idx].elementCount = elemCount &+ 1
                }
            }
            return curKeyStart
        }

        // Wide objects (> 16 keys): lazily promote to reusable O(1) open-addressed key-offset table.
        if tableSlot < 0 {
            tableSlot = buildKeyTableForScope(depth: depth, objStart: objStart, limit: prefix.memberStart)
        }
        let slotIdx = Int(tableSlot)
        if (keyTablePool![slotIdx].count &+ 1) &* 2 > keyTablePool![slotIdx].capacity {
            rehashKeyTable(slotIdx: slotIdx)
        }
        let buckets = keyTablePool![slotIdx].buckets!
        let cap = keyTablePool![slotIdx].capacity
        let mask = cap &- 1
        let h32 = UInt32(truncatingIfNeeded: Self.hashEncodedKey(buf: raw.buffer, keyStart: prefix.keyStart, keyLen: prefix.keyLen))
        var b = Int(h32) & mask
        while true {
            let existing = buckets[b]
            if existing.keyOffset == 0 {
                buckets[b] = KeyBucket(
                    keyOffset: prefix.keyStart &- objStart,
                    keyLen: Int32(prefix.keyLen),
                    hash32: h32
                )
                keyTablePool![slotIdx].count &+= 1
                incrementElementCount(at: depth)
                return prefix.keyStart
            }
            if existing.hash32 == h32 && Int(existing.keyLen) == prefix.keyLen {
                let oldKeyStart = objStart &+ existing.keyOffset
                if memcmp(raw.buffer.advanced(by: oldKeyStart), raw.buffer.advanced(by: prefix.keyStart), prefix.keyLen) == 0 {
                    let oldValStart = oldKeyStart &+ prefix.keyLen &+ 1
                    let oldValEnd = Self.skipEncodedJSONValue(in: raw.buffer, from: oldValStart, limit: prefix.memberStart)
                    let removeEnd = oldValEnd &+ 1
                    // Record dead byte span in O(1); compact mid-scope if dead bytes cross watermark,
                    // otherwise compact once in a single linear pass on scope close.
                    appendDeadRange(
                        slotIdx: slotIdx,
                        range: DeadRange(start: existing.keyOffset, end: removeEnd &- objStart)
                    )
                    buckets[b].keyOffset = prefix.keyStart &- objStart
                    let deadBytes = keyTablePool![slotIdx].deadBytes
                    let scopeBytes = raw.count &- objStart
                    if deadBytes >= Self.midScopeCompactMinBytes && deadBytes &* 3 >= scopeBytes {
                        return compactDeadRangesMidScope(
                            slotIdx: slotIdx,
                            objStart: objStart,
                            trailingKeyStart: prefix.keyStart
                        )
                    }
                    return prefix.keyStart
                }
            }
            b = (b &+ 1) & mask
        }
    }

    @inline(never)
    private mutating func reopenExistingScope(startOffset: Int, isObject: Bool) -> (depth: Int, generation: UInt32) {
        let contentStart = startOffset &+ 1
        let hasElems = raw.count > contentStart
        var elemCount = 0
        var bloom: UInt64 = 0
        if hasElems {
            var pos = contentStart
            if isObject {
                while pos < raw.count {
                    let kStart = pos
                    let kEnd = Self.skipEncodedJSONString(in: raw.buffer, from: kStart, limit: raw.count)
                    let kLen = kEnd &- kStart
                    bloom |= Self.encodedKeyBloomMask(buf: raw.buffer, keyStart: kStart, keyLen: kLen)
                    elemCount &+= 1
                    let vEnd = Self.skipEncodedJSONValue(in: raw.buffer, from: kEnd &+ 1, limit: raw.count)
                    pos = vEnd &+ 1
                }
            } else {
                while pos < raw.count {
                    let vEnd = Self.skipEncodedJSONValue(in: raw.buffer, from: pos, limit: raw.count)
                    elemCount &+= 1
                    pos = vEnd &+ 1
                }
            }
        }
        let d = scopeDepth
        let gen = nextGeneration
        nextGeneration = gen == UInt32.max ? 1 : (gen &+ 1)
        if d < 64 {
            let bit = UInt64(1) &<< d
            if isObject {
                scopeIsObject |= bit
            } else {
                scopeIsObject &= ~bit
            }
            if hasElems {
                scopeHasElements |= bit
            } else {
                scopeHasElements &= ~bit
            }
            scopeMeta[d] = ScopeMeta(
                generation: gen,
                keyTableSlot: -1,
                startOffset: startOffset,
                elementCount: elemCount,
                keyBloom: bloom
            )
        } else {
            appendOverflowScope(OverflowScope(
                isObject: isObject,
                hasElements: hasElems,
                generation: gen,
                keyTableSlot: -1,
                startOffset: startOffset,
                elementCount: elemCount,
                keyBloom: bloom
            ))
        }
        scopeDepth = d &+ 1
        return (d, gen)
    }

    @inline(__always)
    mutating func openOrReopenNestedContainer(
        depth: Int,
        generation: UInt32,
        key: String,
        keyInt: Int?,
        isObject: Bool
    ) -> (depth: Int, generation: UInt32) {
        guard (try? prepareActiveScope(depth: depth, generation: generation)) != nil else {
            return (-1, 0)
        }
        let prefix = writeKeyedPrefixUnchecked(depth: depth, key: key)
        if depth < 64 {
            let meta = scopeMeta.advanced(by: depth)
            let count = meta.pointee.elementCount
            if count == 0 {
                meta.pointee.elementCount = 1
                meta.pointee.keyBloom = Self.encodedKeyBloomMask(buf: raw.buffer, keyStart: prefix.keyStart, keyLen: prefix.keyLen)
                setPathStep(at: depth, keyByteOffset: prefix.keyStart, intValue: keyInt ?? 0, hasIntValue: keyInt != nil)
                return isObject ? openObject() : openArray()
            }
            if meta.pointee.keyTableSlot < 0 && count < Self.wideKeyTableThreshold {
                let mask = Self.encodedKeyBloomMask(buf: raw.buffer, keyStart: prefix.keyStart, keyLen: prefix.keyLen)
                let prevBloom = meta.pointee.keyBloom
                if (prevBloom & mask) != mask {
                    meta.pointee.keyBloom = prevBloom | mask
                    meta.pointee.elementCount = count &+ 1
                    setPathStep(at: depth, keyByteOffset: prefix.keyStart, intValue: keyInt ?? 0, hasIntValue: keyInt != nil)
                    return isObject ? openObject() : openArray()
                }
            }
        }
        return openOrReopenNestedContainerSlow(depth: depth, prefix: prefix, keyInt: keyInt, isObject: isObject)
    }

    @inline(never)
    mutating func openOrReopenTransformedNestedContainer<Key: CodingKey>(
        depth: Int,
        generation: UInt32,
        codingKey key: Key,
        isObject: Bool
    ) -> (depth: Int, generation: UInt32) {
        guard (try? prepareActiveScope(depth: depth, generation: generation)) != nil else {
            return (-1, 0)
        }
        let encodedKey = transformKey(key, depth: depth)
        let prefix = writeKeyedPrefixUnchecked(depth: depth, key: encodedKey)
        let result = openOrReopenNestedContainerSlow(depth: depth, prefix: prefix, keyInt: key.intValue, isObject: isObject)
        if result.depth >= 0 {
            setOriginalKeyPathStep(at: depth, key: key)
        }
        return result
    }

    @inline(never)
    private mutating func openOrReopenNestedContainerSlow(
        depth: Int,
        prefix: KeyPrefix,
        keyInt: Int?,
        isObject: Bool
    ) -> (depth: Int, generation: UInt32) {
        guard depth >= 0 && depth < scopeDepth else {
            return (-1, 0)
        }
        let openByte: UInt8 = isObject ? 0x7B : 0x5B
        let closeByte: UInt8 = isObject ? 0x7D : 0x5D
        let objStart = startOffset(at: depth)
        let elemCount = elementCountUnchecked(at: depth)
        var tableSlot = depth < 64 ? scopeMeta[depth].keyTableSlot : overflowScopes![depth &- 64].keyTableSlot

        if elemCount == 0 {
            let mask = Self.encodedKeyBloomMask(buf: raw.buffer, keyStart: prefix.keyStart, keyLen: prefix.keyLen)
            if depth < 64 {
                scopeMeta[depth].elementCount = 1
                scopeMeta[depth].keyBloom = mask
            } else {
                let idx = depth &- 64
                overflowScopes![idx].elementCount = 1
                overflowScopes![idx].keyBloom = mask
            }
            setPathStep(at: depth, keyByteOffset: prefix.keyStart, intValue: keyInt ?? 0, hasIntValue: keyInt != nil)
            return isObject ? openObject() : openArray()
        }

        // Small objects (<= 16 keys): scan for an existing matching key.
        if tableSlot < 0 && elemCount < Self.wideKeyTableThreshold {
            let mask = Self.encodedKeyBloomMask(buf: raw.buffer, keyStart: prefix.keyStart, keyLen: prefix.keyLen)
            if depth >= 64 {
                let idx = depth &- 64
                let prev = overflowScopes![idx].keyBloom
                if (prev & mask) != mask {
                    overflowScopes![idx].keyBloom = prev | mask
                    overflowScopes![idx].elementCount = elemCount &+ 1
                    setPathStep(at: depth, keyByteOffset: prefix.keyStart, intValue: keyInt ?? 0, hasIntValue: keyInt != nil)
                    return isObject ? openObject() : openArray()
                }
            }
            var pos = objStart &+ 1
            while pos < prefix.memberStart {
                let mStart = pos
                let kEnd = Self.skipEncodedJSONString(in: raw.buffer, from: mStart, limit: prefix.memberStart)
                let kLen = kEnd &- mStart
                let matches = (kLen == prefix.keyLen)
                    && memcmp(raw.buffer.advanced(by: mStart), raw.buffer.advanced(by: prefix.keyStart), kLen) == 0
                let oldValStart = kEnd &+ 1
                let oldValEnd = Self.skipEncodedJSONValue(in: raw.buffer, from: oldValStart, limit: prefix.memberStart)
                let removeEnd = oldValEnd &+ 1
                if matches {
                    if oldValEnd > oldValStart
                        && raw.buffer[oldValStart] == openByte
                        && raw.buffer[oldValEnd &- 1] == closeByte {
                        if oldValEnd == prefix.memberStart {
                            // Reopen immediately trailing container in place.
                            raw.count = oldValEnd &- 1
                            setPathStep(at: depth, keyByteOffset: mStart, intValue: keyInt ?? 0, hasIntValue: keyInt != nil)
                            return reopenExistingScope(startOffset: oldValStart, isObject: isObject)
                        }
                        let innerStart = oldValStart &+ 1
                        let innerLen = (oldValEnd &- 1) &- innerStart
                        let newScopeStart = raw.count
                        raw.writeByte(openByte)
                        if innerLen > 0 {
                            raw.ensureCapacity(innerLen)
                            memcpy(raw.buffer.advanced(by: raw.count), raw.buffer.advanced(by: innerStart), innerLen)
                            raw.count &+= innerLen
                        }
                        let removed = removeEnd &- mStart
                        let tailLen = raw.count &- removeEnd
                        if tailLen > 0 {
                            memmove(raw.buffer.advanced(by: mStart), raw.buffer.advanced(by: removeEnd), tailLen)
                        }
                        raw.count &-= removed
                        setPathStep(at: depth, keyByteOffset: prefix.keyStart &- removed, intValue: keyInt ?? 0, hasIntValue: keyInt != nil)
                        return reopenExistingScope(startOffset: newScopeStart &- removed, isObject: isObject)
                    }
                    // Existing value is a scalar or mismatched container kind: replace cleanly.
                    let removed = removeEnd &- mStart
                    let tailLen = raw.count &- removeEnd
                    if tailLen > 0 {
                        memmove(raw.buffer.advanced(by: mStart), raw.buffer.advanced(by: removeEnd), tailLen)
                    }
                    raw.count &-= removed
                    setPathStep(at: depth, keyByteOffset: prefix.keyStart &- removed, intValue: keyInt ?? 0, hasIntValue: keyInt != nil)
                    return isObject ? openObject() : openArray()
                }
                pos = removeEnd
            }
            if depth < 64 {
                scopeMeta[depth].keyBloom |= mask
                scopeMeta[depth].elementCount = elemCount &+ 1
            } else {
                let idx = depth &- 64
                overflowScopes![idx].keyBloom |= mask
                overflowScopes![idx].elementCount = elemCount &+ 1
            }
            setPathStep(at: depth, keyByteOffset: prefix.keyStart, intValue: keyInt ?? 0, hasIntValue: keyInt != nil)
            return isObject ? openObject() : openArray()
        }

        // Wide objects (> 16 keys): O(1) lookup via key-offset table.
        if tableSlot < 0 {
            tableSlot = buildKeyTableForScope(depth: depth, objStart: objStart, limit: prefix.memberStart)
        }
        let slotIdx = Int(tableSlot)
        if (keyTablePool![slotIdx].count &+ 1) &* 2 > keyTablePool![slotIdx].capacity {
            rehashKeyTable(slotIdx: slotIdx)
        }
        let buckets = keyTablePool![slotIdx].buckets!
        let mask = keyTablePool![slotIdx].capacity &- 1
        let h32 = UInt32(truncatingIfNeeded: Self.hashEncodedKey(buf: raw.buffer, keyStart: prefix.keyStart, keyLen: prefix.keyLen))
        var b = Int(h32) & mask
        while true {
            let existing = buckets[b]
            if existing.keyOffset == 0 {
                buckets[b] = KeyBucket(
                    keyOffset: prefix.keyStart &- objStart,
                    keyLen: Int32(prefix.keyLen),
                    hash32: h32
                )
                keyTablePool![slotIdx].count &+= 1
                incrementElementCount(at: depth)
                setPathStep(at: depth, keyByteOffset: prefix.keyStart, intValue: keyInt ?? 0, hasIntValue: keyInt != nil)
                return isObject ? openObject() : openArray()
            }
            if existing.hash32 == h32 && Int(existing.keyLen) == prefix.keyLen {
                let oldKeyStart = objStart &+ existing.keyOffset
                if memcmp(raw.buffer.advanced(by: oldKeyStart), raw.buffer.advanced(by: prefix.keyStart), prefix.keyLen) == 0 {
                    let oldValStart = oldKeyStart &+ prefix.keyLen &+ 1
                    let oldValEnd = Self.skipEncodedJSONValue(in: raw.buffer, from: oldValStart, limit: prefix.memberStart)
                    let removeEnd = oldValEnd &+ 1
                    if oldValEnd > oldValStart
                        && raw.buffer[oldValStart] == openByte
                        && raw.buffer[oldValEnd &- 1] == closeByte {
                        if oldValEnd == prefix.memberStart {
                            raw.count = oldValEnd &- 1
                            setPathStep(at: depth, keyByteOffset: oldKeyStart, intValue: keyInt ?? 0, hasIntValue: keyInt != nil)
                            return reopenExistingScope(startOffset: oldValStart, isObject: isObject)
                        }
                        appendDeadRange(
                            slotIdx: slotIdx,
                            range: DeadRange(start: existing.keyOffset, end: removeEnd &- objStart)
                        )
                        buckets[b].keyOffset = prefix.keyStart &- objStart
                        let innerStart = oldValStart &+ 1
                        let innerLen = (oldValEnd &- 1) &- innerStart
                        var finalKeyStart = prefix.keyStart
                        var finalScopeStart = raw.count
                        raw.writeByte(openByte)
                        if innerLen > 0 {
                            raw.ensureCapacity(innerLen)
                            memcpy(raw.buffer.advanced(by: raw.count), raw.buffer.advanced(by: innerStart), innerLen)
                            raw.count &+= innerLen
                        }
                        let deadBytes = keyTablePool![slotIdx].deadBytes
                        let scopeBytes = raw.count &- objStart
                        if deadBytes >= Self.midScopeCompactMinBytes && deadBytes &* 3 >= scopeBytes {
                            raw.writeByte(closeByte)
                            let oldCount = raw.count
                            finalKeyStart = compactDeadRangesMidScope(
                                slotIdx: slotIdx,
                                objStart: objStart,
                                trailingKeyStart: prefix.keyStart
                            )
                            let removed = oldCount &- raw.count
                            finalScopeStart &-= removed
                            raw.count &-= 1
                        }
                        setPathStep(at: depth, keyByteOffset: finalKeyStart, intValue: keyInt ?? 0, hasIntValue: keyInt != nil)
                        return reopenExistingScope(startOffset: finalScopeStart, isObject: isObject)
                    }
                    appendDeadRange(
                        slotIdx: slotIdx,
                        range: DeadRange(start: existing.keyOffset, end: removeEnd &- objStart)
                    )
                    buckets[b].keyOffset = prefix.keyStart &- objStart
                    var finalKeyStart = prefix.keyStart
                    let deadBytes = keyTablePool![slotIdx].deadBytes
                    let scopeBytes = raw.count &- objStart
                    if deadBytes >= Self.midScopeCompactMinBytes && deadBytes &* 3 >= scopeBytes {
                        finalKeyStart = compactDeadRangesMidScope(
                            slotIdx: slotIdx,
                            objStart: objStart,
                            trailingKeyStart: prefix.keyStart
                        )
                    }
                    setPathStep(at: depth, keyByteOffset: finalKeyStart, intValue: keyInt ?? 0, hasIntValue: keyInt != nil)
                    return isObject ? openObject() : openArray()
                }
            }
            b = (b &+ 1) & mask
        }
    }

    @inline(__always)
    func checkpoint(depth: Int) -> Checkpoint {
        let activeOvHadElem: Bool
        let activeElemCount: Int
        if depth >= 0 && depth < scopeDepth {
            if depth < 64 {
                activeOvHadElem = false
                activeElemCount = scopeMeta[depth].elementCount
            } else {
                let ov = overflowScopes![depth &- 64]
                activeOvHadElem = ov.hasElements
                activeElemCount = ov.elementCount
            }
        } else {
            activeOvHadElem = false
            activeElemCount = 0
        }
        return Checkpoint(
            rawCount: raw.count,
            scopeDepth: scopeDepth,
            scopeIsObject: scopeIsObject,
            scopeHasElements: scopeHasElements,
            overflowCount: overflowCount,
            activeOverflowHadElements: activeOvHadElem,
            activeElementCount: activeElemCount,
            flags: flags
        )
    }

    @inline(never)
    mutating func rollback(to cp: Checkpoint, depth: Int) {
        raw.count = cp.rawCount
        scopeDepth = cp.scopeDepth
        scopeIsObject = cp.scopeIsObject
        scopeHasElements = cp.scopeHasElements
        overflowCount = cp.overflowCount
        flags = cp.flags
        if !hasStructuralError {
            structuralErrorMessage = nil
        }
        if let pool = keyTablePool {
            for i in 0..<keyTablePoolCount where pool[i].ownerDepth >= cp.scopeDepth {
                pool[i].deadCount = 0
                pool[i].deadBytes = 0
                pool[i].ownerDepth = -1
            }
        }
        if depth >= 0 && depth < cp.scopeDepth {
            if depth < 64 {
                scopeMeta[depth].elementCount = cp.activeElementCount
            } else {
                let idx = depth &- 64
                overflowScopes![idx].hasElements = cp.activeOverflowHadElements
                overflowScopes![idx].elementCount = cp.activeElementCount
            }
        }
    }

    // MARK: - Checked Float / Decimal / JSONValue Writes

    @inline(never)
    func throwNonFiniteDouble(_ value: Double, pathDepth: Int) throws -> Never {
        throw EncodingError.invalidValue(
            value,
            .init(codingPath: materializeCodingPath(depth: pathDepth), debugDescription: "Unable to encode non-finite Double \(value)")
        )
    }

    @inline(never)
    func throwNonFiniteDouble(_ value: Double, pathDepth: Int, extraKey: any CodingKey) throws -> Never {
        var path = materializeCodingPath(depth: pathDepth)
        path.append(extraKey)
        throw EncodingError.invalidValue(
            value,
            .init(codingPath: path, debugDescription: "Unable to encode non-finite Double \(value)")
        )
    }

    @inline(never)
    func throwNonFiniteFloat(_ value: Float, pathDepth: Int) throws -> Never {
        throw EncodingError.invalidValue(
            value,
            .init(codingPath: materializeCodingPath(depth: pathDepth), debugDescription: "Unable to encode non-finite Float \(value)")
        )
    }

    @inline(never)
    func throwNonFiniteFloat(_ value: Float, pathDepth: Int, extraKey: any CodingKey) throws -> Never {
        var path = materializeCodingPath(depth: pathDepth)
        path.append(extraKey)
        throw EncodingError.invalidValue(
            value,
            .init(codingPath: path, debugDescription: "Unable to encode non-finite Float \(value)")
        )
    }

    @inline(never)
    mutating func writeNonFiniteDouble(
        _ value: Double,
        pathDepth: Int,
        extraKey: (any CodingKey)? = nil
    ) throws {
        if let rare, case .convertToString(let posInf, let negInf, let nan) = rare.nonConformingFloatStrategy {
            if value.isNaN {
                raw.writeString(nan)
            } else if value.sign == .plus {
                raw.writeString(posInf)
            } else {
                raw.writeString(negInf)
            }
            return
        }
        if let extraKey {
            try throwNonFiniteDouble(value, pathDepth: pathDepth, extraKey: extraKey)
        }
        try throwNonFiniteDouble(value, pathDepth: pathDepth)
    }

    @inline(never)
    mutating func writeNonFiniteFloat(
        _ value: Float,
        pathDepth: Int,
        extraKey: (any CodingKey)? = nil
    ) throws {
        if let rare, case .convertToString(let posInf, let negInf, let nan) = rare.nonConformingFloatStrategy {
            if value.isNaN {
                raw.writeString(nan)
            } else if value.sign == .plus {
                raw.writeString(posInf)
            } else {
                raw.writeString(negInf)
            }
            return
        }
        if let extraKey {
            try throwNonFiniteFloat(value, pathDepth: pathDepth, extraKey: extraKey)
        }
        try throwNonFiniteFloat(value, pathDepth: pathDepth)
    }

    @inline(__always)
    mutating func writeDoubleChecked(_ value: Double) throws {
        guard value.isFinite else {
            try writeNonFiniteDouble(value, pathDepth: scopeDepth)
            return
        }
        raw.writeFiniteDouble(value)
    }

    @inline(__always)
    mutating func writeFloatChecked(_ value: Float) throws {
        guard value.isFinite else {
            try writeNonFiniteFloat(value, pathDepth: scopeDepth)
            return
        }
        raw.writeFiniteFloat(value)
    }

    @inline(__always)
    mutating func writeDecimalChecked(_ value: Decimal) throws {
        guard !value.isNaN else {
            throw EncodingError.invalidValue(
                value,
                .init(codingPath: materializeCodingPath(depth: scopeDepth), debugDescription: "Unable to encode NaN Decimal")
            )
        }
        var text = value.description
        text.withUTF8 { utf8 in
            if let base = utf8.baseAddress {
                raw.writeRawBytes(base, count: utf8.count)
            }
        }
    }

    private struct NonFiniteJSONValueTrap: Error {
        let value: Double
        var reversedSuffix: [any CodingKey]
    }

    mutating func writeJSONValue(_ value: JSONValue) throws {
        do {
            try writeJSONValueInner(value)
        } catch let trap as NonFiniteJSONValueTrap {
            var path = materializeCodingPath(depth: scopeDepth)
            path.append(contentsOf: trap.reversedSuffix.reversed())
            throw EncodingError.invalidValue(
                trap.value,
                .init(codingPath: path, debugDescription: "Unable to encode non-finite Double \(trap.value)")
            )
        }
    }

    mutating func writeJSONValueObject(_ dict: [String: JSONValue]) throws {
        do {
            raw.writeByte(0x7B)
            var first = true
            for (k, v) in dict {
                raw.writeKeyElement(k, leadingComma: !first)
                first = false
                do {
                    try writeJSONValueInner(v)
                } catch var trap as NonFiniteJSONValueTrap {
                    trap.reversedSuffix.append(PopCodingKey(stringValue: k))
                    throw trap
                }
            }
            raw.writeByte(0x7D)
        } catch let trap as NonFiniteJSONValueTrap {
            var path = materializeCodingPath(depth: scopeDepth)
            path.append(contentsOf: trap.reversedSuffix.reversed())
            throw EncodingError.invalidValue(
                trap.value,
                .init(codingPath: path, debugDescription: "Unable to encode non-finite Double \(trap.value)")
            )
        }
    }

    private mutating func writeJSONValueInner(_ value: JSONValue) throws {
        switch value {
        case .null:
            raw.writeNull()
        case .bool(let b):
            raw.writeBool(b)
        case .number(let n):
            guard n.isFinite else {
                if hasNonConformingFloat {
                    try writeNonFiniteDouble(n, pathDepth: scopeDepth)
                    return
                }
                throw NonFiniteJSONValueTrap(value: n, reversedSuffix: [])
            }
            raw.writeFiniteDouble(n)
        case .string(let s):
            raw.writeString(s)
        case .array(let arr):
            raw.writeByte(0x5B)
            var i = 0
            while i < arr.count {
                if i > 0 { raw.writeByte(0x2C) }
                do {
                    try writeJSONValueInner(arr[i])
                } catch var trap as NonFiniteJSONValueTrap {
                    trap.reversedSuffix.append(PopCodingKey(intValue: i))
                    throw trap
                }
                i &+= 1
            }
            raw.writeByte(0x5D)
        case .object(let dict):
            raw.writeByte(0x7B)
            var first = true
            for (k, v) in dict {
                raw.writeKeyElement(k, leadingComma: !first)
                first = false
                do {
                    try writeJSONValueInner(v)
                } catch var trap as NonFiniteJSONValueTrap {
                    trap.reversedSuffix.append(PopCodingKey(stringValue: k))
                    throw trap
                }
            }
            raw.writeByte(0x7D)
        }
    }

    // MARK: - Value Dispatch

    static func encodeRoot<T: Encodable>(
        _ value: T,
        state: UnsafeMutablePointer<PopJSONEncodingState>
    ) throws {
        try encodeValue(value, state: state, source: .root)
        state.pointee.closeToCount(0)
        if state.pointee.hasStructuralError {
            throw state.pointee.buildStructuralError()
        }
    }

    enum ValueSource {
        case root, container, currentPath
    }

    @inline(__always)
    static func encodeValue<T: Encodable>(
        _ value: T,
        state: UnsafeMutablePointer<PopJSONEncodingState>,
        source: ValueSource
    ) throws {
        if T.self == String.self {
            state.pointee.raw.writeString(value as! String)
            return
        }
        if T.self == Int.self {
            state.pointee.raw.writeInt(value as! Int)
            return
        }
        if T.self == Double.self {
            try state.pointee.writeDoubleChecked(value as! Double)
            return
        }
        if T.self == Bool.self {
            state.pointee.raw.writeBool(value as! Bool)
            return
        }
        if T.self == Int64.self {
            state.pointee.raw.writeInt64(value as! Int64)
            return
        }
        if T.self == UInt64.self {
            state.pointee.raw.writeUInt64(value as! UInt64)
            return
        }
        if T.self == Float.self {
            try state.pointee.writeFloatChecked(value as! Float)
            return
        }
        try encodeComplexValue(value, state: state, source: source)
    }

    @inline(__always)
    private static func encodeComplexValue<T: Encodable>(
        _ value: T,
        state: UnsafeMutablePointer<PopJSONEncodingState>,
        source: ValueSource
    ) throws {
        if T.self == [Double].self || T.self == [[Double]].self || T.self == [Int].self || T.self == [String].self {
            try encodeFastArray(value, state: state)
            return
        }
        if T.self == JSONValue.self || T.self == [String: JSONValue].self
            || T.self == Data.self || T.self == URL.self || T.self == Date.self || T.self == Decimal.self {
            if try encodeSpecialScalarOrTree(value, state: state) {
                return
            }
        }
        if #available(macOS 15.0, iOS 18.0, watchOS 11.0, tvOS 18.0, visionOS 2.0, *) {
            if T.self == Int128.self || T.self == UInt128.self {
                encode128BitInt(value, state: state)
                return
            }
        }
        if state.pointee.hasKeyStrategy,
           let dictValue = value as? any _PopJSONStringDictionaryEncodableMarker {
            // Foundation encodes string dictionary entries on the enclosing
            // encoder, before pushing the field name or array index. A dictionary
            // entry or single-value container has no pending step to omit.
            try dictValue._encodePopStringDictionary(state: state, replacingParent: source == .container)
            return
        }
        try encodeGeneric(value, state: state, isRoot: source == .root)
    }

    @available(macOS 15.0, iOS 18.0, watchOS 11.0, tvOS 18.0, visionOS 2.0, *)
    @inline(__always)
    private static func encode128BitInt<T: Encodable>(
        _ value: T,
        state: UnsafeMutablePointer<PopJSONEncodingState>
    ) {
        if T.self == Int128.self {
            state.pointee.raw.writeInt128(value as! Int128)
        } else {
            state.pointee.raw.writeUInt128(value as! UInt128)
        }
    }

    @inline(never)
    private static func encodeCustomClosure(
        state: UnsafeMutablePointer<PopJSONEncodingState>,
        _ body: (any Encoder) throws -> Void
    ) throws {
        let startScopeDepth = state.pointee.scopeDepth
        let startByteCount = state.pointee.raw.count
        let encoder = PopSinglePassEncoder(
            state: state,
            slotDepth: startScopeDepth,
            slotByteOffset: startByteCount
        )
        try body(encoder)
        if state.pointee.hasStructuralError {
            throw state.pointee.buildStructuralError()
        }
        state.pointee.closeToCount(startScopeDepth)
        if state.pointee.raw.count == startByteCount {
            state.pointee.raw.writeRawASCII("{}")
        }
    }

    @inline(__always)
    private static func encodeSpecialScalarOrTree<T: Encodable>(
        _ value: T,
        state: UnsafeMutablePointer<PopJSONEncodingState>
    ) throws -> Bool {
        if T.self == JSONValue.self {
            try state.pointee.writeJSONValue(value as! JSONValue)
            return true
        }
        if T.self == [String: JSONValue].self {
            try state.pointee.writeJSONValueObject(value as! [String: JSONValue])
            return true
        }
        if T.self == Data.self {
            let data = value as! Data
            switch state.pointee.fastDataTag {
            case .base64:
                PopJSONBase64.writeEncoded(data, to: &state.pointee.raw)
                return true
            case .deferredToData:
                return false
            case .custom:
                if let fn = state.pointee.rare?.customData {
                    try encodeCustomClosure(state: state) { try fn(data, $0) }
                    return true
                }
                return false
            }
        }
        if T.self == URL.self {
            state.pointee.raw.writeString((value as! URL).absoluteString)
            return true
        }
        if T.self == Date.self {
            let date = value as! Date
            switch state.pointee.fastDateTag {
            case .deferredToDate:
                try state.pointee.writeDoubleChecked(date.timeIntervalSinceReferenceDate)
            case .secondsSince1970:
                try state.pointee.writeDoubleChecked(date.timeIntervalSince1970)
            case .millisecondsSince1970:
                try state.pointee.writeDoubleChecked(date.timeIntervalSince1970 * 1000.0)
            case .iso8601:
                PopJSONISO8601.writeDate(date, to: &state.pointee.raw)
            case .custom:
                if let fn = state.pointee.rare?.customDate {
                    try encodeCustomClosure(state: state) { try fn(date, $0) }
                }
            }
            return true
        }
        if T.self == Decimal.self {
            try state.pointee.writeDecimalChecked(value as! Decimal)
            return true
        }
        return false
    }

    @inline(__always)
    private static func encodeFastArray<T: Encodable>(
        _ value: T,
        state: UnsafeMutablePointer<PopJSONEncodingState>
    ) throws {
        if T.self == [Double].self {
            let arr = value as! [Double]
            state.pointee.raw.writeByte(0x5B)
            var first = true
            for v in arr {
                if !first { state.pointee.raw.writeByte(0x2C) }
                first = false
                try state.pointee.writeDoubleChecked(v)
            }
            state.pointee.raw.writeByte(0x5D)
            return
        }
        if T.self == [[Double]].self {
            let mat = value as! [[Double]]
            state.pointee.raw.writeByte(0x5B)
            var rowIndex = 0
            for inner in mat {
                if rowIndex > 0 { state.pointee.raw.writeByte(0x2C) }
                state.pointee.raw.writeByte(0x5B)
                var firstInner = true
                for v in inner {
                    if !firstInner { state.pointee.raw.writeByte(0x2C) }
                    firstInner = false
                    guard v.isFinite else {
                        try state.pointee.writeNonFiniteDouble(
                            v,
                            pathDepth: state.pointee.scopeDepth,
                            extraKey: PopCodingKey(intValue: rowIndex)
                        )
                        continue
                    }
                    state.pointee.raw.writeFiniteDouble(v)
                }
                state.pointee.raw.writeByte(0x5D)
                rowIndex &+= 1
            }
            state.pointee.raw.writeByte(0x5D)
            return
        }
        if T.self == [Int].self {
            let arr = value as! [Int]
            state.pointee.raw.writeByte(0x5B)
            var first = true
            for v in arr {
                if !first { state.pointee.raw.writeByte(0x2C) }
                first = false
                state.pointee.raw.writeInt(v)
            }
            state.pointee.raw.writeByte(0x5D)
            return
        }
        if T.self == [String].self {
            let arr = value as! [String]
            state.pointee.raw.writeByte(0x5B)
            var first = true
            for s in arr {
                if !first { state.pointee.raw.writeByte(0x2C) }
                first = false
                state.pointee.raw.writeString(s)
            }
            state.pointee.raw.writeByte(0x5D)
            return
        }
    }

    @inline(__always)
    private static func encodeGeneric<T: Encodable>(
        _ value: T,
        state: UnsafeMutablePointer<PopJSONEncodingState>,
        isRoot: Bool = false
    ) throws {
        let startScopeDepth = state.pointee.scopeDepth
        let startByteCount = state.pointee.raw.count
        let encoder = PopSinglePassEncoder(
            state: state,
            slotDepth: startScopeDepth,
            slotByteOffset: startByteCount
        )
        try value.encode(to: encoder)
        if state.pointee.hasStructuralError {
            throw state.pointee.buildStructuralError()
        }
        state.pointee.closeToCount(startScopeDepth)
        if state.pointee.raw.count == startByteCount {
            if isRoot {
                throw EncodingError.invalidValue(
                    value,
                    .init(codingPath: [], debugDescription: "Top-level \(T.self) did not encode any values.")
                )
            }
            state.pointee.raw.writeRawASCII("{}")
        }
    }
}

// MARK: - Encoder & Pointer-Backed Containers

private struct PopSinglePassEncoder: Encoder {
    let state: UnsafeMutablePointer<PopJSONEncodingState>
    let slotDepth: Int
    let slotByteOffset: Int
    var codingPath: [any CodingKey] {
        slotDepth > 0 ? state.pointee.materializeCodingPath(depth: slotDepth) : []
    }
    var userInfo: [CodingUserInfoKey: Any] { state.pointee.currentUserInfo }

    func container<Key: CodingKey>(keyedBy type: Key.Type) -> KeyedEncodingContainer<Key> {
        let (depth, gen) = state.pointee.acquireObject(slotDepth: slotDepth, slotByteOffset: slotByteOffset)
        if state.pointee.hasKeyStrategy {
            return transformedKeyedContainer(keyedBy: type, depth: depth, generation: gen)
        }
        return KeyedEncodingContainer(PopKeyedEncodingContainer<Key>(state: state, depth: depth, generation: gen))
    }

    @inline(never)
    private func transformedKeyedContainer<Key: CodingKey>(
        keyedBy type: Key.Type,
        depth: Int,
        generation: UInt32
    ) -> KeyedEncodingContainer<Key> {
        KeyedEncodingContainer(PopTransformedKeyedEncodingContainer<Key>(state: state, depth: depth, generation: generation))
    }

    func unkeyedContainer() -> any UnkeyedEncodingContainer {
        let (depth, gen) = state.pointee.acquireArray(slotDepth: slotDepth, slotByteOffset: slotByteOffset)
        return PopUnkeyedEncodingContainer(state: state, depth: depth, generation: gen)
    }

    func singleValueContainer() -> any SingleValueEncodingContainer {
        PopSingleValueEncodingContainer(state: state, slotDepth: slotDepth, slotByteOffset: slotByteOffset)
    }
}

private struct PopKeyedEncodingContainer<Key: CodingKey>: KeyedEncodingContainerProtocol {
    let state: UnsafeMutablePointer<PopJSONEncodingState>
    let depth: Int
    let generation: UInt32
    var codingPath: [any CodingKey] {
        depth > 0 ? state.pointee.materializeCodingPath(depth: depth) : []
    }

    mutating func encodeNil(forKey key: Key) throws {
        let prefix = try state.pointee.prepareKeyedElement(depth: depth, generation: generation, key: key.stringValue)
        state.pointee.raw.writeNull()
        state.pointee.finishKeyedMember(depth: depth, prefix: prefix)
    }

    mutating func encode(_ value: Bool, forKey key: Key) throws {
        let prefix = try state.pointee.prepareKeyedElement(depth: depth, generation: generation, key: key.stringValue)
        state.pointee.raw.writeBool(value)
        state.pointee.finishKeyedMember(depth: depth, prefix: prefix)
    }

    mutating func encode(_ value: String, forKey key: Key) throws {
        let prefix = try state.pointee.prepareKeyedElement(depth: depth, generation: generation, key: key.stringValue)
        state.pointee.raw.writeString(value)
        state.pointee.finishKeyedMember(depth: depth, prefix: prefix)
    }

    @inline(never)
    private mutating func encodeNonFiniteDouble(_ value: Double, forKey key: Key) throws {
        guard state.pointee.hasNonConformingFloat else {
            try state.pointee.throwNonFiniteDouble(value, pathDepth: depth, extraKey: key)
        }
        let prefix = try state.pointee.prepareKeyedElement(depth: depth, generation: generation, key: key.stringValue)
        try state.pointee.writeNonFiniteDouble(value, pathDepth: depth, extraKey: key)
        state.pointee.finishKeyedMember(depth: depth, prefix: prefix)
    }

    @inline(never)
    private mutating func encodeNonFiniteFloat(_ value: Float, forKey key: Key) throws {
        guard state.pointee.hasNonConformingFloat else {
            try state.pointee.throwNonFiniteFloat(value, pathDepth: depth, extraKey: key)
        }
        let prefix = try state.pointee.prepareKeyedElement(depth: depth, generation: generation, key: key.stringValue)
        try state.pointee.writeNonFiniteFloat(value, pathDepth: depth, extraKey: key)
        state.pointee.finishKeyedMember(depth: depth, prefix: prefix)
    }

    mutating func encode(_ value: Double, forKey key: Key) throws {
        guard value.isFinite else {
            try encodeNonFiniteDouble(value, forKey: key)
            return
        }
        let prefix = try state.pointee.prepareKeyedElement(depth: depth, generation: generation, key: key.stringValue)
        state.pointee.raw.writeFiniteDouble(value)
        state.pointee.finishKeyedMember(depth: depth, prefix: prefix)
    }

    mutating func encode(_ value: Float, forKey key: Key) throws {
        guard value.isFinite else {
            try encodeNonFiniteFloat(value, forKey: key)
            return
        }
        let prefix = try state.pointee.prepareKeyedElement(depth: depth, generation: generation, key: key.stringValue)
        state.pointee.raw.writeFiniteFloat(value)
        state.pointee.finishKeyedMember(depth: depth, prefix: prefix)
    }

    mutating func encode(_ value: Int, forKey key: Key) throws {
        let prefix = try state.pointee.prepareKeyedElement(depth: depth, generation: generation, key: key.stringValue)
        state.pointee.raw.writeInt(value)
        state.pointee.finishKeyedMember(depth: depth, prefix: prefix)
    }

    mutating func encode(_ value: Int8, forKey key: Key) throws {
        let prefix = try state.pointee.prepareKeyedElement(depth: depth, generation: generation, key: key.stringValue)
        state.pointee.raw.writeInt64(Int64(value))
        state.pointee.finishKeyedMember(depth: depth, prefix: prefix)
    }

    mutating func encode(_ value: Int16, forKey key: Key) throws {
        let prefix = try state.pointee.prepareKeyedElement(depth: depth, generation: generation, key: key.stringValue)
        state.pointee.raw.writeInt64(Int64(value))
        state.pointee.finishKeyedMember(depth: depth, prefix: prefix)
    }

    mutating func encode(_ value: Int32, forKey key: Key) throws {
        let prefix = try state.pointee.prepareKeyedElement(depth: depth, generation: generation, key: key.stringValue)
        state.pointee.raw.writeInt64(Int64(value))
        state.pointee.finishKeyedMember(depth: depth, prefix: prefix)
    }

    mutating func encode(_ value: Int64, forKey key: Key) throws {
        let prefix = try state.pointee.prepareKeyedElement(depth: depth, generation: generation, key: key.stringValue)
        state.pointee.raw.writeInt64(value)
        state.pointee.finishKeyedMember(depth: depth, prefix: prefix)
    }

    mutating func encode(_ value: UInt, forKey key: Key) throws {
        let prefix = try state.pointee.prepareKeyedElement(depth: depth, generation: generation, key: key.stringValue)
        state.pointee.raw.writeUInt64(UInt64(value))
        state.pointee.finishKeyedMember(depth: depth, prefix: prefix)
    }

    mutating func encode(_ value: UInt8, forKey key: Key) throws {
        let prefix = try state.pointee.prepareKeyedElement(depth: depth, generation: generation, key: key.stringValue)
        state.pointee.raw.writeUInt64(UInt64(value))
        state.pointee.finishKeyedMember(depth: depth, prefix: prefix)
    }

    mutating func encode(_ value: UInt16, forKey key: Key) throws {
        let prefix = try state.pointee.prepareKeyedElement(depth: depth, generation: generation, key: key.stringValue)
        state.pointee.raw.writeUInt64(UInt64(value))
        state.pointee.finishKeyedMember(depth: depth, prefix: prefix)
    }

    mutating func encode(_ value: UInt32, forKey key: Key) throws {
        let prefix = try state.pointee.prepareKeyedElement(depth: depth, generation: generation, key: key.stringValue)
        state.pointee.raw.writeUInt64(UInt64(value))
        state.pointee.finishKeyedMember(depth: depth, prefix: prefix)
    }

    mutating func encode(_ value: UInt64, forKey key: Key) throws {
        let prefix = try state.pointee.prepareKeyedElement(depth: depth, generation: generation, key: key.stringValue)
        state.pointee.raw.writeUInt64(value)
        state.pointee.finishKeyedMember(depth: depth, prefix: prefix)
    }

    @available(macOS 15.0, iOS 18.0, watchOS 11.0, tvOS 18.0, visionOS 2.0, *)
    mutating func encode(_ value: Int128, forKey key: Key) throws {
        let prefix = try state.pointee.prepareKeyedElement(depth: depth, generation: generation, key: key.stringValue)
        state.pointee.raw.writeInt128(value)
        state.pointee.finishKeyedMember(depth: depth, prefix: prefix)
    }

    @available(macOS 15.0, iOS 18.0, watchOS 11.0, tvOS 18.0, visionOS 2.0, *)
    mutating func encode(_ value: UInt128, forKey key: Key) throws {
        let prefix = try state.pointee.prepareKeyedElement(depth: depth, generation: generation, key: key.stringValue)
        state.pointee.raw.writeUInt128(value)
        state.pointee.finishKeyedMember(depth: depth, prefix: prefix)
    }

    mutating func encode<T: Encodable>(_ value: T, forKey key: Key) throws {
        try state.pointee.prepareActiveScope(depth: depth, generation: generation)
        let cp = state.pointee.checkpoint(depth: depth)
        let prefix = state.pointee.writeKeyedPrefixUnchecked(depth: depth, key: key.stringValue)
        let keyInt = key.intValue
        state.pointee.setPathStep(at: depth, keyByteOffset: prefix.keyStart, intValue: keyInt ?? 0, hasIntValue: keyInt != nil)
        do {
            try PopJSONEncodingState.encodeValue(value, state: state, source: .container)
        } catch {
            state.pointee.rollback(to: cp, depth: depth)
            throw error
        }
        state.pointee.finishKeyedMember(depth: depth, prefix: prefix)
    }

    mutating func encodeIfPresent(_ value: Bool?, forKey key: Key) throws { if let value { try encode(value, forKey: key) } }
    mutating func encodeIfPresent(_ value: String?, forKey key: Key) throws { if let value { try encode(value, forKey: key) } }
    mutating func encodeIfPresent(_ value: Double?, forKey key: Key) throws { if let value { try encode(value, forKey: key) } }
    mutating func encodeIfPresent(_ value: Float?, forKey key: Key) throws { if let value { try encode(value, forKey: key) } }
    mutating func encodeIfPresent(_ value: Int?, forKey key: Key) throws { if let value { try encode(value, forKey: key) } }
    mutating func encodeIfPresent(_ value: Int8?, forKey key: Key) throws { if let value { try encode(value, forKey: key) } }
    mutating func encodeIfPresent(_ value: Int16?, forKey key: Key) throws { if let value { try encode(value, forKey: key) } }
    mutating func encodeIfPresent(_ value: Int32?, forKey key: Key) throws { if let value { try encode(value, forKey: key) } }
    mutating func encodeIfPresent(_ value: Int64?, forKey key: Key) throws { if let value { try encode(value, forKey: key) } }
    mutating func encodeIfPresent(_ value: UInt?, forKey key: Key) throws { if let value { try encode(value, forKey: key) } }
    mutating func encodeIfPresent(_ value: UInt8?, forKey key: Key) throws { if let value { try encode(value, forKey: key) } }
    mutating func encodeIfPresent(_ value: UInt16?, forKey key: Key) throws { if let value { try encode(value, forKey: key) } }
    mutating func encodeIfPresent(_ value: UInt32?, forKey key: Key) throws { if let value { try encode(value, forKey: key) } }
    mutating func encodeIfPresent(_ value: UInt64?, forKey key: Key) throws { if let value { try encode(value, forKey: key) } }
    @available(macOS 15.0, iOS 18.0, watchOS 11.0, tvOS 18.0, visionOS 2.0, *)
    mutating func encodeIfPresent(_ value: Int128?, forKey key: Key) throws { if let value { try encode(value, forKey: key) } }
    @available(macOS 15.0, iOS 18.0, watchOS 11.0, tvOS 18.0, visionOS 2.0, *)
    mutating func encodeIfPresent(_ value: UInt128?, forKey key: Key) throws { if let value { try encode(value, forKey: key) } }
    mutating func encodeIfPresent<T: Encodable>(_ value: T?, forKey key: Key) throws { if let value { try encode(value, forKey: key) } }

    mutating func nestedContainer<NestedKey: CodingKey>(
        keyedBy keyType: NestedKey.Type,
        forKey key: Key
    ) -> KeyedEncodingContainer<NestedKey> {
        let (nestedDepth, nestedGen) = state.pointee.openOrReopenNestedContainer(
            depth: depth,
            generation: generation,
            key: key.stringValue,
            keyInt: key.intValue,
            isObject: true
        )
        return KeyedEncodingContainer(PopKeyedEncodingContainer<NestedKey>(state: state, depth: nestedDepth, generation: nestedGen))
    }

    mutating func nestedUnkeyedContainer(forKey key: Key) -> any UnkeyedEncodingContainer {
        let (nestedDepth, nestedGen) = state.pointee.openOrReopenNestedContainer(
            depth: depth,
            generation: generation,
            key: key.stringValue,
            keyInt: key.intValue,
            isObject: false
        )
        return PopUnkeyedEncodingContainer(state: state, depth: nestedDepth, generation: nestedGen)
    }

    mutating func superEncoder() -> any Encoder {
        guard (try? state.pointee.prepareActiveScope(depth: depth, generation: generation)) != nil else {
            return PopSinglePassEncoder(state: state, slotDepth: -1, slotByteOffset: -1)
        }
        let prefix = state.pointee.writeKeyedPrefixUnchecked(depth: depth, key: "super")
        let finalKeyStart = state.pointee.finishKeyedMember(depth: depth, prefix: prefix)
        state.pointee.setPathStep(at: depth, keyByteOffset: finalKeyStart, intValue: 0, hasIntValue: false)
        state.pointee.awaitingValue = true
        return PopSinglePassEncoder(state: state, slotDepth: state.pointee.scopeDepth, slotByteOffset: state.pointee.raw.count)
    }

    mutating func superEncoder(forKey key: Key) -> any Encoder {
        guard (try? state.pointee.prepareActiveScope(depth: depth, generation: generation)) != nil else {
            return PopSinglePassEncoder(state: state, slotDepth: -1, slotByteOffset: -1)
        }
        let prefix = state.pointee.writeKeyedPrefixUnchecked(depth: depth, key: key.stringValue)
        let finalKeyStart = state.pointee.finishKeyedMember(depth: depth, prefix: prefix)
        let keyInt = key.intValue
        state.pointee.setPathStep(at: depth, keyByteOffset: finalKeyStart, intValue: keyInt ?? 0, hasIntValue: keyInt != nil)
        state.pointee.awaitingValue = true
        return PopSinglePassEncoder(state: state, slotDepth: state.pointee.scopeDepth, slotByteOffset: state.pointee.raw.count)
    }
}

/// Cold-path keyed container used only when `keyEncodingStrategy` is non-default.
private struct PopTransformedKeyedEncodingContainer<Key: CodingKey>: KeyedEncodingContainerProtocol {
    let state: UnsafeMutablePointer<PopJSONEncodingState>
    let depth: Int
    let generation: UInt32
    var codingPath: [any CodingKey] {
        depth > 0 ? state.pointee.materializeCodingPath(depth: depth) : []
    }

    private func prepareTransformedKey(_ key: Key) throws -> PopJSONEncodingState.KeyPrefix {
        try state.pointee.prepareActiveScope(depth: depth, generation: generation)
        let encodedKey = state.pointee.transformKey(key, depth: depth)
        return state.pointee.writeKeyedPrefixUnchecked(depth: depth, key: encodedKey)
    }

    mutating func encodeNil(forKey key: Key) throws {
        let prefix = try prepareTransformedKey(key)
        state.pointee.raw.writeNull()
        state.pointee.finishKeyedMember(depth: depth, prefix: prefix)
    }

    mutating func encode(_ value: Bool, forKey key: Key) throws {
        let prefix = try prepareTransformedKey(key)
        state.pointee.raw.writeBool(value)
        state.pointee.finishKeyedMember(depth: depth, prefix: prefix)
    }

    mutating func encode(_ value: String, forKey key: Key) throws {
        let prefix = try prepareTransformedKey(key)
        state.pointee.raw.writeString(value)
        state.pointee.finishKeyedMember(depth: depth, prefix: prefix)
    }

    mutating func encode(_ value: Double, forKey key: Key) throws {
        if !value.isFinite {
            guard state.pointee.hasNonConformingFloat else {
                try state.pointee.throwNonFiniteDouble(value, pathDepth: depth, extraKey: key)
            }
            let prefix = try prepareTransformedKey(key)
            try state.pointee.writeNonFiniteDouble(value, pathDepth: depth, extraKey: key)
            state.pointee.finishKeyedMember(depth: depth, prefix: prefix)
            return
        }
        let prefix = try prepareTransformedKey(key)
        state.pointee.raw.writeFiniteDouble(value)
        state.pointee.finishKeyedMember(depth: depth, prefix: prefix)
    }

    mutating func encode(_ value: Float, forKey key: Key) throws {
        if !value.isFinite {
            guard state.pointee.hasNonConformingFloat else {
                try state.pointee.throwNonFiniteFloat(value, pathDepth: depth, extraKey: key)
            }
            let prefix = try prepareTransformedKey(key)
            try state.pointee.writeNonFiniteFloat(value, pathDepth: depth, extraKey: key)
            state.pointee.finishKeyedMember(depth: depth, prefix: prefix)
            return
        }
        let prefix = try prepareTransformedKey(key)
        state.pointee.raw.writeFiniteFloat(value)
        state.pointee.finishKeyedMember(depth: depth, prefix: prefix)
    }

    mutating func encode(_ value: Int, forKey key: Key) throws { let prefix = try prepareTransformedKey(key); state.pointee.raw.writeInt(value); state.pointee.finishKeyedMember(depth: depth, prefix: prefix) }
    mutating func encode(_ value: Int8, forKey key: Key) throws { let prefix = try prepareTransformedKey(key); state.pointee.raw.writeInt64(Int64(value)); state.pointee.finishKeyedMember(depth: depth, prefix: prefix) }
    mutating func encode(_ value: Int16, forKey key: Key) throws { let prefix = try prepareTransformedKey(key); state.pointee.raw.writeInt64(Int64(value)); state.pointee.finishKeyedMember(depth: depth, prefix: prefix) }
    mutating func encode(_ value: Int32, forKey key: Key) throws { let prefix = try prepareTransformedKey(key); state.pointee.raw.writeInt64(Int64(value)); state.pointee.finishKeyedMember(depth: depth, prefix: prefix) }
    mutating func encode(_ value: Int64, forKey key: Key) throws { let prefix = try prepareTransformedKey(key); state.pointee.raw.writeInt64(value); state.pointee.finishKeyedMember(depth: depth, prefix: prefix) }
    mutating func encode(_ value: UInt, forKey key: Key) throws { let prefix = try prepareTransformedKey(key); state.pointee.raw.writeUInt64(UInt64(value)); state.pointee.finishKeyedMember(depth: depth, prefix: prefix) }
    mutating func encode(_ value: UInt8, forKey key: Key) throws { let prefix = try prepareTransformedKey(key); state.pointee.raw.writeUInt64(UInt64(value)); state.pointee.finishKeyedMember(depth: depth, prefix: prefix) }
    mutating func encode(_ value: UInt16, forKey key: Key) throws { let prefix = try prepareTransformedKey(key); state.pointee.raw.writeUInt64(UInt64(value)); state.pointee.finishKeyedMember(depth: depth, prefix: prefix) }
    mutating func encode(_ value: UInt32, forKey key: Key) throws { let prefix = try prepareTransformedKey(key); state.pointee.raw.writeUInt64(UInt64(value)); state.pointee.finishKeyedMember(depth: depth, prefix: prefix) }
    mutating func encode(_ value: UInt64, forKey key: Key) throws { let prefix = try prepareTransformedKey(key); state.pointee.raw.writeUInt64(value); state.pointee.finishKeyedMember(depth: depth, prefix: prefix) }
    @available(macOS 15.0, iOS 18.0, watchOS 11.0, tvOS 18.0, visionOS 2.0, *)
    mutating func encode(_ value: Int128, forKey key: Key) throws { let prefix = try prepareTransformedKey(key); state.pointee.raw.writeInt128(value); state.pointee.finishKeyedMember(depth: depth, prefix: prefix) }
    @available(macOS 15.0, iOS 18.0, watchOS 11.0, tvOS 18.0, visionOS 2.0, *)
    mutating func encode(_ value: UInt128, forKey key: Key) throws { let prefix = try prepareTransformedKey(key); state.pointee.raw.writeUInt128(value); state.pointee.finishKeyedMember(depth: depth, prefix: prefix) }

    mutating func encode<T: Encodable>(_ value: T, forKey key: Key) throws {
        try state.pointee.prepareActiveScope(depth: depth, generation: generation)
        let cp = state.pointee.checkpoint(depth: depth)
        let encodedKey = state.pointee.transformKey(key, depth: depth)
        let prefix = state.pointee.writeKeyedPrefixUnchecked(depth: depth, key: encodedKey)
        state.pointee.setOriginalKeyPathStep(at: depth, key: key)
        do {
            try PopJSONEncodingState.encodeValue(value, state: state, source: .container)
        } catch {
            state.pointee.rollback(to: cp, depth: depth)
            throw error
        }
        state.pointee.finishKeyedMember(depth: depth, prefix: prefix)
    }

    mutating func encodeIfPresent(_ value: Bool?, forKey key: Key) throws { if let value { try encode(value, forKey: key) } }
    mutating func encodeIfPresent(_ value: String?, forKey key: Key) throws { if let value { try encode(value, forKey: key) } }
    mutating func encodeIfPresent(_ value: Double?, forKey key: Key) throws { if let value { try encode(value, forKey: key) } }
    mutating func encodeIfPresent(_ value: Float?, forKey key: Key) throws { if let value { try encode(value, forKey: key) } }
    mutating func encodeIfPresent(_ value: Int?, forKey key: Key) throws { if let value { try encode(value, forKey: key) } }
    mutating func encodeIfPresent(_ value: Int8?, forKey key: Key) throws { if let value { try encode(value, forKey: key) } }
    mutating func encodeIfPresent(_ value: Int16?, forKey key: Key) throws { if let value { try encode(value, forKey: key) } }
    mutating func encodeIfPresent(_ value: Int32?, forKey key: Key) throws { if let value { try encode(value, forKey: key) } }
    mutating func encodeIfPresent(_ value: Int64?, forKey key: Key) throws { if let value { try encode(value, forKey: key) } }
    mutating func encodeIfPresent(_ value: UInt?, forKey key: Key) throws { if let value { try encode(value, forKey: key) } }
    mutating func encodeIfPresent(_ value: UInt8?, forKey key: Key) throws { if let value { try encode(value, forKey: key) } }
    mutating func encodeIfPresent(_ value: UInt16?, forKey key: Key) throws { if let value { try encode(value, forKey: key) } }
    mutating func encodeIfPresent(_ value: UInt32?, forKey key: Key) throws { if let value { try encode(value, forKey: key) } }
    mutating func encodeIfPresent(_ value: UInt64?, forKey key: Key) throws { if let value { try encode(value, forKey: key) } }
    @available(macOS 15.0, iOS 18.0, watchOS 11.0, tvOS 18.0, visionOS 2.0, *)
    mutating func encodeIfPresent(_ value: Int128?, forKey key: Key) throws { if let value { try encode(value, forKey: key) } }
    @available(macOS 15.0, iOS 18.0, watchOS 11.0, tvOS 18.0, visionOS 2.0, *)
    mutating func encodeIfPresent(_ value: UInt128?, forKey key: Key) throws { if let value { try encode(value, forKey: key) } }
    mutating func encodeIfPresent<T: Encodable>(_ value: T?, forKey key: Key) throws { if let value { try encode(value, forKey: key) } }

    mutating func nestedContainer<NestedKey: CodingKey>(
        keyedBy keyType: NestedKey.Type,
        forKey key: Key
    ) -> KeyedEncodingContainer<NestedKey> {
        let (nestedDepth, nestedGen) = state.pointee.openOrReopenTransformedNestedContainer(
            depth: depth,
            generation: generation,
            codingKey: key,
            isObject: true
        )
        return KeyedEncodingContainer(PopTransformedKeyedEncodingContainer<NestedKey>(state: state, depth: nestedDepth, generation: nestedGen))
    }

    mutating func nestedUnkeyedContainer(forKey key: Key) -> any UnkeyedEncodingContainer {
        let (nestedDepth, nestedGen) = state.pointee.openOrReopenTransformedNestedContainer(
            depth: depth,
            generation: generation,
            codingKey: key,
            isObject: false
        )
        return PopUnkeyedEncodingContainer(state: state, depth: nestedDepth, generation: nestedGen)
    }

    mutating func superEncoder() -> any Encoder {
        guard (try? state.pointee.prepareActiveScope(depth: depth, generation: generation)) != nil else {
            return PopSinglePassEncoder(state: state, slotDepth: -1, slotByteOffset: -1)
        }
        let encodedKey = state.pointee.transformKey(PopCodingKey.super, depth: depth)
        let prefix = state.pointee.writeKeyedPrefixUnchecked(depth: depth, key: encodedKey)
        state.pointee.finishKeyedMember(depth: depth, prefix: prefix)
        state.pointee.setOriginalKeyPathStep(at: depth, key: PopCodingKey.super)
        state.pointee.awaitingValue = true
        return PopSinglePassEncoder(state: state, slotDepth: state.pointee.scopeDepth, slotByteOffset: state.pointee.raw.count)
    }

    mutating func superEncoder(forKey key: Key) -> any Encoder {
        guard (try? state.pointee.prepareActiveScope(depth: depth, generation: generation)) != nil else {
            return PopSinglePassEncoder(state: state, slotDepth: -1, slotByteOffset: -1)
        }
        let encodedKey = state.pointee.transformKey(key, depth: depth)
        let prefix = state.pointee.writeKeyedPrefixUnchecked(depth: depth, key: encodedKey)
        state.pointee.finishKeyedMember(depth: depth, prefix: prefix)
        state.pointee.setOriginalKeyPathStep(at: depth, key: key)
        state.pointee.awaitingValue = true
        return PopSinglePassEncoder(state: state, slotDepth: state.pointee.scopeDepth, slotByteOffset: state.pointee.raw.count)
    }
}

private struct PopUnkeyedEncodingContainer: UnkeyedEncodingContainer {
    let state: UnsafeMutablePointer<PopJSONEncodingState>
    let depth: Int
    let generation: UInt32
    var count: Int { state.pointee.elementCount(at: depth, generation: generation) }
    var codingPath: [any CodingKey] {
        depth > 0 ? state.pointee.materializeCodingPath(depth: depth) : []
    }

    @inline(never)
    private mutating func encodeNonFiniteDouble(_ value: Double, prepareScope: Bool) throws {
        guard state.pointee.hasNonConformingFloat else {
            try state.pointee.throwNonFiniteDouble(value, pathDepth: depth)
        }
        if prepareScope {
            try state.pointee.prepareUnkeyedElement(depth: depth, generation: generation)
        } else {
            state.pointee.writeUnkeyedPrefixUnchecked(depth: depth)
        }
        try state.pointee.writeNonFiniteDouble(value, pathDepth: depth)
        state.pointee.incrementElementCount(at: depth)
    }

    @inline(never)
    private mutating func encodeNonFiniteFloat(_ value: Float, prepareScope: Bool) throws {
        guard state.pointee.hasNonConformingFloat else {
            try state.pointee.throwNonFiniteFloat(value, pathDepth: depth)
        }
        if prepareScope {
            try state.pointee.prepareUnkeyedElement(depth: depth, generation: generation)
        } else {
            state.pointee.writeUnkeyedPrefixUnchecked(depth: depth)
        }
        try state.pointee.writeNonFiniteFloat(value, pathDepth: depth)
        state.pointee.incrementElementCount(at: depth)
    }

    mutating func encodeNil() throws { try state.pointee.prepareUnkeyedElement(depth: depth, generation: generation); state.pointee.raw.writeNull(); state.pointee.incrementElementCount(at: depth) }
    mutating func encode(_ value: Bool) throws { try state.pointee.prepareUnkeyedElement(depth: depth, generation: generation); state.pointee.raw.writeBool(value); state.pointee.incrementElementCount(at: depth) }
    mutating func encode(_ value: String) throws { try state.pointee.prepareUnkeyedElement(depth: depth, generation: generation); state.pointee.raw.writeString(value); state.pointee.incrementElementCount(at: depth) }
    mutating func encode(_ value: Double) throws {
        guard value.isFinite else {
            try encodeNonFiniteDouble(value, prepareScope: true)
            return
        }
        try state.pointee.prepareUnkeyedElement(depth: depth, generation: generation)
        state.pointee.raw.writeFiniteDouble(value)
        state.pointee.incrementElementCount(at: depth)
    }
    mutating func encode(_ value: Float) throws {
        guard value.isFinite else {
            try encodeNonFiniteFloat(value, prepareScope: true)
            return
        }
        try state.pointee.prepareUnkeyedElement(depth: depth, generation: generation)
        state.pointee.raw.writeFiniteFloat(value)
        state.pointee.incrementElementCount(at: depth)
    }
    mutating func encode(_ value: Int) throws { try state.pointee.prepareUnkeyedElement(depth: depth, generation: generation); state.pointee.raw.writeInt(value); state.pointee.incrementElementCount(at: depth) }
    mutating func encode(_ value: Int8) throws { try state.pointee.prepareUnkeyedElement(depth: depth, generation: generation); state.pointee.raw.writeInt64(Int64(value)); state.pointee.incrementElementCount(at: depth) }
    mutating func encode(_ value: Int16) throws { try state.pointee.prepareUnkeyedElement(depth: depth, generation: generation); state.pointee.raw.writeInt64(Int64(value)); state.pointee.incrementElementCount(at: depth) }
    mutating func encode(_ value: Int32) throws { try state.pointee.prepareUnkeyedElement(depth: depth, generation: generation); state.pointee.raw.writeInt64(Int64(value)); state.pointee.incrementElementCount(at: depth) }
    mutating func encode(_ value: Int64) throws { try state.pointee.prepareUnkeyedElement(depth: depth, generation: generation); state.pointee.raw.writeInt64(value); state.pointee.incrementElementCount(at: depth) }
    mutating func encode(_ value: UInt) throws { try state.pointee.prepareUnkeyedElement(depth: depth, generation: generation); state.pointee.raw.writeUInt64(UInt64(value)); state.pointee.incrementElementCount(at: depth) }
    mutating func encode(_ value: UInt8) throws { try state.pointee.prepareUnkeyedElement(depth: depth, generation: generation); state.pointee.raw.writeUInt64(UInt64(value)); state.pointee.incrementElementCount(at: depth) }
    mutating func encode(_ value: UInt16) throws { try state.pointee.prepareUnkeyedElement(depth: depth, generation: generation); state.pointee.raw.writeUInt64(UInt64(value)); state.pointee.incrementElementCount(at: depth) }
    mutating func encode(_ value: UInt32) throws { try state.pointee.prepareUnkeyedElement(depth: depth, generation: generation); state.pointee.raw.writeUInt64(UInt64(value)); state.pointee.incrementElementCount(at: depth) }
    mutating func encode(_ value: UInt64) throws { try state.pointee.prepareUnkeyedElement(depth: depth, generation: generation); state.pointee.raw.writeUInt64(value); state.pointee.incrementElementCount(at: depth) }
    @available(macOS 15.0, iOS 18.0, watchOS 11.0, tvOS 18.0, visionOS 2.0, *)
    mutating func encode(_ value: Int128) throws { try state.pointee.prepareUnkeyedElement(depth: depth, generation: generation); state.pointee.raw.writeInt128(value); state.pointee.incrementElementCount(at: depth) }
    @available(macOS 15.0, iOS 18.0, watchOS 11.0, tvOS 18.0, visionOS 2.0, *)
    mutating func encode(_ value: UInt128) throws { try state.pointee.prepareUnkeyedElement(depth: depth, generation: generation); state.pointee.raw.writeUInt128(value); state.pointee.incrementElementCount(at: depth) }
    @inline(__always)
    private mutating func encodeFloatingPointElement<T: Encodable>(_ value: T) throws {
        if T.self == Double.self {
            let v = value as! Double
            guard v.isFinite else {
                try encodeNonFiniteDouble(v, prepareScope: false)
                return
            }
            state.pointee.writeUnkeyedPrefixUnchecked(depth: depth)
            state.pointee.raw.writeFiniteDouble(v)
            state.pointee.incrementElementCount(at: depth)
            return
        }
        let v = value as! Float
        guard v.isFinite else {
            try encodeNonFiniteFloat(v, prepareScope: false)
            return
        }
        state.pointee.writeUnkeyedPrefixUnchecked(depth: depth)
        state.pointee.raw.writeFiniteFloat(v)
        state.pointee.incrementElementCount(at: depth)
    }

    mutating func encode<T: Encodable>(_ value: T) throws {
        try state.pointee.prepareActiveScope(depth: depth, generation: generation)
        if T.self == Double.self || T.self == Float.self {
            try encodeFloatingPointElement(value)
            return
        }
        let cp = state.pointee.checkpoint(depth: depth)
        let elemIndex = state.pointee.elementCountUnchecked(at: depth)
        state.pointee.writeUnkeyedPrefixUnchecked(depth: depth)
        state.pointee.setPathStep(at: depth, keyByteOffset: -1, intValue: elemIndex, hasIntValue: true)
        do {
            try PopJSONEncodingState.encodeValue(value, state: state, source: .container)
        } catch {
            state.pointee.rollback(to: cp, depth: depth)
            throw error
        }
        state.pointee.incrementElementCount(at: depth)
    }

    mutating func nestedContainer<NestedKey: CodingKey>(
        keyedBy keyType: NestedKey.Type
    ) -> KeyedEncodingContainer<NestedKey> {
        guard (try? state.pointee.prepareUnkeyedElement(depth: depth, generation: generation)) != nil else {
            return KeyedEncodingContainer(PopKeyedEncodingContainer<NestedKey>(state: state, depth: -1, generation: 0))
        }
        let elemIndex = state.pointee.elementCountUnchecked(at: depth)
        state.pointee.setPathStep(at: depth, keyByteOffset: -1, intValue: elemIndex, hasIntValue: true)
        state.pointee.incrementElementCount(at: depth)
        let (nestedDepth, nestedGen) = state.pointee.openObject()
        if state.pointee.hasKeyStrategy {
            return transformedNestedKeyedContainer(keyedBy: keyType, depth: nestedDepth, generation: nestedGen)
        }
        return KeyedEncodingContainer(PopKeyedEncodingContainer<NestedKey>(state: state, depth: nestedDepth, generation: nestedGen))
    }

    @inline(never)
    private func transformedNestedKeyedContainer<NestedKey: CodingKey>(
        keyedBy keyType: NestedKey.Type,
        depth nestedDepth: Int,
        generation nestedGen: UInt32
    ) -> KeyedEncodingContainer<NestedKey> {
        KeyedEncodingContainer(PopTransformedKeyedEncodingContainer<NestedKey>(state: state, depth: nestedDepth, generation: nestedGen))
    }

    mutating func nestedUnkeyedContainer() -> any UnkeyedEncodingContainer {
        guard (try? state.pointee.prepareUnkeyedElement(depth: depth, generation: generation)) != nil else {
            return PopUnkeyedEncodingContainer(state: state, depth: -1, generation: 0)
        }
        let elemIndex = state.pointee.elementCountUnchecked(at: depth)
        state.pointee.setPathStep(at: depth, keyByteOffset: -1, intValue: elemIndex, hasIntValue: true)
        state.pointee.incrementElementCount(at: depth)
        let (nestedDepth, nestedGen) = state.pointee.openArray()
        return PopUnkeyedEncodingContainer(state: state, depth: nestedDepth, generation: nestedGen)
    }

    mutating func superEncoder() -> any Encoder {
        guard (try? state.pointee.prepareUnkeyedElement(depth: depth, generation: generation)) != nil else {
            return PopSinglePassEncoder(state: state, slotDepth: -1, slotByteOffset: -1)
        }
        let elemIndex = state.pointee.elementCountUnchecked(at: depth)
        state.pointee.setPathStep(at: depth, keyByteOffset: -1, intValue: elemIndex, hasIntValue: true)
        state.pointee.incrementElementCount(at: depth)
        state.pointee.awaitingValue = true
        return PopSinglePassEncoder(state: state, slotDepth: state.pointee.scopeDepth, slotByteOffset: state.pointee.raw.count)
    }
}

private struct PopSingleValueEncodingContainer: SingleValueEncodingContainer {
    let state: UnsafeMutablePointer<PopJSONEncodingState>
    let slotDepth: Int
    let slotByteOffset: Int
    var codingPath: [any CodingKey] {
        slotDepth > 0 ? state.pointee.materializeCodingPath(depth: slotDepth) : []
    }

    @inline(never)
    private mutating func encodeNonFiniteDouble(_ value: Double) throws {
        guard state.pointee.hasNonConformingFloat else {
            try state.pointee.throwNonFiniteDouble(value, pathDepth: slotDepth)
        }
        state.pointee.awaitingValue = false
        try state.pointee.writeNonFiniteDouble(value, pathDepth: slotDepth)
    }

    @inline(never)
    private mutating func encodeNonFiniteFloat(_ value: Float) throws {
        guard state.pointee.hasNonConformingFloat else {
            try state.pointee.throwNonFiniteFloat(value, pathDepth: slotDepth)
        }
        state.pointee.awaitingValue = false
        try state.pointee.writeNonFiniteFloat(value, pathDepth: slotDepth)
    }

    mutating func encodeNil() throws { try state.pointee.checkSingleValueSlot(slotDepth: slotDepth, slotByteOffset: slotByteOffset); state.pointee.awaitingValue = false; state.pointee.raw.writeNull() }
    mutating func encode(_ value: Bool) throws { try state.pointee.checkSingleValueSlot(slotDepth: slotDepth, slotByteOffset: slotByteOffset); state.pointee.awaitingValue = false; state.pointee.raw.writeBool(value) }
    mutating func encode(_ value: String) throws { try state.pointee.checkSingleValueSlot(slotDepth: slotDepth, slotByteOffset: slotByteOffset); state.pointee.awaitingValue = false; state.pointee.raw.writeString(value) }
    mutating func encode(_ value: Double) throws {
        try state.pointee.checkSingleValueSlot(slotDepth: slotDepth, slotByteOffset: slotByteOffset)
        guard value.isFinite else {
            try encodeNonFiniteDouble(value)
            return
        }
        state.pointee.awaitingValue = false
        state.pointee.raw.writeFiniteDouble(value)
    }
    mutating func encode(_ value: Float) throws {
        try state.pointee.checkSingleValueSlot(slotDepth: slotDepth, slotByteOffset: slotByteOffset)
        guard value.isFinite else {
            try encodeNonFiniteFloat(value)
            return
        }
        state.pointee.awaitingValue = false
        state.pointee.raw.writeFiniteFloat(value)
    }
    mutating func encode(_ value: Int) throws { try state.pointee.checkSingleValueSlot(slotDepth: slotDepth, slotByteOffset: slotByteOffset); state.pointee.awaitingValue = false; state.pointee.raw.writeInt(value) }
    mutating func encode(_ value: Int8) throws { try state.pointee.checkSingleValueSlot(slotDepth: slotDepth, slotByteOffset: slotByteOffset); state.pointee.awaitingValue = false; state.pointee.raw.writeInt64(Int64(value)) }
    mutating func encode(_ value: Int16) throws { try state.pointee.checkSingleValueSlot(slotDepth: slotDepth, slotByteOffset: slotByteOffset); state.pointee.awaitingValue = false; state.pointee.raw.writeInt64(Int64(value)) }
    mutating func encode(_ value: Int32) throws { try state.pointee.checkSingleValueSlot(slotDepth: slotDepth, slotByteOffset: slotByteOffset); state.pointee.awaitingValue = false; state.pointee.raw.writeInt64(Int64(value)) }
    mutating func encode(_ value: Int64) throws { try state.pointee.checkSingleValueSlot(slotDepth: slotDepth, slotByteOffset: slotByteOffset); state.pointee.awaitingValue = false; state.pointee.raw.writeInt64(value) }
    mutating func encode(_ value: UInt) throws { try state.pointee.checkSingleValueSlot(slotDepth: slotDepth, slotByteOffset: slotByteOffset); state.pointee.awaitingValue = false; state.pointee.raw.writeUInt64(UInt64(value)) }
    mutating func encode(_ value: UInt8) throws { try state.pointee.checkSingleValueSlot(slotDepth: slotDepth, slotByteOffset: slotByteOffset); state.pointee.awaitingValue = false; state.pointee.raw.writeUInt64(UInt64(value)) }
    mutating func encode(_ value: UInt16) throws { try state.pointee.checkSingleValueSlot(slotDepth: slotDepth, slotByteOffset: slotByteOffset); state.pointee.awaitingValue = false; state.pointee.raw.writeUInt64(UInt64(value)) }
    mutating func encode(_ value: UInt32) throws { try state.pointee.checkSingleValueSlot(slotDepth: slotDepth, slotByteOffset: slotByteOffset); state.pointee.awaitingValue = false; state.pointee.raw.writeUInt64(UInt64(value)) }
    mutating func encode(_ value: UInt64) throws { try state.pointee.checkSingleValueSlot(slotDepth: slotDepth, slotByteOffset: slotByteOffset); state.pointee.awaitingValue = false; state.pointee.raw.writeUInt64(value) }
    @available(macOS 15.0, iOS 18.0, watchOS 11.0, tvOS 18.0, visionOS 2.0, *)
    mutating func encode(_ value: Int128) throws { try state.pointee.checkSingleValueSlot(slotDepth: slotDepth, slotByteOffset: slotByteOffset); state.pointee.awaitingValue = false; state.pointee.raw.writeInt128(value) }
    @available(macOS 15.0, iOS 18.0, watchOS 11.0, tvOS 18.0, visionOS 2.0, *)
    mutating func encode(_ value: UInt128) throws { try state.pointee.checkSingleValueSlot(slotDepth: slotDepth, slotByteOffset: slotByteOffset); state.pointee.awaitingValue = false; state.pointee.raw.writeUInt128(value) }
    mutating func encode<T: Encodable>(_ value: T) throws {
        try state.pointee.checkSingleValueSlot(slotDepth: slotDepth, slotByteOffset: slotByteOffset)
        let cp = state.pointee.checkpoint(depth: -1)
        state.pointee.awaitingValue = false
        do {
            try PopJSONEncodingState.encodeValue(value, state: state, source: .currentPath)
        } catch {
            state.pointee.rollback(to: cp, depth: -1)
            throw error
        }
    }
}
