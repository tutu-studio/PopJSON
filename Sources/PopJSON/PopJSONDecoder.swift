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

/// High-performance, pure-Swift `Codable` JSON decoder powered by a single-pass
/// flat UTF-8 tape, 16-bit per-object key bloom filters, sequential-hint inline
/// key matching, bulk `memchr`/`memcpy` escape decoding, and Eisel-Lemire exact
/// floating-point parsing.
private struct DecoderOptionFlags: OptionSet, Sendable {
    let rawValue: UInt8

    static let keyStrategy = DecoderOptionFlags(rawValue: 1 << 0)
    static let nonConformingFloat = DecoderOptionFlags(rawValue: 1 << 1)
    static let customDate = DecoderOptionFlags(rawValue: 1 << 2)
    static let customData = DecoderOptionFlags(rawValue: 1 << 3)
}

/// Immutable cold-path configuration storage allocated lazily only when a
/// non-default closure, key strategy, non-conforming float strategy, or
/// non-empty `userInfo` is configured.
private final class DecoderRareOptions: @unchecked Sendable {
    let customDate: (@Sendable (any Decoder) throws -> Date)?
    let customData: (@Sendable (any Decoder) throws -> Data)?
    let keyStrategy: PopJSONDecoder.KeyDecodingStrategy
    let nonConformingFloatStrategy: PopJSONDecoder.NonConformingFloatDecodingStrategy
    let userInfo: [CodingUserInfoKey: any Sendable]
    let bridgedUserInfo: [CodingUserInfoKey: Any]?

    init(
        customDate: (@Sendable (any Decoder) throws -> Date)? = nil,
        customData: (@Sendable (any Decoder) throws -> Data)? = nil,
        keyStrategy: PopJSONDecoder.KeyDecodingStrategy = .useDefaultKeys,
        nonConformingFloatStrategy: PopJSONDecoder.NonConformingFloatDecodingStrategy = .throw,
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

public struct PopJSONDecoder: Sendable {
    /// The strategy to use for decoding `Date` values.
    public enum DateDecodingStrategy: Sendable {
        /// Defer to `Date` for decoding (seconds since Apple reference date).
        case deferredToDate
        /// Decode `Date` as a UNIX timestamp in seconds since 1970.
        case secondsSince1970
        /// Decode `Date` as a UNIX timestamp in milliseconds since 1970.
        case millisecondsSince1970
        /// Decode `Date` as an ISO-8601 formatted string.
        case iso8601
        /// Decode `Date` using a custom closure.
        case custom(@Sendable (any Decoder) throws -> Date)
    }

    /// The strategy to use for decoding `Data` values.
    public enum DataDecodingStrategy: Sendable {
        /// Decode `Data` from a strict RFC 4648 Base64 string.
        case base64
        /// Defer to `Data` for decoding (array of byte integers).
        case deferredToData
        /// Decode `Data` using a custom closure.
        case custom(@Sendable (any Decoder) throws -> Data)
    }

    /// The strategy to use for automatically changing the value of keys before decoding.
    public enum KeyDecodingStrategy: Sendable {
        /// Use the keys specified by each type without conversion.
        case useDefaultKeys
        /// Convert from `snake_case` JSON keys to `camelCase` Swift keys (matching `Foundation`).
        case convertFromSnakeCase
        /// Convert each key using a custom closure receiving the full coding path up to and including the key.
        case custom(@Sendable ([any CodingKey]) -> any CodingKey)
    }

    /// The strategy to use for decoding non-conforming IEEE-754 floating-point values (`+∞`, `-∞`, `NaN`).
    public enum NonConformingFloatDecodingStrategy: Sendable, Equatable {
        /// Throw an error upon encountering non-conforming floating-point values.
        case `throw`
        /// Decode non-conforming floating-point values from matching JSON strings.
        case convertFromString(positiveInfinity: String, negativeInfinity: String, nan: String)
    }

    private var rareOptions: DecoderRareOptions? = nil
    private var optionFlags: DecoderOptionFlags = []
    private var fastDateTag: FastDateStrategyTag = .deferredToDate
    private var fastDataTag: FastDataStrategyTag = .base64
    /// Enables JSON5 1.0.0 syntax (comments, trailing commas, single-quoted strings,
    /// unquoted ES5 identifier keys, hex integers, leading/trailing decimal points,
    /// explicit `+`, and `Infinity`/`NaN`). Defaults to `false` (strict RFC 8259).
    public var allowsJSON5: Bool = false
    /// Require an object root, allowing the outer braces to be omitted.
    /// Applies only when parsing input data. Defaults to false.
    public var assumesTopLevelDictionary: Bool = false
    public var maxDepth: Int = DirectJSONParser.defaultMaxDepth

    /// The strategy to use in decoding dates. Defaults to `.deferredToDate`.
    public var dateDecodingStrategy: DateDecodingStrategy {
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
                optionFlags.remove(.customDate)
                if rareOptions != nil { updateRareOptions(customDate: .set(nil)) }
            case .secondsSince1970:
                fastDateTag = .secondsSince1970
                optionFlags.remove(.customDate)
                if rareOptions != nil { updateRareOptions(customDate: .set(nil)) }
            case .millisecondsSince1970:
                fastDateTag = .millisecondsSince1970
                optionFlags.remove(.customDate)
                if rareOptions != nil { updateRareOptions(customDate: .set(nil)) }
            case .iso8601:
                fastDateTag = .iso8601
                optionFlags.remove(.customDate)
                if rareOptions != nil { updateRareOptions(customDate: .set(nil)) }
            case .custom(let fn):
                fastDateTag = .custom
                optionFlags.insert(.customDate)
                updateRareOptions(customDate: .set(fn))
            }
        }
    }

    /// The strategy to use in decoding binary data. Defaults to `.base64`.
    public var dataDecodingStrategy: DataDecodingStrategy {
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
                optionFlags.remove(.customData)
                if rareOptions != nil { updateRareOptions(customData: .set(nil)) }
            case .deferredToData:
                fastDataTag = .deferredToData
                optionFlags.remove(.customData)
                if rareOptions != nil { updateRareOptions(customData: .set(nil)) }
            case .custom(let fn):
                fastDataTag = .custom
                optionFlags.insert(.customData)
                updateRareOptions(customData: .set(fn))
            }
        }
    }

    /// The strategy to use for decoding keys. Defaults to `.useDefaultKeys`.
    public var keyDecodingStrategy: KeyDecodingStrategy {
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

    /// The strategy to use in decoding non-conforming numbers. Defaults to `.throw`.
    public var nonConformingFloatDecodingStrategy: NonConformingFloatDecodingStrategy {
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

    /// Contextual user-provided information for use during decoding.
    public var userInfo: [CodingUserInfoKey: any Sendable] {
        get { rareOptions?.userInfo ?? [:] }
        set {
            if newValue.isEmpty && rareOptions == nil { return }
            updateRareOptions(userInfo: .set(newValue))
        }
    }

    private mutating func updateRareOptions(
        customDate: OptionPatch<(@Sendable (any Decoder) throws -> Date)?> = .keep,
        customData: OptionPatch<(@Sendable (any Decoder) throws -> Data)?> = .keep,
        keyStrategy: OptionPatch<KeyDecodingStrategy> = .keep,
        nonConformingFloatStrategy: OptionPatch<NonConformingFloatDecodingStrategy> = .keep,
        userInfo: OptionPatch<[CodingUserInfoKey: any Sendable]> = .keep
    ) {
        let cur = rareOptions
        let cd: (@Sendable (any Decoder) throws -> Date)? = switch customDate {
        case .keep: cur?.customDate
        case .set(let v): v
        }
        let cb: (@Sendable (any Decoder) throws -> Data)? = switch customData {
        case .keep: cur?.customData
        case .set(let v): v
        }
        let k: KeyDecodingStrategy = switch keyStrategy {
        case .keep: cur?.keyStrategy ?? .useDefaultKeys
        case .set(let v): v
        }
        let f: NonConformingFloatDecodingStrategy = switch nonConformingFloatStrategy {
        case .keep: cur?.nonConformingFloatStrategy ?? .throw
        case .set(let v): v
        }
        let u: [CodingUserInfoKey: any Sendable] = switch userInfo {
        case .keep: cur?.userInfo ?? [:]
        case .set(let v): v
        }
        if optionFlags.isEmpty && u.isEmpty {
            rareOptions = nil
        } else {
            rareOptions = DecoderRareOptions(
                customDate: cd,
                customData: cb,
                keyStrategy: k,
                nonConformingFloatStrategy: f,
                userInfo: u
            )
        }
    }

    public init() {}

    public func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        if assumesTopLevelDictionary {
            return try decodeDictionaryRoot(type, from: data)
        }
        if allowsJSON5 {
            return try decodeJSON5(type, from: data)
        }
        if type == JSONValue.self {
            return try DirectJSONParser.parseFirstKeyWins(JSONValue.self, from: data, maxDepth: maxDepth) as! T
        }
        if type == [JSONValue].self {
            return try DirectJSONParser.parseArrayFirstKeyWins(JSONValue.self, from: data, maxDepth: maxDepth) as! T
        }
        if type == [String: JSONValue].self {
            return try DirectJSONParser.parseObjectFirstKeyWins(JSONValue.self, from: data, maxDepth: maxDepth) as! T
        }
        guard data.count < Int(Int32.max) else {
            throw DecodingError.dataCorrupted(
                .init(codingPath: [], debugDescription: "JSON payload exceeds maximum supported size (2 GiB)")
            )
        }
        if rareOptions != nil {
            return try decodeWithRareOptions(type, from: data)
        }
        return try Self.decodeCore(
            type,
            from: data,
            rarePtr: nil,
            convertedMaps: nil,
            activeOptionFlags: [],
            fastDateTag: fastDateTag,
            fastDataTag: fastDataTag,
            maxDepth: maxDepth
        )
    }

    @inline(never)
    private func decodeDictionaryRoot<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        // An empty fragment represents an empty object, even for an empty Data buffer.
        let input = data.isEmpty ? Data("{}".utf8) : data
        if allowsJSON5 {
            return try decodeJSON5(type, from: input)
        }
        guard input.count < Int(Int32.max) else {
            throw DecodingError.dataCorrupted(
                .init(codingPath: [], debugDescription: "JSON payload exceeds maximum supported size (2 GiB)")
            )
        }
        return try input.withUnsafeBytes { raw in
            let bytes = raw.baseAddress!.assumingMemoryBound(to: UInt8.self)
            let built = try TapeBuilder.buildOwned(
                bytes: bytes, count: raw.count, maxDepth: maxDepth, assumesTopLevelDictionary: true
            )
            defer { free(built.entries) }
            return try decode(
                type, fromPrebuiltTape: bytes, byteCount: raw.count,
                entries: built.entries, entryCount: built.entryCount, rootIndex: 0
            )
        }
    }

    @inline(never)
    private func decodeJSON5<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        let built = try data.withUnsafeBytes { raw in
            guard !raw.isEmpty, let rawBase = raw.baseAddress else {
                throw DirectJSONError.emptyInput
            }
            return try JSON5TapeBuilder.buildOwned(
                bytes: rawBase.assumingMemoryBound(to: UInt8.self),
                count: raw.count,
                maxDepth: maxDepth,
                assumesTopLevelDictionary: assumesTopLevelDictionary
            )
        }
        defer {
            free(built.entries)
            free(built.bytes)
        }
        return try decode(
            type,
            fromPrebuiltTape: built.bytes,
            byteCount: built.byteCount,
            entries: built.entries,
            entryCount: built.entryCount,
            rootIndex: 0
        )
    }

    @inline(never)
    private func decodeWithRareOptions<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        let rare = rareOptions
        let flags = optionFlags
        let fDate = fastDateTag
        let fData = fastDataTag
        let depthLimit = maxDepth
        return try withExtendedLifetime(rare) {
            let rarePtr: UnsafeRawPointer? = rare.map { UnsafeRawPointer(Unmanaged.passUnretained($0).toOpaque()) }
            var convertedMaps = ConvertedKeyStorage()
            return try withUnsafeMutablePointer(to: &convertedMaps) { mapsPtr in
                try Self.decodeCore(
                    type,
                    from: data,
                    rarePtr: rarePtr,
                    convertedMaps: flags.contains(.keyStrategy) ? mapsPtr : nil,
                    activeOptionFlags: flags,
                    fastDateTag: fDate,
                    fastDataTag: fData,
                    maxDepth: depthLimit
                )
            }
        }
    }

    @inline(__always)
    private static func decodeCore<T: Decodable>(
        _ type: T.Type,
        from data: Data,
        rarePtr: UnsafeRawPointer?,
        convertedMaps: UnsafeMutablePointer<ConvertedKeyStorage>?,
        activeOptionFlags: DecoderOptionFlags,
        fastDateTag: FastDateStrategyTag,
        fastDataTag: FastDataStrategyTag,
        maxDepth: Int
    ) throws -> T {
        return try data.withUnsafeBytes { raw in
            guard !raw.isEmpty, let rawBase = raw.baseAddress else {
                throw DirectJSONError.emptyInput
            }
            let bytes = rawBase.assumingMemoryBound(to: UInt8.self)
            return try withUnsafeTemporaryAllocation(of: KeyedLookupSlot.self, capacity: JSONTape.inlineSlotCount) { slotsBuf in
                let slotsPtr = slotsBuf.baseAddress!
                return try withUnsafeTemporaryAllocation(of: PathNode.self, capacity: JSONTape.inlinePathNodeCount) { pathBuf in
                    let pathPtr = pathBuf.baseAddress!
                    if raw.count <= 256 {
                        let cap = max(16, raw.count)
                        return try withUnsafeTemporaryAllocation(of: TapeEntry.self, capacity: cap) { stackEntries in
                            try decodeWithBuffer(
                                bytes: bytes,
                                byteCount: raw.count,
                                initialEntries: stackEntries.baseAddress!,
                                initialCapacity: cap,
                                ownsInitialEntries: false,
                                inlineSlots: slotsPtr,
                                inlinePathNodes: pathPtr,
                                rareOptions: rarePtr,
                                convertedMaps: convertedMaps,
                                activeOptionFlags: activeOptionFlags,
                                fastDateTag: fastDateTag,
                                fastDataTag: fastDataTag,
                                maxDepth: maxDepth,
                                type: type
                            )
                        }
                    } else {
                        let cap = max(32, raw.count / 6)
                        guard let heapRaw = malloc(cap &* MemoryLayout<TapeEntry>.stride) else {
                            fatalError("TapeBuilder allocation failed")
                        }
                        let heapEntries = heapRaw.assumingMemoryBound(to: TapeEntry.self)
                        return try decodeWithBuffer(
                            bytes: bytes,
                            byteCount: raw.count,
                            initialEntries: heapEntries,
                            initialCapacity: cap,
                            ownsInitialEntries: true,
                            inlineSlots: slotsPtr,
                            inlinePathNodes: pathPtr,
                            rareOptions: rarePtr,
                            convertedMaps: convertedMaps,
                            activeOptionFlags: activeOptionFlags,
                            fastDateTag: fastDateTag,
                            fastDataTag: fastDataTag,
                            maxDepth: maxDepth,
                            type: type
                        )
                    }
                }
            }
        }
    }

    @inline(__always)
    private static func decodeWithBuffer<T: Decodable>(
        bytes: UnsafePointer<UInt8>,
        byteCount: Int,
        initialEntries: UnsafeMutablePointer<TapeEntry>,
        initialCapacity: Int,
        ownsInitialEntries: Bool,
        inlineSlots: UnsafeMutablePointer<KeyedLookupSlot>,
        inlinePathNodes: UnsafeMutablePointer<PathNode>,
        rareOptions: UnsafeRawPointer?,
        convertedMaps: UnsafeMutablePointer<ConvertedKeyStorage>?,
        activeOptionFlags: DecoderOptionFlags,
        fastDateTag: FastDateStrategyTag,
        fastDataTag: FastDataStrategyTag,
        maxDepth: Int,
        type: T.Type
    ) throws -> T {
        var tape = try JSONTape.build(
            bytes: bytes,
            byteCount: byteCount,
            initialEntries: initialEntries,
            initialCapacity: initialCapacity,
            ownsInitialEntries: ownsInitialEntries,
            inlineSlots: inlineSlots,
            inlinePathNodes: inlinePathNodes,
            rareOptions: rareOptions,
            convertedMaps: convertedMaps,
            optionFlags: activeOptionFlags,
            fastDateTag: fastDateTag,
            fastDataTag: fastDataTag,
            maxDepth: maxDepth
        )
        defer { tape.deallocate() }
        return try withUnsafeMutablePointer(to: &tape) { tapePtr in
            let decoder = PopTapeDecoder(
                tape: tapePtr,
                index: 0,
                depth: 0,
                pathNode: -1
            )
            return try decoder.unbox(type, at: 0)
        }
    }

    internal func decode<T: Decodable>(
        _ type: T.Type,
        fromPrebuiltTape bytes: UnsafePointer<UInt8>,
        byteCount: Int,
        entries: UnsafeMutablePointer<TapeEntry>,
        entryCount: Int,
        rootIndex: Int
    ) throws -> T {
        if rareOptions != nil {
            return try decodePrebuiltWithRareOptions(
                type,
                bytes: bytes,
                byteCount: byteCount,
                entries: entries,
                entryCount: entryCount,
                rootIndex: rootIndex
            )
        }
        return try Self.decodePrebuiltCore(
            type,
            bytes: bytes,
            byteCount: byteCount,
            entries: entries,
            entryCount: entryCount,
            rootIndex: rootIndex,
            rarePtr: nil,
            convertedMaps: nil,
            activeOptionFlags: [],
            fastDateTag: fastDateTag,
            fastDataTag: fastDataTag,
            maxDepth: maxDepth
        )
    }

    @inline(never)
    private func decodePrebuiltWithRareOptions<T: Decodable>(
        _ type: T.Type,
        bytes: UnsafePointer<UInt8>,
        byteCount: Int,
        entries: UnsafeMutablePointer<TapeEntry>,
        entryCount: Int,
        rootIndex: Int
    ) throws -> T {
        let rare = rareOptions
        let flags = optionFlags
        let fDate = fastDateTag
        let fData = fastDataTag
        let depthLimit = maxDepth
        return try withExtendedLifetime(rare) {
            let rarePtr: UnsafeRawPointer? = rare.map { UnsafeRawPointer(Unmanaged.passUnretained($0).toOpaque()) }
            var convertedMaps = ConvertedKeyStorage()
            return try withUnsafeMutablePointer(to: &convertedMaps) { mapsPtr in
                try Self.decodePrebuiltCore(
                    type,
                    bytes: bytes,
                    byteCount: byteCount,
                    entries: entries,
                    entryCount: entryCount,
                    rootIndex: rootIndex,
                    rarePtr: rarePtr,
                    convertedMaps: flags.contains(.keyStrategy) ? mapsPtr : nil,
                    activeOptionFlags: flags,
                    fastDateTag: fDate,
                    fastDataTag: fData,
                    maxDepth: depthLimit
                )
            }
        }
    }

    private static func decodePrebuiltCore<T: Decodable>(
        _ type: T.Type,
        bytes: UnsafePointer<UInt8>,
        byteCount: Int,
        entries: UnsafeMutablePointer<TapeEntry>,
        entryCount: Int,
        rootIndex: Int,
        rarePtr: UnsafeRawPointer?,
        convertedMaps: UnsafeMutablePointer<ConvertedKeyStorage>?,
        activeOptionFlags: DecoderOptionFlags,
        fastDateTag: FastDateStrategyTag,
        fastDataTag: FastDataStrategyTag,
        maxDepth: Int
    ) throws -> T {
        try withUnsafeTemporaryAllocation(of: KeyedLookupSlot.self, capacity: JSONTape.inlineSlotCount) { slotsBuf in
            let slotsPtr = slotsBuf.baseAddress!
            return try withUnsafeTemporaryAllocation(of: PathNode.self, capacity: JSONTape.inlinePathNodeCount) { pathBuf in
                let pathPtr = pathBuf.baseAddress!
                var tape = JSONTape(
                    base: bytes,
                    byteCount: byteCount,
                    entries: entries,
                    entryCount: entryCount,
                    ownsEntries: false,
                    inlineSlots: slotsPtr,
                    inlinePathNodes: pathPtr,
                    rareOptions: rarePtr,
                    convertedMaps: convertedMaps,
                    optionFlags: activeOptionFlags,
                    fastDateTag: fastDateTag,
                    fastDataTag: fastDataTag,
                    maxDepth: maxDepth
                )
                defer { tape.deallocate() }
                return try withUnsafeMutablePointer(to: &tape) { tapePtr in
                    let decoder = PopTapeDecoder(
                        tape: tapePtr,
                        index: rootIndex,
                        depth: 0,
                        pathNode: -1
                    )
                    return try decoder.unbox(type, at: rootIndex)
                }
            }
        }
    }
}

private struct ConvertedKeyEntry {
    let keyString: String
    let keyInt: Int?
    let valIdx: Int32
}

private struct ConvertedKeyStorage {
    var maps: [ConvertedKeyMap] = []
    // Only custom strategies need concrete model keys. Reuse slots as path nodes unwind.
    var pathKeys: [Int: any CodingKey] = [:]
}

private struct ConvertedKeyMap {
    var entries: [ConvertedKeyEntry]
    var indexByKey: [String: Int]
}

// MARK: - Stack-Hosted Raw Backing Tape (Zero ARC / Zero Exclusivity / Zero Bounds Checks)

internal struct PopCodingKey: CodingKey {
    let stringValue: String
    let intValue: Int?

    init(stringValue: String) {
        self.stringValue = stringValue
        self.intValue = nil
    }

    init(stringValue: String, intValue: Int?) {
        self.stringValue = stringValue
        self.intValue = intValue
    }

    init(intValue: Int) {
        self.stringValue = "Index \(intValue)"
        self.intValue = intValue
    }

    static let `super` = PopCodingKey(stringValue: "super")
}

/// Zero-ARC stack-hosted coding-path step recorded lazily on `JSONTape`.
/// - `keyTapeIndex >= 0`: tape entry index of the JSON string key.
/// - `keyTapeIndex == -1`: array index stored in `intValue`.
/// - `keyTapeIndex == -2`: literal `"super"` key.
/// - `keyTapeIndex == -3`: sentinel meaning no additional leaf step.
/// - `keyTapeIndex == -4`: original model key in `pathKeys[intValue]`.
/// - `keyTapeIndex <= -5`: converted key in `maps[Int(-(keyTapeIndex + 5))].entries[Int(aux & 0x7FFF_FFFF)]`.
private struct RawPathStep {
    var keyTapeIndex: Int32
    var aux: UInt32
    var intValue: Int

    static let none = RawPathStep(keyTapeIndex: -3, aux: 0, intValue: 0)
    static let superKey = RawPathStep(keyTapeIndex: -2, aux: 0, intValue: 0)

    @inline(__always)
    static func keyIndex(_ idx: Int32, intValue: Int? = nil) -> RawPathStep {
        if let iv = intValue {
            return RawPathStep(keyTapeIndex: idx, aux: 0x8000_0000, intValue: iv)
        }
        return RawPathStep(keyTapeIndex: idx, aux: 0, intValue: 0)
    }

    @inline(__always)
    static func convertedKey(mapIndex: Int32, entryIndex: Int, intValue: Int?) -> RawPathStep {
        let encodedMap = -(mapIndex &+ 5)
        let baseAux = UInt32(truncatingIfNeeded: entryIndex) & 0x7FFF_FFFF
        if let iv = intValue {
            return RawPathStep(keyTapeIndex: encodedMap, aux: baseAux | 0x8000_0000, intValue: iv)
        }
        return RawPathStep(keyTapeIndex: encodedMap, aux: baseAux, intValue: 0)
    }

    @inline(__always)
    static func arrayIndex(_ idx: Int) -> RawPathStep {
        RawPathStep(keyTapeIndex: -1, aux: 0x8000_0000, intValue: idx)
    }
}

/// Immutable parent-linked path node stored in a zero-ARC arena on `JSONTape`.
/// Sibling containers each keep their own node index, preventing path cross-talk.
private struct PathNode {
    var parent: Int32 // -1 for root
    var depth: Int32  // 1-based depth (fills alignment padding; zero extra struct size)
    var step: RawPathStep
}

private struct KeyedLookupSlot {
    var objectIndex: Int = -1
    var hint: Int = 0
    var linearSteps: Int = 0
    var keyTable: UnsafeMutablePointer<Int32>? = nil
    var keyTableCap: Int = 0
    var keyTableMask: Int = 0
    var tableBuilt: Bool = false
    var hasDuplicates: Bool = false
}

private struct JSONTape {
    static let inlineSlotCount = 32
    static let inlinePathNodeCount = 64
    static let smallObjectKeyThreshold = 16
    static let lazyHashStepBudget = 20

    let base: UnsafePointer<UInt8>
    let byteCount: Int
    let entries: UnsafeMutablePointer<TapeEntry>
    let entryCount: Int
    let ownsEntries: Bool
    let inlineSlots: UnsafeMutablePointer<KeyedLookupSlot>
    let inlinePathNodes: UnsafeMutablePointer<PathNode>
    let rareOptions: UnsafeRawPointer?
    let convertedMaps: UnsafeMutablePointer<ConvertedKeyStorage>?
    let optionFlags: DecoderOptionFlags
    let fastDateTag: FastDateStrategyTag
    let fastDataTag: FastDataStrategyTag
    let maxDepth: Int
    var inlineSlotsInitialized: UInt32 = 0
    var nextInlineSlot: Int = 0
    var overflowSlots: UnsafeMutablePointer<KeyedLookupSlot>? = nil
    var overflowSlotsCapacity: Int = 0
    var overflowSlotsCount: Int = 0
    var pathNodeCount: Int = 0
    var overflowPathNodes: UnsafeMutablePointer<PathNode>? = nil
    var overflowPathCapacity: Int = 0
    private var dynamicScratch: UnsafeMutablePointer<UInt8>? = nil
    private var dynamicScratchCap: Int = 0

    init(
        base: UnsafePointer<UInt8>,
        byteCount: Int,
        entries: UnsafeMutablePointer<TapeEntry>,
        entryCount: Int,
        ownsEntries: Bool,
        inlineSlots: UnsafeMutablePointer<KeyedLookupSlot>,
        inlinePathNodes: UnsafeMutablePointer<PathNode>,
        rareOptions: UnsafeRawPointer?,
        convertedMaps: UnsafeMutablePointer<ConvertedKeyStorage>?,
        optionFlags: DecoderOptionFlags,
        fastDateTag: FastDateStrategyTag,
        fastDataTag: FastDataStrategyTag,
        maxDepth: Int
    ) {
        self.base = base
        self.byteCount = byteCount
        self.entries = entries
        self.entryCount = entryCount
        self.ownsEntries = ownsEntries
        self.inlineSlots = inlineSlots
        self.inlinePathNodes = inlinePathNodes
        self.rareOptions = rareOptions
        self.convertedMaps = convertedMaps
        self.optionFlags = optionFlags
        self.fastDateTag = fastDateTag
        self.fastDataTag = fastDataTag
        self.maxDepth = maxDepth
    }

    @inline(__always)
    var hasKeyStrategy: Bool { optionFlags.contains(.keyStrategy) }

    @inline(__always)
    var hasNonConformingFloat: Bool { optionFlags.contains(.nonConformingFloat) }

    @inline(__always)
    var hasCustomDate: Bool { optionFlags.contains(.customDate) }

    @inline(__always)
    var hasCustomData: Bool { optionFlags.contains(.customData) }

    @inline(__always)
    var rare: DecoderRareOptions? {
        rareOptions.map { Unmanaged<DecoderRareOptions>.fromOpaque($0).takeUnretainedValue() }
    }

    @inline(__always)
    var currentUserInfo: [CodingUserInfoKey: Any] {
        rare?.bridgedUserInfo ?? [:]
    }

    @inline(__always)
    var currentDateStrategy: PopJSONDecoder.DateDecodingStrategy {
        switch fastDateTag {
        case .deferredToDate: return .deferredToDate
        case .secondsSince1970: return .secondsSince1970
        case .millisecondsSince1970: return .millisecondsSince1970
        case .iso8601: return .iso8601
        case .custom:
            if let fn = rare?.customDate { return .custom(fn) }
            return .deferredToDate
        }
    }

    @inline(__always)
    var currentDataStrategy: PopJSONDecoder.DataDecodingStrategy {
        switch fastDataTag {
        case .base64: return .base64
        case .deferredToData: return .deferredToData
        case .custom:
            if let fn = rare?.customData { return .custom(fn) }
            return .base64
        }
    }

    @inline(never)
    func makeNullDecoder(pathNode: Int32, appending key: any CodingKey) -> PopNullDecoder {
        PopNullDecoder(
            codingPath: materializeCodingPath(pathNode: pathNode, appending: key),
            userInfo: currentUserInfo,
            dateStrategy: currentDateStrategy,
            dataStrategy: currentDataStrategy
        )
    }

    mutating func deallocate() {
        if ownsEntries {
            free(entries)
        }
        var mask = inlineSlotsInitialized
        while mask != 0 {
            let bit = mask.trailingZeroBitCount
            mask &= mask &- 1
            if let t = inlineSlots[bit].keyTable {
                free(t)
                inlineSlots[bit].keyTable = nil
            }
        }
        inlineSlotsInitialized = 0
        if let ov = overflowSlots {
            for i in 0..<overflowSlotsCapacity {
                if let t = ov[i].keyTable {
                    free(t)
                }
            }
            ov.deallocate()
            overflowSlots = nil
            overflowSlotsCapacity = 0
            overflowSlotsCount = 0
        }
        if let ovp = overflowPathNodes {
            free(ovp)
            overflowPathNodes = nil
            overflowPathCapacity = 0
        }
        if let dyn = dynamicScratch {
            free(dyn)
            dynamicScratch = nil
        }
    }

    @inline(__always)
    mutating func pushPathNode(parent: Int32, step: RawPathStep) -> Int32 {
        let depth: Int32 = parent >= 0 ? (pathNode(at: parent).depth &+ 1) : 1
        let id = pathNodeCount
        if id < Self.inlinePathNodeCount {
            inlinePathNodes[id] = PathNode(parent: parent, depth: depth, step: step)
            pathNodeCount = id &+ 1
            return Int32(id)
        }
        return pushOverflowPathNode(parent: parent, depth: depth, step: step)
    }

    @inline(never)
    private mutating func pushOverflowPathNode(parent: Int32, depth: Int32, step: RawPathStep) -> Int32 {
        let id = pathNodeCount
        let ovIdx = id &- Self.inlinePathNodeCount
        if ovIdx >= overflowPathCapacity {
            let newCap = max(64, max(overflowPathCapacity &* 2, ovIdx &+ 1))
            let byteSize = newCap &* MemoryLayout<PathNode>.stride
            let raw = overflowPathNodes == nil ? malloc(byteSize) : realloc(overflowPathNodes, byteSize)
            guard let raw else { fatalError("JSONTape path node allocation failed") }
            overflowPathNodes = raw.assumingMemoryBound(to: PathNode.self)
            overflowPathCapacity = newCap
        }
        overflowPathNodes![ovIdx] = PathNode(parent: parent, depth: depth, step: step)
        pathNodeCount = id &+ 1
        return Int32(id)
    }

    @inline(__always)
    private func pathNode(at id: Int32) -> PathNode {
        let i = Int(id)
        if i < Self.inlinePathNodeCount {
            return inlinePathNodes[i]
        }
        return overflowPathNodes![i &- Self.inlinePathNodeCount]
    }

    @inline(never)
    private func decodeStringNonMutating(at index: Int) -> String {
        let entry = entries[index]
        guard entry.tag == .string else { return "" }
        return TapeReader.decodeString(base: base, entry: entry)
    }

    @inline(__always)
    private func codingKey(for step: RawPathStep) -> any CodingKey {
        if step.keyTapeIndex >= 0 {
            let name = decodeStringNonMutating(at: Int(step.keyTapeIndex))
            return PopCodingKey(stringValue: name, intValue: (step.aux & 0x8000_0000) != 0 ? step.intValue : nil)
        }
        if step.keyTapeIndex == -1 {
            return PopCodingKey(intValue: step.intValue)
        }
        if step.keyTapeIndex == -2 {
            return PopCodingKey.super
        }
        if step.keyTapeIndex == -4 {
            return convertedMaps!.pointee.pathKeys[step.intValue]!
        }
        let mapIdx = Int(-(step.keyTapeIndex &+ 5))
        let entryIdx = Int(step.aux & 0x7FFF_FFFF)
        let entry = convertedMaps!.pointee.maps[mapIdx].entries[entryIdx]
        let iv: Int? = (step.aux & 0x8000_0000) != 0 ? step.intValue : entry.keyInt
        return PopCodingKey(stringValue: entry.keyString, intValue: iv)
    }

    @inline(never)
    mutating func buildConvertedKeyMap(
        objectIndex: Int,
        endIndex: Int,
        memberCount: Int,
        pathNode: Int32
    ) -> Int32 {
        var entriesList: [ConvertedKeyEntry] = []
        entriesList.reserveCapacity(memberCount)
        var indexByKey: [String: Int] = Dictionary(minimumCapacity: memberCount)

        switch rare?.keyStrategy ?? .useDefaultKeys {
        case .useDefaultKeys:
            break
        case .convertFromSnakeCase:
            var cur = objectIndex &+ 1
            while cur < endIndex {
                let keyEntry = entries[cur]
                let converted: String
                if keyEntry.flags == 0 {
                    let len = Int(keyEntry.b)
                    converted = len > 0
                        ? PopJSONKeyTransform.convertFromSnakeCaseUTF8(base.advanced(by: Int(keyEntry.a)), count: len)
                        : ""
                } else {
                    let rawKey = decodeEscapedString(start: Int(keyEntry.a), length: Int(keyEntry.b))
                    converted = PopJSONKeyTransform.convertFromSnakeCase(rawKey)
                }
                if indexByKey[converted] == nil {
                    indexByKey[converted] = entriesList.count
                    entriesList.append(ConvertedKeyEntry(keyString: converted, keyInt: nil, valIdx: Int32(cur &+ 1)))
                }
                cur = nextIndex(after: cur &+ 1)
            }
        case .custom(let transform):
            var keyPath = materializeCodingPath(pathNode: pathNode)
            keyPath.append(PopCodingKey(stringValue: ""))
            let lastPos = keyPath.count &- 1
            var cur = objectIndex &+ 1
            while cur < endIndex {
                let rawKey = (try? decodeString(at: cur)) ?? ""
                keyPath[lastPos] = PopCodingKey(stringValue: rawKey)
                let convertedKey = transform(keyPath)
                let name = convertedKey.stringValue
                if indexByKey[name] == nil {
                    indexByKey[name] = entriesList.count
                    entriesList.append(
                        ConvertedKeyEntry(keyString: name, keyInt: convertedKey.intValue, valIdx: Int32(cur &+ 1))
                    )
                }
                cur = nextIndex(after: cur &+ 1)
            }
        }

        let mapId = Int32(convertedMaps!.pointee.maps.count)
        convertedMaps!.pointee.maps.append(ConvertedKeyMap(entries: entriesList, indexByKey: indexByKey))
        return mapId
    }

    @inline(never)
    func materializeCodingPath(
        pathNode nodeId: Int32,
        leafStep: RawPathStep = .none,
        appending extraKey: (any CodingKey)? = nil
    ) -> [any CodingKey] {
        let hasLeaf = leafStep.keyTapeIndex != -3
        if nodeId < 0 && !hasLeaf && extraKey == nil { return [] }
        let chainDepth = nodeId >= 0 ? Int(pathNode(at: nodeId).depth) : 0
        let total = chainDepth &+ (hasLeaf ? 1 : 0) &+ (extraKey != nil ? 1 : 0)
        var path: [any CodingKey] = []
        path.reserveCapacity(total)
        if chainDepth > 0 {
            withUnsafeTemporaryAllocation(of: Int32.self, capacity: chainDepth) { ids in
                var cur = nodeId
                var idx = chainDepth &- 1
                while idx >= 0 {
                    ids[idx] = cur
                    cur = pathNode(at: cur).parent
                    idx &-= 1
                }
                var i = 0
                while i < chainDepth {
                    path.append(codingKey(for: pathNode(at: ids[i]).step))
                    i &+= 1
                }
            }
        }
        if hasLeaf {
            path.append(codingKey(for: leafStep))
        }
        if let extraKey {
            path.append(extraKey)
        }
        return path
    }

    @inline(never)
    func scalarError(
        _ expectedType: Any.Type,
        at index: Int,
        pathNode: Int32,
        leafStep: RawPathStep
    ) -> DecodingError {
        let tag = entries[index].tag
        let path = materializeCodingPath(pathNode: pathNode, leafStep: leafStep)
        if tag == .null {
            return DecodingError.valueNotFound(
                expectedType,
                .init(codingPath: path, debugDescription: "Expected non-null value but found null instead.")
            )
        }
        return DecodingError.typeMismatch(
            expectedType,
            .init(codingPath: path, debugDescription: "Type mismatch while decoding JSON value.")
        )
    }

    @inline(never)
    func numberDataCorrupted(
        _ expectedType: Any.Type,
        at index: Int,
        pathNode: Int32,
        leafStep: RawPathStep
    ) -> DecodingError {
        let path = materializeCodingPath(pathNode: pathNode, leafStep: leafStep)
        return DecodingError.dataCorrupted(
            .init(codingPath: path, debugDescription: "Parsed JSON number does not fit in requested numeric type.")
        )
    }

    /// Allocates or reuses a stack-hosted lookup slot for a wide object (`> 16` keys).
    /// Uses a 32-slot ring rather than depth indexing so simultaneously live sibling
    /// wide containers never evict each other's hash tables.
    @inline(never)
    mutating func acquireWideLookupSlot(forObject objectIndex: Int) -> UnsafeMutablePointer<KeyedLookupSlot> {
        // Fast reuse when reopening the exact same wide object container.
        let prevIdx = (nextInlineSlot &- 1) & (Self.inlineSlotCount &- 1)
        if (inlineSlotsInitialized & (UInt32(1) &<< prevIdx)) != 0
            && inlineSlots[prevIdx].objectIndex == objectIndex {
            return inlineSlots.advanced(by: prevIdx)
        }
        let idx = nextInlineSlot
        nextInlineSlot = (idx &+ 1) & (Self.inlineSlotCount &- 1)
        let bit = UInt32(1) &<< idx
        let ptr = inlineSlots.advanced(by: idx)
        if (inlineSlotsInitialized & bit) == 0 {
            ptr.initialize(to: KeyedLookupSlot())
            inlineSlotsInitialized |= bit
        }
        ptr.pointee.objectIndex = objectIndex
        ptr.pointee.hint = objectIndex &+ 1
        ptr.pointee.linearSteps = 0
        ptr.pointee.tableBuilt = false
        ptr.pointee.hasDuplicates = false
        return ptr
    }

    /// Cold-path persistent slot lookup for a wide object evicted from the 32-slot
    /// inline ring (when > 32 wide containers are held open simultaneously).
    /// Keyed by `objectIndex` in an open-addressed table so interleaved reads stay O(1).
    @inline(never)
    mutating func acquireEvictedSlot(forObject objectIndex: Int) -> UnsafeMutablePointer<KeyedLookupSlot> {
        if overflowSlots == nil {
            let cap = 64
            let ptr = UnsafeMutablePointer<KeyedLookupSlot>.allocate(capacity: cap)
            ptr.initialize(repeating: KeyedLookupSlot(), count: cap)
            overflowSlots = ptr
            overflowSlotsCapacity = cap
            overflowSlotsCount = 0
        } else if (overflowSlotsCount &+ 1) &* 2 > overflowSlotsCapacity {
            rehashOverflowSlots()
        }
        let slots = overflowSlots!
        let mask = overflowSlotsCapacity &- 1
        var b = Int(truncatingIfNeeded: UInt64(bitPattern: Int64(objectIndex)) &* 0x9E37_79B9_7F4A_7C15) & mask
        while true {
            let existing = slots[b].objectIndex
            if existing == objectIndex {
                return slots.advanced(by: b)
            }
            if existing < 0 {
                slots[b].objectIndex = objectIndex
                slots[b].hint = objectIndex &+ 1
                slots[b].linearSteps = 0
                slots[b].tableBuilt = false
                slots[b].hasDuplicates = false
                overflowSlotsCount &+= 1
                return slots.advanced(by: b)
            }
            b = (b &+ 1) & mask
        }
    }

    @inline(never)
    private mutating func rehashOverflowSlots() {
        let oldCap = overflowSlotsCapacity
        let newCap = oldCap &* 2
        let newSlots = UnsafeMutablePointer<KeyedLookupSlot>.allocate(capacity: newCap)
        newSlots.initialize(repeating: KeyedLookupSlot(), count: newCap)
        let oldSlots = overflowSlots!
        let newMask = newCap &- 1
        var i = 0
        while i < oldCap {
            let entry = oldSlots[i]
            if entry.objectIndex >= 0 {
                var b = Int(truncatingIfNeeded: UInt64(bitPattern: Int64(entry.objectIndex)) &* 0x9E37_79B9_7F4A_7C15) & newMask
                while newSlots[b].objectIndex >= 0 {
                    b = (b &+ 1) & newMask
                }
                newSlots[b] = entry
            }
            i &+= 1
        }
        oldSlots.deallocate()
        overflowSlots = newSlots
        overflowSlotsCapacity = newCap
    }

    @inline(never)
    mutating func buildKeyTable(
        into slotPtr: UnsafeMutablePointer<KeyedLookupSlot>,
        objectIndex: Int,
        endIndex: Int,
        memberCount: Int
    ) {
        let tableSize = TapeReader.computeKeyTableSize(memberCount: memberCount, minimum: 32)
        let (byteSize, ov) = tableSize.multipliedReportingOverflow(by: MemoryLayout<Int32>.stride)
        guard !ov else { fatalError("JSONTape key table size overflow") }

        let table: UnsafeMutablePointer<Int32>
        if let existing = slotPtr.pointee.keyTable, slotPtr.pointee.keyTableCap >= tableSize {
            table = existing
        } else {
            let raw: UnsafeMutableRawPointer?
            if let existing = slotPtr.pointee.keyTable {
                raw = realloc(existing, byteSize)
            } else {
                raw = malloc(byteSize)
            }
            guard let raw else { fatalError("JSONTape key table allocation failed") }
            table = raw.assumingMemoryBound(to: Int32.self)
            slotPtr.pointee.keyTable = table
            slotPtr.pointee.keyTableCap = tableSize
        }
        memset(table, 0xFF, byteSize)
        let mask = tableSize &- 1
        let hadDuplicates = TapeReader.populateKeyTable(
            base: base,
            entries: entries,
            objectIndex: objectIndex,
            endIndex: endIndex,
            buckets: table,
            mask: mask
        )
        slotPtr.pointee.keyTableMask = mask
        slotPtr.pointee.hasDuplicates = hadDuplicates
        slotPtr.pointee.tableBuilt = true
    }

    @inline(__always)
    func nextIndex(after index: Int) -> Int {
        TapeReader.nextIndex(entries: entries, after: index)
    }

    // MARK: - Scalar Decoders from Tape

    @inline(__always)
    func decodeBool(
        at index: Int,
        pathNode: Int32 = -1,
        leafStep: RawPathStep = .none
    ) throws -> Bool {
        let tag = entries[index].tag
        if tag == .boolTrue { return true }
        if tag == .boolFalse { return false }
        throw scalarError(Bool.self, at: index, pathNode: pathNode, leafStep: leafStep)
    }

    @inline(__always)
    mutating func decodeString(
        at index: Int,
        pathNode: Int32 = -1,
        leafStep: RawPathStep = .none
    ) throws -> String {
        let entry = entries[index]
        guard entry.tag == .string else {
            throw scalarError(String.self, at: index, pathNode: pathNode, leafStep: leafStep)
        }
        let start = Int(entry.a)
        let len = Int(entry.b)
        if entry.flags == 0 {
            if len == 0 { return "" }
            return String(
                decoding: UnsafeBufferPointer(start: base.advanced(by: start), count: len),
                as: UTF8.self
            )
        }
        return decodeEscapedString(start: start, length: len)
    }

    private mutating func scratchBuffer(minCapacity: Int) -> UnsafeMutablePointer<UInt8> {
        if minCapacity > dynamicScratchCap {
            let newCap = JSONByteScanner.grownCapacity(current: dynamicScratchCap, minCapacity: minCapacity, floor: 4096)
            let raw = dynamicScratch == nil ? malloc(newCap) : realloc(dynamicScratch, newCap)
            guard let raw else { fatalError("JSONTape scratch allocation failed") }
            dynamicScratch = raw.assumingMemoryBound(to: UInt8.self)
            dynamicScratchCap = newCap
        }
        return dynamicScratch!
    }

    mutating func decodeEscapedString(start: Int, length: Int) -> String {
        if length <= 256 {
            return withUnsafeTemporaryAllocation(of: UInt8.self, capacity: max(1, length)) { buf in
                decodeEscapedStringInto(dst: buf.baseAddress!, start: start, length: length)
            }
        }
        let dst = scratchBuffer(minCapacity: length)
        return decodeEscapedStringInto(dst: dst, start: start, length: length)
    }

    @inline(__always)
    private func decodeEscapedStringInto(
        dst: UnsafeMutablePointer<UInt8>,
        start: Int,
        length: Int
    ) -> String {
        let outLen = JSONByteScanner.unescapeValidatedJSONString(
            src: base.advanced(by: start),
            length: length,
            into: dst
        )
        return String(decoding: UnsafeBufferPointer(start: dst, count: outLen), as: UTF8.self)
    }

    mutating func withDecodedStringBytes<R>(
        at index: Int,
        _ body: (UnsafePointer<UInt8>, Int) throws -> R
    ) throws -> R {
        let entry = entries[index]
        let start = Int(entry.a)
        let len = Int(entry.b)
        if entry.flags == 0 {
            return try body(base.advanced(by: start), len)
        }
        if len <= 256 {
            return try withUnsafeTemporaryAllocation(of: UInt8.self, capacity: max(1, len)) { buf in
                let dst = buf.baseAddress!
                let outLen = JSONByteScanner.unescapeValidatedJSONString(
                    src: base.advanced(by: start),
                    length: len,
                    into: dst
                )
                return try body(dst, outLen)
            }
        }
        let dst = scratchBuffer(minCapacity: len)
        let outLen = JSONByteScanner.unescapeValidatedJSONString(
            src: base.advanced(by: start),
            length: len,
            into: dst
        )
        return try body(dst, outLen)
    }

    @inline(__always)
    func keyEquals(
        at keyIndex: Int,
        utf8Base: UnsafePointer<UInt8>?,
        length: Int,
        length32: Int32,
        aux: UInt16
    ) -> Bool {
        TapeReader.stringEquals(
            base: base,
            entry: entries[keyIndex],
            utf8Base: utf8Base,
            length: length,
            length32: length32,
            aux: aux
        )
    }

    @inline(__always)
    func decodeInt64(
        at index: Int,
        expectedType: Any.Type = Int64.self,
        pathNode: Int32 = -1,
        leafStep: RawPathStep = .none
    ) throws -> Int64 {
        let entry = entries[index]
        guard entry.tag == .number else {
            throw scalarError(expectedType, at: index, pathNode: pathNode, leafStep: leafStep)
        }
        guard let value = TapeReader.parseInt64(base: base, entry: entry) else {
            throw numberDataCorrupted(expectedType, at: index, pathNode: pathNode, leafStep: leafStep)
        }
        return value
    }

    @inline(__always)
    func decodeSigned<T: FixedWidthInteger & SignedInteger>(
        _ type: T.Type,
        at index: Int,
        pathNode: Int32 = -1,
        leafStep: RawPathStep = .none
    ) throws -> T {
        let v = try decodeInt64(at: index, expectedType: type, pathNode: pathNode, leafStep: leafStep)
        guard let exact = T(exactly: v) else {
            throw numberDataCorrupted(type, at: index, pathNode: pathNode, leafStep: leafStep)
        }
        return exact
    }

    @inline(__always)
    func decodeUnsigned<T: FixedWidthInteger & UnsignedInteger>(
        _ type: T.Type,
        at index: Int,
        pathNode: Int32 = -1,
        leafStep: RawPathStep = .none
    ) throws -> T {
        let v = try decodeUInt64(at: index, expectedType: type, pathNode: pathNode, leafStep: leafStep)
        guard let exact = T(exactly: v) else {
            throw numberDataCorrupted(type, at: index, pathNode: pathNode, leafStep: leafStep)
        }
        return exact
    }

    @inline(__always)
    func decodeUInt64(
        at index: Int,
        expectedType: Any.Type = UInt64.self,
        pathNode: Int32 = -1,
        leafStep: RawPathStep = .none
    ) throws -> UInt64 {
        let entry = entries[index]
        guard entry.tag == .number else {
            throw scalarError(expectedType, at: index, pathNode: pathNode, leafStep: leafStep)
        }
        guard let value = TapeReader.parseUInt64(base: base, entry: entry) else {
            throw numberDataCorrupted(expectedType, at: index, pathNode: pathNode, leafStep: leafStep)
        }
        return value
    }

    @available(macOS 15.0, iOS 18.0, watchOS 11.0, tvOS 18.0, visionOS 2.0, *)
    @inline(never)
    func decodeInt128(
        at index: Int,
        pathNode: Int32 = -1,
        leafStep: RawPathStep = .none
    ) throws -> Int128 {
        let entry = entries[index]
        guard entry.tag == .number else {
            throw scalarError(Int128.self, at: index, pathNode: pathNode, leafStep: leafStep)
        }
        guard let value = TapeReader.parseInt128(base: base, entry: entry) else {
            throw numberDataCorrupted(Int128.self, at: index, pathNode: pathNode, leafStep: leafStep)
        }
        return value
    }

    @available(macOS 15.0, iOS 18.0, watchOS 11.0, tvOS 18.0, visionOS 2.0, *)
    @inline(never)
    func decodeUInt128(
        at index: Int,
        pathNode: Int32 = -1,
        leafStep: RawPathStep = .none
    ) throws -> UInt128 {
        let entry = entries[index]
        guard entry.tag == .number else {
            throw scalarError(UInt128.self, at: index, pathNode: pathNode, leafStep: leafStep)
        }
        guard let value = TapeReader.parseUInt128(base: base, entry: entry) else {
            throw numberDataCorrupted(UInt128.self, at: index, pathNode: pathNode, leafStep: leafStep)
        }
        return value
    }

    @inline(never)
    func decodeNonNumberDouble(
        at index: Int,
        pathNode: Int32,
        leafStep: RawPathStep
    ) throws -> Double {
        if entries[index].tag == .string, hasNonConformingFloat,
           let rare, case .convertFromString(let posInf, let negInf, let nan) = rare.nonConformingFloatStrategy {
            let str = decodeStringNonMutating(at: index)
            if str == posInf { return .infinity }
            if str == negInf { return -.infinity }
            if str == nan { return .nan }
        }
        throw scalarError(Double.self, at: index, pathNode: pathNode, leafStep: leafStep)
    }

    @inline(never)
    func decodeNonNumberFloat(
        at index: Int,
        pathNode: Int32,
        leafStep: RawPathStep
    ) throws -> Float {
        if entries[index].tag == .string, hasNonConformingFloat,
           let rare, case .convertFromString(let posInf, let negInf, let nan) = rare.nonConformingFloatStrategy {
            let str = decodeStringNonMutating(at: index)
            if str == posInf { return .infinity }
            if str == negInf { return -.infinity }
            if str == nan { return .nan }
        }
        throw scalarError(Float.self, at: index, pathNode: pathNode, leafStep: leafStep)
    }

    @inline(__always)
    func decodeFloat(
        at index: Int,
        pathNode: Int32 = -1,
        leafStep: RawPathStep = .none
    ) throws -> Float {
        let entry = entries[index]
        guard entry.tag == .number else {
            return try decodeNonNumberFloat(at: index, pathNode: pathNode, leafStep: leafStep)
        }
        guard let value = TapeReader.parseFloat(base: base, entry: entry) else {
            throw numberDataCorrupted(Float.self, at: index, pathNode: pathNode, leafStep: leafStep)
        }
        return value
    }

    @inline(__always)
    func decodeDouble(
        at index: Int,
        pathNode: Int32 = -1,
        leafStep: RawPathStep = .none
    ) throws -> Double {
        let entry = entries[index]
        guard entry.tag == .number else {
            return try decodeNonNumberDouble(at: index, pathNode: pathNode, leafStep: leafStep)
        }
        guard let value = TapeReader.parseDouble(base: base, entry: entry) else {
            throw numberDataCorrupted(Double.self, at: index, pathNode: pathNode, leafStep: leafStep)
        }
        return value
    }

    mutating func decodeJSONValue(at index: Int, pathNode: Int32 = -1) throws -> JSONValue {
        let entry = entries[index]
        switch entry.tag {
        case .null:
            return .null
        case .boolFalse:
            return .bool(false)
        case .boolTrue:
            return .bool(true)
        case .number:
            let num = try decodeDouble(at: index, pathNode: pathNode)
            guard num.isFinite else {
                throw numberDataCorrupted(Double.self, at: index, pathNode: pathNode, leafStep: .none)
            }
            return .number(num)
        case .string:
            return .string(try decodeString(at: index, pathNode: pathNode))
        case .array:
            let count = Int(entry.a)
            let endIndex = Int(entry.b)
            var result: [JSONValue] = []
            result.reserveCapacity(count)
            var cur = index &+ 1
            while cur < endIndex {
                result.append(try decodeJSONValue(at: cur, pathNode: pathNode))
                cur = nextIndex(after: cur)
            }
            return .array(result)
        case .object:
            let count = Int(entry.a)
            let endIndex = Int(entry.b)
            var dict: [String: JSONValue] = Dictionary(minimumCapacity: count)
            var cur = index &+ 1
            while cur < endIndex {
                let key = try decodeString(at: cur, pathNode: pathNode)
                let valIdx = cur &+ 1
                let val = try decodeJSONValue(at: valIdx, pathNode: pathNode)
                if let existing = dict.updateValue(val, forKey: key) {
                    dict[key] = existing
                }
                cur = nextIndex(after: valIdx)
            }
            return .object(dict)
        }
    }

    // MARK: - Single-Pass Raw-Buffer Tape Builder

    @inline(__always)
    static func build(
        bytes: UnsafePointer<UInt8>,
        byteCount: Int,
        initialEntries: UnsafeMutablePointer<TapeEntry>,
        initialCapacity: Int,
        ownsInitialEntries: Bool,
        inlineSlots: UnsafeMutablePointer<KeyedLookupSlot>,
        inlinePathNodes: UnsafeMutablePointer<PathNode>,
        rareOptions: UnsafeRawPointer?,
        convertedMaps: UnsafeMutablePointer<ConvertedKeyStorage>?,
        optionFlags: DecoderOptionFlags,
        fastDateTag: FastDateStrategyTag,
        fastDataTag: FastDataStrategyTag,
        maxDepth: Int
    ) throws -> JSONTape {
        var builder = TapeBuilder(
            bytes: bytes,
            count: byteCount,
            maxDepth: maxDepth,
            entries: initialEntries,
            entryCapacity: initialCapacity,
            ownsEntries: ownsInitialEntries
        )
        do {
            builder.skipWhitespace()
            guard builder.cursor < builder.count else {
                throw DirectJSONError.emptyInput
            }
            try builder.scanValue(depth: 0)
            builder.skipWhitespace()
            guard builder.cursor == builder.count else {
                throw DirectJSONError.trailingGarbage(offset: builder.cursor)
            }
        } catch {
            if builder.ownsEntries {
                free(builder.entries)
            }
            throw error
        }
        return JSONTape(
            base: bytes,
            byteCount: byteCount,
            entries: builder.entries,
            entryCount: builder.entryCount,
            ownsEntries: builder.ownsEntries,
            inlineSlots: inlineSlots,
            inlinePathNodes: inlinePathNodes,
            rareOptions: rareOptions,
            convertedMaps: convertedMaps,
            optionFlags: optionFlags,
            fastDateTag: fastDateTag,
            fastDataTag: fastDataTag,
            maxDepth: maxDepth
        )
    }
}

// MARK: - Decoder & Containers

private protocol _PopJSONStringDictionaryDecodableMarker {
    static func _decodePopStringDictionary(from decoder: PopTapeDecoder, at idx: Int) throws -> Self
}

extension Dictionary: _PopJSONStringDictionaryDecodableMarker where Key == String, Value: Decodable {
    fileprivate static func _decodePopStringDictionary(from decoder: PopTapeDecoder, at idx: Int) throws -> [String: Value] {
        let entry = decoder.tape.pointee.entries[idx]
        var result: [String: Value] = Dictionary(minimumCapacity: Int(entry.a))
        var cur = idx &+ 1
        let end = Int(entry.b)
        while cur < end {
            let rawKey = try decoder.tape.pointee.decodeString(at: cur, pathNode: decoder.pathNode)
            let valIdx = cur &+ 1
            if result.index(forKey: rawKey) == nil {
                let savedNodes = decoder.tape.pointee.pathNodeCount
                let childNode = decoder.tape.pointee.pushPathNode(
                    parent: decoder.pathNode,
                    step: .keyIndex(Int32(cur), intValue: nil)
                )
                defer { decoder.tape.pointee.pathNodeCount = savedNodes }
                let childDecoder = PopTapeDecoder(
                    tape: decoder.tape,
                    index: valIdx,
                    depth: decoder.depth &+ 1,
                    pathNode: childNode
                )
                let val = try childDecoder.unbox(Value.self, at: valIdx)
                result.updateValue(val, forKey: rawKey)
            }
            cur = decoder.tape.pointee.nextIndex(after: valIdx)
        }
        return result
    }
}

private struct PopTapeDecoder: Decoder {
    let tape: UnsafeMutablePointer<JSONTape>
    let index: Int
    let depth: Int
    let pathNode: Int32
    var codingPath: [any CodingKey] { tape.pointee.materializeCodingPath(pathNode: pathNode) }
    var userInfo: [CodingUserInfoKey: Any] { tape.pointee.currentUserInfo }

    func container<Key: CodingKey>(keyedBy type: Key.Type) throws -> KeyedDecodingContainer<Key> {
        let entry = tape.pointee.entries[index]
        guard entry.tag == .object else {
            throw tape.pointee.scalarError([String: Any].self, at: index, pathNode: pathNode, leafStep: .none)
        }
        if tape.pointee.hasKeyStrategy {
            return convertedKeyedContainer(keyedBy: type, entry: entry)
        }
        let memberCount = Int(entry.a)
        let lookupSlot: UnsafeMutablePointer<KeyedLookupSlot>?
        if memberCount > JSONTape.smallObjectKeyThreshold {
            lookupSlot = tape.pointee.acquireWideLookupSlot(forObject: index)
        } else {
            lookupSlot = nil
        }
        return KeyedDecodingContainer(PopTapeKeyedDecodingContainer<Key>(
            tape: tape,
            objectIndex: index,
            endIndex: Int(entry.b),
            memberCount: memberCount,
            bloom: entry.aux,
            depth: depth,
            pathNode: pathNode,
            lookupSlot: lookupSlot
        ))
    }

    @inline(never)
    private func convertedKeyedContainer<Key: CodingKey>(
        keyedBy type: Key.Type,
        entry: TapeEntry
    ) -> KeyedDecodingContainer<Key> {
        let mapIndex = tape.pointee.buildConvertedKeyMap(
            objectIndex: index,
            endIndex: Int(entry.b),
            memberCount: Int(entry.a),
            pathNode: pathNode
        )
        return KeyedDecodingContainer(PopTapeConvertedKeyedDecodingContainer<Key>(
            tape: tape,
            convertedMapIndex: mapIndex,
            depth: depth,
            pathNode: pathNode
        ))
    }

    func unkeyedContainer() throws -> any UnkeyedDecodingContainer {
        let entry = tape.pointee.entries[index]
        guard entry.tag == .array else {
            throw tape.pointee.scalarError([Any].self, at: index, pathNode: pathNode, leafStep: .none)
        }
        return PopTapeUnkeyedDecodingContainer(
            tape: tape,
            arrayIndex: index,
            count: Int(entry.a),
            endIndex: Int(entry.b),
            depth: depth,
            pathNode: pathNode
        )
    }

    func singleValueContainer() throws -> any SingleValueDecodingContainer {
        PopTapeSingleValueDecodingContainer(
            tape: tape,
            index: index,
            depth: depth,
            pathNode: pathNode
        )
    }

    @inline(__always)
    private func decoderAt(_ idx: Int) -> PopTapeDecoder {
        if idx == index { return self }
        return PopTapeDecoder(tape: tape, index: idx, depth: depth, pathNode: pathNode)
    }

    @inline(__always)
    func unbox<T: Decodable>(_ type: T.Type, at idx: Int) throws -> T {
        if !tape.pointee.optionFlags.isEmpty {
            return try unboxWithRareOptions(type, at: idx)
        }
        return try unboxDefault(type, at: idx)
    }

    @inline(never)
    private func unboxWithRareOptions<T: Decodable>(_ type: T.Type, at idx: Int) throws -> T {
        if tape.pointee.hasCustomDate && type == Date.self {
            return try decodeCustomDate(at: idx) as! T
        }
        if tape.pointee.hasCustomData && type == Data.self {
            return try decodeCustomData(at: idx) as! T
        }
        let tag = tape.pointee.entries[idx].tag
        if tag == .object && tape.pointee.hasKeyStrategy && type != [String: JSONValue].self {
            if let dictType = type as? any _PopJSONStringDictionaryDecodableMarker.Type {
                return try dictType._decodePopStringDictionary(from: self, at: idx) as! T
            }
        }
        if tag == .string && tape.pointee.hasNonConformingFloat {
            if type == Double.self {
                return try tape.pointee.decodeDouble(at: idx, pathNode: pathNode) as! T
            }
            if type == Float.self {
                return try tape.pointee.decodeFloat(at: idx, pathNode: pathNode) as! T
            }
            if type == Date.self && tape.pointee.fastDateTag != .iso8601 {
                return try decodeNumericDate(at: idx) as! T
            }
        }
        return try unboxDefault(type, at: idx)
    }

    @inline(__always)
    private func unboxDefault<T: Decodable>(_ type: T.Type, at idx: Int) throws -> T {
        let tag = tape.pointee.entries[idx].tag
        switch tag {
        case .object:
            if type == JSONValue.self {
                return try tape.pointee.decodeJSONValue(at: idx, pathNode: pathNode) as! T
            }
            if type == [String: JSONValue].self {
                return try decodeJSONValueDictionary(at: idx) as! T
            }
            if type == URL.self || type == Decimal.self {
                try throwSpecialTypeMismatch(type, found: "object")
            }
        case .array:
            if type == JSONValue.self {
                return try tape.pointee.decodeJSONValue(at: idx, pathNode: pathNode) as! T
            }
            if type == [JSONValue].self {
                return try decodeJSONValueArray(at: idx) as! T
            }
            if type == [Double].self {
                return try decodeDoubleArray(at: idx) as! T
            }
            if type == [[Double]].self {
                return try decodeDoubleMatrix(at: idx) as! T
            }
            if type == [String].self {
                return try decodeStringArray(at: idx) as! T
            }
            if type == [Int].self {
                return try decodeIntArray(at: idx) as! T
            }
            if type == Data.self && tape.pointee.fastDataTag == .base64 {
                try throwSpecialTypeMismatch(Data.self, found: "array")
            }
        case .string:
            if type == String.self {
                return try tape.pointee.decodeString(at: idx, pathNode: pathNode) as! T
            }
            if type == JSONValue.self {
                return JSONValue.string(try tape.pointee.decodeString(at: idx, pathNode: pathNode)) as! T
            }
            if type == URL.self {
                return try decodeURL(at: idx) as! T
            }
            if type == Data.self && tape.pointee.fastDataTag == .base64 {
                return try decodeBase64Data(at: idx) as! T
            }
            if type == Date.self && tape.pointee.fastDateTag == .iso8601 {
                return try decodeISO8601Date(at: idx) as! T
            }
        case .number:
            if type == Double.self {
                return try tape.pointee.decodeDouble(at: idx, pathNode: pathNode) as! T
            }
            if type == Int.self {
                return try tape.pointee.decodeSigned(Int.self, at: idx, pathNode: pathNode) as! T
            }
            if type == Int64.self {
                return try tape.pointee.decodeInt64(at: idx, pathNode: pathNode) as! T
            }
            if type == Float.self {
                return try tape.pointee.decodeFloat(at: idx, pathNode: pathNode) as! T
            }
            if #available(macOS 15.0, iOS 18.0, watchOS 11.0, tvOS 18.0, visionOS 2.0, *) {
                if type == Int128.self {
                    return try tape.pointee.decodeInt128(at: idx, pathNode: pathNode) as! T
                }
                if type == UInt128.self {
                    return try tape.pointee.decodeUInt128(at: idx, pathNode: pathNode) as! T
                }
            }
            if type == JSONValue.self {
                let num = try tape.pointee.decodeDouble(at: idx, pathNode: pathNode)
                guard num.isFinite else {
                    throw tape.pointee.numberDataCorrupted(Double.self, at: idx, pathNode: pathNode, leafStep: .none)
                }
                return JSONValue.number(num) as! T
            }
            if type == Date.self {
                return try decodeNumericDate(at: idx) as! T
            }
            if type == Decimal.self {
                return try decodeDecimal(at: idx) as! T
            }
        case .boolTrue:
            if type == Bool.self { return true as! T }
            if type == JSONValue.self { return JSONValue.bool(true) as! T }
        case .boolFalse:
            if type == Bool.self { return false as! T }
            if type == JSONValue.self { return JSONValue.bool(false) as! T }
        case .null:
            if type == JSONValue.self { return JSONValue.null as! T }
            if type == URL.self || type == Data.self || type == Date.self || type == Decimal.self {
                throw tape.pointee.scalarError(type, at: idx, pathNode: pathNode, leafStep: .none)
            }
        }

        if idx == index {
            return try T(from: self)
        }
        return try T(from: PopTapeDecoder(tape: tape, index: idx, depth: depth, pathNode: pathNode))
    }

    @inline(never)
    private func decodeCustomDate(at idx: Int) throws -> Date {
        if let fn = tape.pointee.rare?.customDate {
            return try fn(decoderAt(idx))
        }
        return try decodeNumericDate(at: idx)
    }

    @inline(never)
    private func decodeCustomData(at idx: Int) throws -> Data {
        if let fn = tape.pointee.rare?.customData {
            return try fn(decoderAt(idx))
        }
        return try decodeBase64Data(at: idx)
    }

    @inline(never)
    private func throwSpecialTypeMismatch(_ type: Any.Type, found: StaticString) throws -> Never {
        throw DecodingError.typeMismatch(
            type,
            .init(codingPath: codingPath, debugDescription: "Expected scalar value for \(type), found \(found)")
        )
    }

    @inline(never)
    private func decodeURL(at idx: Int) throws -> URL {
        let str = try tape.pointee.decodeString(at: idx, pathNode: pathNode)
        guard let url = URL(string: str) else {
            throw DecodingError.dataCorrupted(.init(codingPath: codingPath, debugDescription: "Invalid URL"))
        }
        return url
    }

    @inline(never)
    private func decodeBase64Data(at idx: Int) throws -> Data {
        let decoded: Data? = try tape.pointee.withDecodedStringBytes(at: idx) { ptr, count in
            PopJSONBase64.decodeUTF8(ptr, count: count)
        }
        guard let data = decoded else {
            throw DecodingError.dataCorrupted(.init(codingPath: codingPath, debugDescription: "Invalid base64"))
        }
        return data
    }

    @inline(never)
    private func decodeISO8601Date(at idx: Int) throws -> Date {
        let fastResult: PopJSONISO8601.FastParseResult = try tape.pointee.withDecodedStringBytes(at: idx) { ptr, count in
            PopJSONISO8601.parseUTF8(ptr, count: count)
        }
        switch fastResult {
        case .date(let date):
            return date
        case .invalid:
            throw DecodingError.dataCorrupted(.init(codingPath: codingPath, debugDescription: "Invalid ISO8601 date"))
        case .needsFallback:
            let str = try tape.pointee.decodeString(at: idx, pathNode: pathNode)
            if let date = try? Date.ISO8601FormatStyle().parse(str) {
                return date
            }
            if let date = try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(str) {
                return date
            }
            throw DecodingError.dataCorrupted(.init(codingPath: codingPath, debugDescription: "Invalid ISO8601 date"))
        }
    }

    @inline(never)
    private func decodeNumericDate(at idx: Int) throws -> Date {
        switch tape.pointee.fastDateTag {
        case .deferredToDate:
            return Date(timeIntervalSinceReferenceDate: try tape.pointee.decodeDouble(at: idx, pathNode: pathNode))
        case .secondsSince1970:
            return Date(timeIntervalSince1970: try tape.pointee.decodeDouble(at: idx, pathNode: pathNode))
        case .millisecondsSince1970:
            return Date(timeIntervalSince1970: try tape.pointee.decodeDouble(at: idx, pathNode: pathNode) / 1000.0)
        case .iso8601:
            throw DecodingError.typeMismatch(
                Date.self,
                .init(codingPath: codingPath, debugDescription: "Expected ISO8601 Date string")
            )
        case .custom:
            return try decodeCustomDate(at: idx)
        }
    }

    @inline(never)
    private func decodeDecimal(at idx: Int) throws -> Decimal {
        let entry = tape.pointee.entries[idx]
        guard let dec = TapeReader.parseDecimal(base: tape.pointee.base, entry: entry) else {
            let str = String(
                decoding: UnsafeBufferPointer(start: tape.pointee.base.advanced(by: Int(entry.a)), count: Int(entry.b)),
                as: UTF8.self
            )
            throw DecodingError.dataCorrupted(
                .init(codingPath: codingPath, debugDescription: "Invalid Decimal number <\(str)>")
            )
        }
        return dec
    }

    private func decodeDoubleArray(at idx: Int) throws -> [Double] {
        let entry = tape.pointee.entries[idx]
        var out: [Double] = []
        out.reserveCapacity(Int(entry.a))
        var cur = idx &+ 1
        let end = Int(entry.b)
        var elemIdx = 0
        while cur < end {
            out.append(try tape.pointee.decodeDouble(at: cur, pathNode: pathNode, leafStep: .arrayIndex(elemIdx)))
            cur = tape.pointee.nextIndex(after: cur)
            elemIdx &+= 1
        }
        return out
    }

    private func decodeDoubleMatrix(at idx: Int) throws -> [[Double]] {
        let entry = tape.pointee.entries[idx]
        var out: [[Double]] = []
        out.reserveCapacity(Int(entry.a))
        var cur = idx &+ 1
        let end = Int(entry.b)
        var elemIdx = 0
        while cur < end {
            guard tape.pointee.entries[cur].tag == .array else {
                throw tape.pointee.scalarError([Double].self, at: cur, pathNode: pathNode, leafStep: .arrayIndex(elemIdx))
            }
            let savedNodes = tape.pointee.pathNodeCount
            let rowNode = tape.pointee.pushPathNode(parent: pathNode, step: .arrayIndex(elemIdx))
            defer { tape.pointee.pathNodeCount = savedNodes }
            let rowDecoder = PopTapeDecoder(
                tape: tape,
                index: cur,
                depth: depth &+ 1,
                pathNode: rowNode
            )
            out.append(try rowDecoder.decodeDoubleArray(at: cur))
            cur = tape.pointee.nextIndex(after: cur)
            elemIdx &+= 1
        }
        return out
    }

    private func decodeStringArray(at idx: Int) throws -> [String] {
        let entry = tape.pointee.entries[idx]
        var out: [String] = []
        out.reserveCapacity(Int(entry.a))
        var cur = idx &+ 1
        let end = Int(entry.b)
        var elemIdx = 0
        while cur < end {
            out.append(try tape.pointee.decodeString(at: cur, pathNode: pathNode, leafStep: .arrayIndex(elemIdx)))
            cur = tape.pointee.nextIndex(after: cur)
            elemIdx &+= 1
        }
        return out
    }

    private func decodeIntArray(at idx: Int) throws -> [Int] {
        let entry = tape.pointee.entries[idx]
        var out: [Int] = []
        out.reserveCapacity(Int(entry.a))
        var cur = idx &+ 1
        let end = Int(entry.b)
        var elemIdx = 0
        while cur < end {
            out.append(try tape.pointee.decodeSigned(Int.self, at: cur, pathNode: pathNode, leafStep: .arrayIndex(elemIdx)))
            cur = tape.pointee.nextIndex(after: cur)
            elemIdx &+= 1
        }
        return out
    }

    private func decodeJSONValueArray(at idx: Int) throws -> [JSONValue] {
        let entry = tape.pointee.entries[idx]
        var out: [JSONValue] = []
        out.reserveCapacity(Int(entry.a))
        var cur = idx &+ 1
        let end = Int(entry.b)
        while cur < end {
            out.append(try tape.pointee.decodeJSONValue(at: cur, pathNode: pathNode))
            cur = tape.pointee.nextIndex(after: cur)
        }
        return out
    }

    private func decodeJSONValueDictionary(at idx: Int) throws -> [String: JSONValue] {
        let entry = tape.pointee.entries[idx]
        var out: [String: JSONValue] = Dictionary(minimumCapacity: Int(entry.a))
        var cur = idx &+ 1
        let end = Int(entry.b)
        while cur < end {
            let k = try tape.pointee.decodeString(at: cur, pathNode: pathNode)
            let vIdx = cur &+ 1
            let val = try tape.pointee.decodeJSONValue(at: vIdx, pathNode: pathNode)
            if let existing = out.updateValue(val, forKey: k) {
                out[k] = existing
            }
            cur = tape.pointee.nextIndex(after: vIdx)
        }
        return out
    }
}

private struct PopTapeKeyedDecodingContainer<Key: CodingKey>: KeyedDecodingContainerProtocol {
    let tape: UnsafeMutablePointer<JSONTape>
    let objectIndex: Int
    let endIndex: Int
    let memberCount: Int
    let bloom: UInt16
    let depth: Int
    let pathNode: Int32
    let lookupSlot: UnsafeMutablePointer<KeyedLookupSlot>?
    var codingPath: [any CodingKey] { tape.pointee.materializeCodingPath(pathNode: pathNode) }

    var allKeys: [Key] {
        var keys: [Key] = []
        keys.reserveCapacity(memberCount)
        let needDedup: Bool
        if let rawSlot = lookupSlot {
            let slot = rawSlot.pointee.objectIndex == objectIndex
                ? rawSlot
                : tape.pointee.acquireEvictedSlot(forObject: objectIndex)
            if !slot.pointee.tableBuilt {
                tape.pointee.buildKeyTable(
                    into: slot,
                    objectIndex: objectIndex,
                    endIndex: endIndex,
                    memberCount: memberCount
                )
            }
            needDedup = slot.pointee.hasDuplicates
        } else {
            needDedup = true
        }
        var cur = objectIndex &+ 1
        while cur < endIndex {
            if let name = try? tape.pointee.decodeString(at: cur), let k = Key(stringValue: name) {
                if !needDedup || findValueIndex(forKey: name) == (cur &+ 1) {
                    keys.append(k)
                }
            }
            cur = tape.pointee.nextIndex(after: cur &+ 1)
        }
        return keys
    }

    @inline(never)
    private func findValueIndexWide(
        slot rawSlot: UnsafeMutablePointer<KeyedLookupSlot>,
        utf8Base: UnsafePointer<UInt8>?,
        length len: Int,
        length32 len32: Int32,
        aux: UInt16
    ) -> Int? {
        let firstKeyIdx = objectIndex &+ 1
        let slot = rawSlot.pointee.objectIndex == objectIndex
            ? rawSlot
            : tape.pointee.acquireEvictedSlot(forObject: objectIndex)

        if !slot.pointee.tableBuilt {
            var steps = slot.pointee.linearSteps
            var cur = firstKeyIdx
            while cur < endIndex && steps < JSONTape.lazyHashStepBudget {
                let valIdx = cur &+ 1
                steps &+= 1
                if tape.pointee.keyEquals(at: cur, utf8Base: utf8Base, length: len, length32: len32, aux: aux) {
                    slot.pointee.linearSteps = steps
                    return valIdx
                }
                cur = tape.pointee.nextIndex(after: valIdx)
            }
            if cur >= endIndex {
                slot.pointee.linearSteps = steps
                return nil
            }
            tape.pointee.buildKeyTable(
                into: slot,
                objectIndex: objectIndex,
                endIndex: endIndex,
                memberCount: memberCount
            )
        }

        if !slot.pointee.hasDuplicates {
            let saved = slot.pointee.hint
            if saved >= firstKeyIdx && saved < endIndex
                && tape.pointee.keyEquals(at: saved, utf8Base: utf8Base, length: len, length32: len32, aux: aux) {
                let valIdx = saved &+ 1
                let next = tape.pointee.nextIndex(after: valIdx)
                slot.pointee.hint = next < endIndex ? next : firstKeyIdx
                return valIdx
            }
        }

        guard let keyIdx = TapeReader.probeKeyTable(
            base: tape.pointee.base,
            entries: tape.pointee.entries,
            buckets: slot.pointee.keyTable!,
            mask: slot.pointee.keyTableMask,
            utf8Base: utf8Base,
            length: len,
            length32: len32,
            aux: aux
        ) else {
            return nil
        }
        let valIdx = keyIdx &+ 1
        if !slot.pointee.hasDuplicates {
            let next = tape.pointee.nextIndex(after: valIdx)
            slot.pointee.hint = next < endIndex ? next : firstKeyIdx
        }
        return valIdx
    }

    @inline(__always)
    private func findValueIndex(forKey key: String) -> Int? {
        let firstKeyIdx = objectIndex &+ 1
        guard firstKeyIdx < endIndex else { return nil }
        var keyCopy = key
        return keyCopy.withUTF8 { utf8 in
            let len = utf8.count
            let utf8Base = utf8.baseAddress
            let meta = TapeReader.keyMeta(utf8Base: utf8Base, length: len)
            // 16-bit per-object bloom filter rejects missing optional keys in O(1).
            if (bloom & keyBloomBit(length: len, first: meta.first, last: meta.last)) == 0 {
                return nil
            }
            let len32 = Int32(len)
            let aux = meta.aux

            if let slot = lookupSlot {
                return findValueIndexWide(slot: slot, utf8Base: utf8Base, length: len, length32: len32, aux: aux)
            }

            // Small objects (<= 16 keys): tight linear scan from firstKeyIdx guarantees
            // deterministic first-occurrence matching with zero hint/hash overhead.
            var cur = firstKeyIdx
            while cur < endIndex {
                let valIdx = cur &+ 1
                if tape.pointee.keyEquals(at: cur, utf8Base: utf8Base, length: len, length32: len32, aux: aux) {
                    return valIdx
                }
                cur = tape.pointee.nextIndex(after: valIdx)
            }
            return nil
        }
    }

    @inline(__always)
    private func requireValueIndex(forKey key: Key) throws -> Int {
        guard let valIdx = findValueIndex(forKey: key.stringValue) else {
            throw DecodingError.keyNotFound(
                key,
                .init(codingPath: codingPath, debugDescription: "No value associated with key \(key.stringValue)")
            )
        }
        return valIdx
    }

    func contains(_ key: Key) -> Bool {
        findValueIndex(forKey: key.stringValue) != nil
    }

    func decodeNil(forKey key: Key) throws -> Bool {
        let idx = try requireValueIndex(forKey: key)
        return tape.pointee.entries[idx].tag == .null
    }

    func decode(_ type: Bool.Type, forKey key: Key) throws -> Bool {
        let idx = try requireValueIndex(forKey: key)
        return try tape.pointee.decodeBool(at: idx, pathNode: pathNode, leafStep: .keyIndex(Int32(idx &- 1), intValue: key.intValue))
    }

    func decode(_ type: String.Type, forKey key: Key) throws -> String {
        let idx = try requireValueIndex(forKey: key)
        return try tape.pointee.decodeString(at: idx, pathNode: pathNode, leafStep: .keyIndex(Int32(idx &- 1), intValue: key.intValue))
    }

    func decode(_ type: Double.Type, forKey key: Key) throws -> Double {
        let idx = try requireValueIndex(forKey: key)
        return try tape.pointee.decodeDouble(at: idx, pathNode: pathNode, leafStep: .keyIndex(Int32(idx &- 1), intValue: key.intValue))
    }

    func decode(_ type: Float.Type, forKey key: Key) throws -> Float {
        let idx = try requireValueIndex(forKey: key)
        return try tape.pointee.decodeFloat(at: idx, pathNode: pathNode, leafStep: .keyIndex(Int32(idx &- 1), intValue: key.intValue))
    }

    func decode(_ type: Int.Type, forKey key: Key) throws -> Int { let idx = try requireValueIndex(forKey: key); return try tape.pointee.decodeSigned(Int.self, at: idx, pathNode: pathNode, leafStep: .keyIndex(Int32(idx &- 1), intValue: key.intValue)) }
    func decode(_ type: Int8.Type, forKey key: Key) throws -> Int8 { let idx = try requireValueIndex(forKey: key); return try tape.pointee.decodeSigned(Int8.self, at: idx, pathNode: pathNode, leafStep: .keyIndex(Int32(idx &- 1), intValue: key.intValue)) }
    func decode(_ type: Int16.Type, forKey key: Key) throws -> Int16 { let idx = try requireValueIndex(forKey: key); return try tape.pointee.decodeSigned(Int16.self, at: idx, pathNode: pathNode, leafStep: .keyIndex(Int32(idx &- 1), intValue: key.intValue)) }
    func decode(_ type: Int32.Type, forKey key: Key) throws -> Int32 { let idx = try requireValueIndex(forKey: key); return try tape.pointee.decodeSigned(Int32.self, at: idx, pathNode: pathNode, leafStep: .keyIndex(Int32(idx &- 1), intValue: key.intValue)) }
    func decode(_ type: Int64.Type, forKey key: Key) throws -> Int64 { let idx = try requireValueIndex(forKey: key); return try tape.pointee.decodeInt64(at: idx, pathNode: pathNode, leafStep: .keyIndex(Int32(idx &- 1), intValue: key.intValue)) }
    func decode(_ type: UInt.Type, forKey key: Key) throws -> UInt { let idx = try requireValueIndex(forKey: key); return try tape.pointee.decodeUnsigned(UInt.self, at: idx, pathNode: pathNode, leafStep: .keyIndex(Int32(idx &- 1), intValue: key.intValue)) }
    func decode(_ type: UInt8.Type, forKey key: Key) throws -> UInt8 { let idx = try requireValueIndex(forKey: key); return try tape.pointee.decodeUnsigned(UInt8.self, at: idx, pathNode: pathNode, leafStep: .keyIndex(Int32(idx &- 1), intValue: key.intValue)) }
    func decode(_ type: UInt16.Type, forKey key: Key) throws -> UInt16 { let idx = try requireValueIndex(forKey: key); return try tape.pointee.decodeUnsigned(UInt16.self, at: idx, pathNode: pathNode, leafStep: .keyIndex(Int32(idx &- 1), intValue: key.intValue)) }
    func decode(_ type: UInt32.Type, forKey key: Key) throws -> UInt32 { let idx = try requireValueIndex(forKey: key); return try tape.pointee.decodeUnsigned(UInt32.self, at: idx, pathNode: pathNode, leafStep: .keyIndex(Int32(idx &- 1), intValue: key.intValue)) }
    func decode(_ type: UInt64.Type, forKey key: Key) throws -> UInt64 { let idx = try requireValueIndex(forKey: key); return try tape.pointee.decodeUInt64(at: idx, pathNode: pathNode, leafStep: .keyIndex(Int32(idx &- 1), intValue: key.intValue)) }
    @available(macOS 15.0, iOS 18.0, watchOS 11.0, tvOS 18.0, visionOS 2.0, *)
    func decode(_ type: Int128.Type, forKey key: Key) throws -> Int128 { let idx = try requireValueIndex(forKey: key); return try tape.pointee.decodeInt128(at: idx, pathNode: pathNode, leafStep: .keyIndex(Int32(idx &- 1), intValue: key.intValue)) }
    @available(macOS 15.0, iOS 18.0, watchOS 11.0, tvOS 18.0, visionOS 2.0, *)
    func decode(_ type: UInt128.Type, forKey key: Key) throws -> UInt128 { let idx = try requireValueIndex(forKey: key); return try tape.pointee.decodeUInt128(at: idx, pathNode: pathNode, leafStep: .keyIndex(Int32(idx &- 1), intValue: key.intValue)) }

    func decode<T: Decodable>(_ type: T.Type, forKey key: Key) throws -> T {
        let idx = try requireValueIndex(forKey: key)
        let savedNodes = tape.pointee.pathNodeCount
        let childNode = tape.pointee.pushPathNode(parent: pathNode, step: .keyIndex(Int32(idx &- 1), intValue: key.intValue))
        defer { tape.pointee.pathNodeCount = savedNodes }
        let decoder = PopTapeDecoder(
            tape: tape,
            index: idx,
            depth: depth &+ 1,
            pathNode: childNode
        )
        return try decoder.unbox(type, at: idx)
    }

    @inline(__always)
    private func presentValueIndex(forKey key: Key) -> Int? {
        guard let idx = findValueIndex(forKey: key.stringValue),
              tape.pointee.entries[idx].tag != .null else {
            return nil
        }
        return idx
    }

    // Complete set of single-lookup decodeIfPresent overloads.
    func decodeIfPresent(_ type: String.Type, forKey key: Key) throws -> String? {
        guard let idx = presentValueIndex(forKey: key) else { return nil }
        return try tape.pointee.decodeString(at: idx, pathNode: pathNode, leafStep: .keyIndex(Int32(idx &- 1), intValue: key.intValue))
    }

    func decodeIfPresent(_ type: Bool.Type, forKey key: Key) throws -> Bool? {
        guard let idx = presentValueIndex(forKey: key) else { return nil }
        return try tape.pointee.decodeBool(at: idx, pathNode: pathNode, leafStep: .keyIndex(Int32(idx &- 1), intValue: key.intValue))
    }

    func decodeIfPresent(_ type: Double.Type, forKey key: Key) throws -> Double? {
        guard let idx = presentValueIndex(forKey: key) else { return nil }
        return try tape.pointee.decodeDouble(at: idx, pathNode: pathNode, leafStep: .keyIndex(Int32(idx &- 1), intValue: key.intValue))
    }

    func decodeIfPresent(_ type: Float.Type, forKey key: Key) throws -> Float? {
        guard let idx = presentValueIndex(forKey: key) else { return nil }
        return try tape.pointee.decodeFloat(at: idx, pathNode: pathNode, leafStep: .keyIndex(Int32(idx &- 1), intValue: key.intValue))
    }

    func decodeIfPresent(_ type: Int.Type, forKey key: Key) throws -> Int? { guard let idx = presentValueIndex(forKey: key) else { return nil }; return try tape.pointee.decodeSigned(Int.self, at: idx, pathNode: pathNode, leafStep: .keyIndex(Int32(idx &- 1), intValue: key.intValue)) }
    func decodeIfPresent(_ type: Int8.Type, forKey key: Key) throws -> Int8? { guard let idx = presentValueIndex(forKey: key) else { return nil }; return try tape.pointee.decodeSigned(Int8.self, at: idx, pathNode: pathNode, leafStep: .keyIndex(Int32(idx &- 1), intValue: key.intValue)) }
    func decodeIfPresent(_ type: Int16.Type, forKey key: Key) throws -> Int16? { guard let idx = presentValueIndex(forKey: key) else { return nil }; return try tape.pointee.decodeSigned(Int16.self, at: idx, pathNode: pathNode, leafStep: .keyIndex(Int32(idx &- 1), intValue: key.intValue)) }
    func decodeIfPresent(_ type: Int32.Type, forKey key: Key) throws -> Int32? { guard let idx = presentValueIndex(forKey: key) else { return nil }; return try tape.pointee.decodeSigned(Int32.self, at: idx, pathNode: pathNode, leafStep: .keyIndex(Int32(idx &- 1), intValue: key.intValue)) }
    func decodeIfPresent(_ type: Int64.Type, forKey key: Key) throws -> Int64? { guard let idx = presentValueIndex(forKey: key) else { return nil }; return try tape.pointee.decodeInt64(at: idx, pathNode: pathNode, leafStep: .keyIndex(Int32(idx &- 1), intValue: key.intValue)) }
    func decodeIfPresent(_ type: UInt.Type, forKey key: Key) throws -> UInt? { guard let idx = presentValueIndex(forKey: key) else { return nil }; return try tape.pointee.decodeUnsigned(UInt.self, at: idx, pathNode: pathNode, leafStep: .keyIndex(Int32(idx &- 1), intValue: key.intValue)) }
    func decodeIfPresent(_ type: UInt8.Type, forKey key: Key) throws -> UInt8? { guard let idx = presentValueIndex(forKey: key) else { return nil }; return try tape.pointee.decodeUnsigned(UInt8.self, at: idx, pathNode: pathNode, leafStep: .keyIndex(Int32(idx &- 1), intValue: key.intValue)) }
    func decodeIfPresent(_ type: UInt16.Type, forKey key: Key) throws -> UInt16? { guard let idx = presentValueIndex(forKey: key) else { return nil }; return try tape.pointee.decodeUnsigned(UInt16.self, at: idx, pathNode: pathNode, leafStep: .keyIndex(Int32(idx &- 1), intValue: key.intValue)) }
    func decodeIfPresent(_ type: UInt32.Type, forKey key: Key) throws -> UInt32? { guard let idx = presentValueIndex(forKey: key) else { return nil }; return try tape.pointee.decodeUnsigned(UInt32.self, at: idx, pathNode: pathNode, leafStep: .keyIndex(Int32(idx &- 1), intValue: key.intValue)) }
    func decodeIfPresent(_ type: UInt64.Type, forKey key: Key) throws -> UInt64? { guard let idx = presentValueIndex(forKey: key) else { return nil }; return try tape.pointee.decodeUInt64(at: idx, pathNode: pathNode, leafStep: .keyIndex(Int32(idx &- 1), intValue: key.intValue)) }
    @available(macOS 15.0, iOS 18.0, watchOS 11.0, tvOS 18.0, visionOS 2.0, *)
    func decodeIfPresent(_ type: Int128.Type, forKey key: Key) throws -> Int128? { guard let idx = presentValueIndex(forKey: key) else { return nil }; return try tape.pointee.decodeInt128(at: idx, pathNode: pathNode, leafStep: .keyIndex(Int32(idx &- 1), intValue: key.intValue)) }
    @available(macOS 15.0, iOS 18.0, watchOS 11.0, tvOS 18.0, visionOS 2.0, *)
    func decodeIfPresent(_ type: UInt128.Type, forKey key: Key) throws -> UInt128? { guard let idx = presentValueIndex(forKey: key) else { return nil }; return try tape.pointee.decodeUInt128(at: idx, pathNode: pathNode, leafStep: .keyIndex(Int32(idx &- 1), intValue: key.intValue)) }

    func decodeIfPresent<T: Decodable>(_ type: T.Type, forKey key: Key) throws -> T? {
        guard let idx = presentValueIndex(forKey: key) else { return nil }
        let savedNodes = tape.pointee.pathNodeCount
        let childNode = tape.pointee.pushPathNode(parent: pathNode, step: .keyIndex(Int32(idx &- 1), intValue: key.intValue))
        defer { tape.pointee.pathNodeCount = savedNodes }
        let decoder = PopTapeDecoder(
            tape: tape,
            index: idx,
            depth: depth &+ 1,
            pathNode: childNode
        )
        return try decoder.unbox(type, at: idx)
    }

    func nestedContainer<NestedKey: CodingKey>(
        keyedBy type: NestedKey.Type,
        forKey key: Key
    ) throws -> KeyedDecodingContainer<NestedKey> {
        let idx = try requireValueIndex(forKey: key)
        let childNode = tape.pointee.pushPathNode(parent: pathNode, step: .keyIndex(Int32(idx &- 1), intValue: key.intValue))
        let decoder = PopTapeDecoder(
            tape: tape,
            index: idx,
            depth: depth &+ 1,
            pathNode: childNode
        )
        return try decoder.container(keyedBy: type)
    }

    func nestedUnkeyedContainer(forKey key: Key) throws -> any UnkeyedDecodingContainer {
        let idx = try requireValueIndex(forKey: key)
        let childNode = tape.pointee.pushPathNode(parent: pathNode, step: .keyIndex(Int32(idx &- 1), intValue: key.intValue))
        let decoder = PopTapeDecoder(
            tape: tape,
            index: idx,
            depth: depth &+ 1,
            pathNode: childNode
        )
        return try decoder.unkeyedContainer()
    }

    func superDecoder() throws -> any Decoder {
        guard let idx = findValueIndex(forKey: "super") else {
            return tape.pointee.makeNullDecoder(pathNode: pathNode, appending: PopCodingKey.super)
        }
        let childNode = tape.pointee.pushPathNode(parent: pathNode, step: .keyIndex(Int32(idx &- 1)))
        return PopTapeDecoder(
            tape: tape,
            index: idx,
            depth: depth &+ 1,
            pathNode: childNode
        )
    }

    func superDecoder(forKey key: Key) throws -> any Decoder {
        guard let idx = findValueIndex(forKey: key.stringValue) else {
            return tape.pointee.makeNullDecoder(pathNode: pathNode, appending: key)
        }
        let childNode = tape.pointee.pushPathNode(parent: pathNode, step: .keyIndex(Int32(idx &- 1), intValue: key.intValue))
        return PopTapeDecoder(
            tape: tape,
            index: idx,
            depth: depth &+ 1,
            pathNode: childNode
        )
    }
}

/// Cold-path keyed container used only when `keyDecodingStrategy` is non-default.
private struct PopTapeConvertedKeyedDecodingContainer<Key: CodingKey>: KeyedDecodingContainerProtocol {
    let tape: UnsafeMutablePointer<JSONTape>
    let convertedMapIndex: Int32
    let depth: Int
    let pathNode: Int32
    var codingPath: [any CodingKey] { tape.pointee.materializeCodingPath(pathNode: pathNode) }

    var allKeys: [Key] {
        let entries = tape.pointee.convertedMaps!.pointee.maps[Int(convertedMapIndex)].entries
        var keys: [Key] = []
        keys.reserveCapacity(entries.count)
        for entry in entries {
            if let k = Key(stringValue: entry.keyString) {
                keys.append(k)
            }
        }
        return keys
    }

    private func findEntry(forKey key: String) -> (valIdx: Int, entryIdx: Int)? {
        let map = tape.pointee.convertedMaps!.pointee.maps[Int(convertedMapIndex)]
        guard let entryIdx = map.indexByKey[key] else { return nil }
        return (Int(map.entries[entryIdx].valIdx), entryIdx)
    }

    private func requireEntry(forKey key: Key) throws -> (valIdx: Int, step: RawPathStep) {
        guard let found = findEntry(forKey: key.stringValue) else {
            throw DecodingError.keyNotFound(
                key,
                .init(codingPath: codingPath, debugDescription: "No value associated with key \(key.stringValue)")
            )
        }
        return (found.valIdx, .convertedKey(mapIndex: convertedMapIndex, entryIndex: found.entryIdx, intValue: key.intValue))
    }

    private func presentEntry(forKey key: Key) -> (valIdx: Int, step: RawPathStep)? {
        guard let found = findEntry(forKey: key.stringValue),
              tape.pointee.entries[found.valIdx].tag != .null else {
            return nil
        }
        return (found.valIdx, .convertedKey(mapIndex: convertedMapIndex, entryIndex: found.entryIdx, intValue: key.intValue))
    }

    private func pushChild(forKey key: Key, step: RawPathStep) -> Int32 {
        // The transform's return value names the entry. The model supplies the
        // actual key used to descend, which may carry a different type and state.
        if case .custom = tape.pointee.rare?.keyStrategy {
            let index = tape.pointee.pathNodeCount
            tape.pointee.convertedMaps!.pointee.pathKeys[index] = key
            return tape.pointee.pushPathNode(
                parent: pathNode, step: RawPathStep(keyTapeIndex: -4, aux: 0, intValue: index)
            )
        }
        return tape.pointee.pushPathNode(parent: pathNode, step: step)
    }

    func contains(_ key: Key) -> Bool {
        findEntry(forKey: key.stringValue) != nil
    }

    func decodeNil(forKey key: Key) throws -> Bool {
        let (idx, _) = try requireEntry(forKey: key)
        return tape.pointee.entries[idx].tag == .null
    }

    func decode(_ type: Bool.Type, forKey key: Key) throws -> Bool { let (idx, step) = try requireEntry(forKey: key); return try tape.pointee.decodeBool(at: idx, pathNode: pathNode, leafStep: step) }
    func decode(_ type: String.Type, forKey key: Key) throws -> String { let (idx, step) = try requireEntry(forKey: key); return try tape.pointee.decodeString(at: idx, pathNode: pathNode, leafStep: step) }
    func decode(_ type: Double.Type, forKey key: Key) throws -> Double { let (idx, step) = try requireEntry(forKey: key); return try tape.pointee.decodeDouble(at: idx, pathNode: pathNode, leafStep: step) }
    func decode(_ type: Float.Type, forKey key: Key) throws -> Float { let (idx, step) = try requireEntry(forKey: key); return try tape.pointee.decodeFloat(at: idx, pathNode: pathNode, leafStep: step) }
    func decode(_ type: Int.Type, forKey key: Key) throws -> Int { let (idx, step) = try requireEntry(forKey: key); return try tape.pointee.decodeSigned(Int.self, at: idx, pathNode: pathNode, leafStep: step) }
    func decode(_ type: Int8.Type, forKey key: Key) throws -> Int8 { let (idx, step) = try requireEntry(forKey: key); return try tape.pointee.decodeSigned(Int8.self, at: idx, pathNode: pathNode, leafStep: step) }
    func decode(_ type: Int16.Type, forKey key: Key) throws -> Int16 { let (idx, step) = try requireEntry(forKey: key); return try tape.pointee.decodeSigned(Int16.self, at: idx, pathNode: pathNode, leafStep: step) }
    func decode(_ type: Int32.Type, forKey key: Key) throws -> Int32 { let (idx, step) = try requireEntry(forKey: key); return try tape.pointee.decodeSigned(Int32.self, at: idx, pathNode: pathNode, leafStep: step) }
    func decode(_ type: Int64.Type, forKey key: Key) throws -> Int64 { let (idx, step) = try requireEntry(forKey: key); return try tape.pointee.decodeInt64(at: idx, pathNode: pathNode, leafStep: step) }
    func decode(_ type: UInt.Type, forKey key: Key) throws -> UInt { let (idx, step) = try requireEntry(forKey: key); return try tape.pointee.decodeUnsigned(UInt.self, at: idx, pathNode: pathNode, leafStep: step) }
    func decode(_ type: UInt8.Type, forKey key: Key) throws -> UInt8 { let (idx, step) = try requireEntry(forKey: key); return try tape.pointee.decodeUnsigned(UInt8.self, at: idx, pathNode: pathNode, leafStep: step) }
    func decode(_ type: UInt16.Type, forKey key: Key) throws -> UInt16 { let (idx, step) = try requireEntry(forKey: key); return try tape.pointee.decodeUnsigned(UInt16.self, at: idx, pathNode: pathNode, leafStep: step) }
    func decode(_ type: UInt32.Type, forKey key: Key) throws -> UInt32 { let (idx, step) = try requireEntry(forKey: key); return try tape.pointee.decodeUnsigned(UInt32.self, at: idx, pathNode: pathNode, leafStep: step) }
    func decode(_ type: UInt64.Type, forKey key: Key) throws -> UInt64 { let (idx, step) = try requireEntry(forKey: key); return try tape.pointee.decodeUInt64(at: idx, pathNode: pathNode, leafStep: step) }
    @available(macOS 15.0, iOS 18.0, watchOS 11.0, tvOS 18.0, visionOS 2.0, *)
    func decode(_ type: Int128.Type, forKey key: Key) throws -> Int128 { let (idx, step) = try requireEntry(forKey: key); return try tape.pointee.decodeInt128(at: idx, pathNode: pathNode, leafStep: step) }
    @available(macOS 15.0, iOS 18.0, watchOS 11.0, tvOS 18.0, visionOS 2.0, *)
    func decode(_ type: UInt128.Type, forKey key: Key) throws -> UInt128 { let (idx, step) = try requireEntry(forKey: key); return try tape.pointee.decodeUInt128(at: idx, pathNode: pathNode, leafStep: step) }

    func decode<T: Decodable>(_ type: T.Type, forKey key: Key) throws -> T {
        let (idx, step) = try requireEntry(forKey: key)
        let savedNodes = tape.pointee.pathNodeCount
        let childNode = pushChild(forKey: key, step: step)
        defer { tape.pointee.pathNodeCount = savedNodes }
        let decoder = PopTapeDecoder(tape: tape, index: idx, depth: depth &+ 1, pathNode: childNode)
        return try decoder.unbox(type, at: idx)
    }

    func decodeIfPresent(_ type: String.Type, forKey key: Key) throws -> String? { guard let (idx, step) = presentEntry(forKey: key) else { return nil }; return try tape.pointee.decodeString(at: idx, pathNode: pathNode, leafStep: step) }
    func decodeIfPresent(_ type: Bool.Type, forKey key: Key) throws -> Bool? { guard let (idx, step) = presentEntry(forKey: key) else { return nil }; return try tape.pointee.decodeBool(at: idx, pathNode: pathNode, leafStep: step) }
    func decodeIfPresent(_ type: Double.Type, forKey key: Key) throws -> Double? { guard let (idx, step) = presentEntry(forKey: key) else { return nil }; return try tape.pointee.decodeDouble(at: idx, pathNode: pathNode, leafStep: step) }
    func decodeIfPresent(_ type: Float.Type, forKey key: Key) throws -> Float? { guard let (idx, step) = presentEntry(forKey: key) else { return nil }; return try tape.pointee.decodeFloat(at: idx, pathNode: pathNode, leafStep: step) }
    func decodeIfPresent(_ type: Int.Type, forKey key: Key) throws -> Int? { guard let (idx, step) = presentEntry(forKey: key) else { return nil }; return try tape.pointee.decodeSigned(Int.self, at: idx, pathNode: pathNode, leafStep: step) }
    func decodeIfPresent(_ type: Int8.Type, forKey key: Key) throws -> Int8? { guard let (idx, step) = presentEntry(forKey: key) else { return nil }; return try tape.pointee.decodeSigned(Int8.self, at: idx, pathNode: pathNode, leafStep: step) }
    func decodeIfPresent(_ type: Int16.Type, forKey key: Key) throws -> Int16? { guard let (idx, step) = presentEntry(forKey: key) else { return nil }; return try tape.pointee.decodeSigned(Int16.self, at: idx, pathNode: pathNode, leafStep: step) }
    func decodeIfPresent(_ type: Int32.Type, forKey key: Key) throws -> Int32? { guard let (idx, step) = presentEntry(forKey: key) else { return nil }; return try tape.pointee.decodeSigned(Int32.self, at: idx, pathNode: pathNode, leafStep: step) }
    func decodeIfPresent(_ type: Int64.Type, forKey key: Key) throws -> Int64? { guard let (idx, step) = presentEntry(forKey: key) else { return nil }; return try tape.pointee.decodeInt64(at: idx, pathNode: pathNode, leafStep: step) }
    func decodeIfPresent(_ type: UInt.Type, forKey key: Key) throws -> UInt? { guard let (idx, step) = presentEntry(forKey: key) else { return nil }; return try tape.pointee.decodeUnsigned(UInt.self, at: idx, pathNode: pathNode, leafStep: step) }
    func decodeIfPresent(_ type: UInt8.Type, forKey key: Key) throws -> UInt8? { guard let (idx, step) = presentEntry(forKey: key) else { return nil }; return try tape.pointee.decodeUnsigned(UInt8.self, at: idx, pathNode: pathNode, leafStep: step) }
    func decodeIfPresent(_ type: UInt16.Type, forKey key: Key) throws -> UInt16? { guard let (idx, step) = presentEntry(forKey: key) else { return nil }; return try tape.pointee.decodeUnsigned(UInt16.self, at: idx, pathNode: pathNode, leafStep: step) }
    func decodeIfPresent(_ type: UInt32.Type, forKey key: Key) throws -> UInt32? { guard let (idx, step) = presentEntry(forKey: key) else { return nil }; return try tape.pointee.decodeUnsigned(UInt32.self, at: idx, pathNode: pathNode, leafStep: step) }
    func decodeIfPresent(_ type: UInt64.Type, forKey key: Key) throws -> UInt64? { guard let (idx, step) = presentEntry(forKey: key) else { return nil }; return try tape.pointee.decodeUInt64(at: idx, pathNode: pathNode, leafStep: step) }
    @available(macOS 15.0, iOS 18.0, watchOS 11.0, tvOS 18.0, visionOS 2.0, *)
    func decodeIfPresent(_ type: Int128.Type, forKey key: Key) throws -> Int128? { guard let (idx, step) = presentEntry(forKey: key) else { return nil }; return try tape.pointee.decodeInt128(at: idx, pathNode: pathNode, leafStep: step) }
    @available(macOS 15.0, iOS 18.0, watchOS 11.0, tvOS 18.0, visionOS 2.0, *)
    func decodeIfPresent(_ type: UInt128.Type, forKey key: Key) throws -> UInt128? { guard let (idx, step) = presentEntry(forKey: key) else { return nil }; return try tape.pointee.decodeUInt128(at: idx, pathNode: pathNode, leafStep: step) }

    func decodeIfPresent<T: Decodable>(_ type: T.Type, forKey key: Key) throws -> T? {
        guard let (idx, step) = presentEntry(forKey: key) else { return nil }
        let savedNodes = tape.pointee.pathNodeCount
        let childNode = pushChild(forKey: key, step: step)
        defer { tape.pointee.pathNodeCount = savedNodes }
        let decoder = PopTapeDecoder(tape: tape, index: idx, depth: depth &+ 1, pathNode: childNode)
        return try decoder.unbox(type, at: idx)
    }

    func nestedContainer<NestedKey: CodingKey>(
        keyedBy type: NestedKey.Type,
        forKey key: Key
    ) throws -> KeyedDecodingContainer<NestedKey> {
        let (idx, step) = try requireEntry(forKey: key)
        let childNode = pushChild(forKey: key, step: step)
        let decoder = PopTapeDecoder(tape: tape, index: idx, depth: depth &+ 1, pathNode: childNode)
        return try decoder.container(keyedBy: type)
    }

    func nestedUnkeyedContainer(forKey key: Key) throws -> any UnkeyedDecodingContainer {
        let (idx, step) = try requireEntry(forKey: key)
        let childNode = pushChild(forKey: key, step: step)
        let decoder = PopTapeDecoder(tape: tape, index: idx, depth: depth &+ 1, pathNode: childNode)
        return try decoder.unkeyedContainer()
    }

    func superDecoder() throws -> any Decoder {
        guard let found = findEntry(forKey: "super") else {
            return tape.pointee.makeNullDecoder(pathNode: pathNode, appending: PopCodingKey.super)
        }
        let childNode = tape.pointee.pushPathNode(parent: pathNode, step: .superKey)
        return PopTapeDecoder(tape: tape, index: found.valIdx, depth: depth &+ 1, pathNode: childNode)
    }

    func superDecoder(forKey key: Key) throws -> any Decoder {
        guard let found = findEntry(forKey: key.stringValue) else {
            return tape.pointee.makeNullDecoder(pathNode: pathNode, appending: key)
        }
        let childNode = pushChild(
            forKey: key,
            step: .convertedKey(mapIndex: convertedMapIndex, entryIndex: found.entryIdx, intValue: key.intValue)
        )
        return PopTapeDecoder(tape: tape, index: found.valIdx, depth: depth &+ 1, pathNode: childNode)
    }
}

/// Decoder representing a missing `super` / `superDecoder(forKey:)` key as JSON `null`
/// (matching `Foundation.JSONDecoder` and `JSONValueDecoder`), never falling back to the
/// enclosing subclass object.
private struct PopNullDecoder: Decoder {
    let codingPath: [any CodingKey]
    let userInfo: [CodingUserInfoKey: Any]
    let dateStrategy: PopJSONDecoder.DateDecodingStrategy
    let dataStrategy: PopJSONDecoder.DataDecodingStrategy

    func container<Key: CodingKey>(keyedBy type: Key.Type) throws -> KeyedDecodingContainer<Key> {
        throw DecodingError.valueNotFound(
            [String: Any].self,
            .init(codingPath: codingPath, debugDescription: "Cannot get keyed container -- found null value instead")
        )
    }

    func unkeyedContainer() throws -> any UnkeyedDecodingContainer {
        throw DecodingError.valueNotFound(
            [Any].self,
            .init(codingPath: codingPath, debugDescription: "Cannot get unkeyed container -- found null value instead")
        )
    }

    func singleValueContainer() throws -> any SingleValueDecodingContainer {
        PopNullSingleValueDecodingContainer(
            codingPath: codingPath,
            userInfo: userInfo,
            dateStrategy: dateStrategy,
            dataStrategy: dataStrategy
        )
    }
}

private struct PopNullSingleValueDecodingContainer: SingleValueDecodingContainer {
    let codingPath: [any CodingKey]
    let userInfo: [CodingUserInfoKey: Any]
    let dateStrategy: PopJSONDecoder.DateDecodingStrategy
    let dataStrategy: PopJSONDecoder.DataDecodingStrategy

    func decodeNil() -> Bool { true }

    private func valueNotFound<T>(_ type: T.Type) -> DecodingError {
        DecodingError.valueNotFound(
            type,
            .init(codingPath: codingPath, debugDescription: "Expected \(type) value but found null instead")
        )
    }

    func decode(_ type: Bool.Type) throws -> Bool { throw valueNotFound(type) }
    func decode(_ type: String.Type) throws -> String { throw valueNotFound(type) }
    func decode(_ type: Double.Type) throws -> Double { throw valueNotFound(type) }
    func decode(_ type: Float.Type) throws -> Float { throw valueNotFound(type) }
    func decode(_ type: Int.Type) throws -> Int { throw valueNotFound(type) }
    func decode(_ type: Int8.Type) throws -> Int8 { throw valueNotFound(type) }
    func decode(_ type: Int16.Type) throws -> Int16 { throw valueNotFound(type) }
    func decode(_ type: Int32.Type) throws -> Int32 { throw valueNotFound(type) }
    func decode(_ type: Int64.Type) throws -> Int64 { throw valueNotFound(type) }
    func decode(_ type: UInt.Type) throws -> UInt { throw valueNotFound(type) }
    func decode(_ type: UInt8.Type) throws -> UInt8 { throw valueNotFound(type) }
    func decode(_ type: UInt16.Type) throws -> UInt16 { throw valueNotFound(type) }
    func decode(_ type: UInt32.Type) throws -> UInt32 { throw valueNotFound(type) }
    func decode(_ type: UInt64.Type) throws -> UInt64 { throw valueNotFound(type) }
    @available(macOS 15.0, iOS 18.0, watchOS 11.0, tvOS 18.0, visionOS 2.0, *)
    func decode(_ type: Int128.Type) throws -> Int128 { throw valueNotFound(type) }
    @available(macOS 15.0, iOS 18.0, watchOS 11.0, tvOS 18.0, visionOS 2.0, *)
    func decode(_ type: UInt128.Type) throws -> UInt128 { throw valueNotFound(type) }
    func decode<T: Decodable>(_ type: T.Type) throws -> T {
        let nullDec = PopNullDecoder(
            codingPath: codingPath,
            userInfo: userInfo,
            dateStrategy: dateStrategy,
            dataStrategy: dataStrategy
        )
        if type == Date.self, case .custom(let fn) = dateStrategy {
            return try fn(nullDec) as! T
        }
        if type == Data.self, case .custom(let fn) = dataStrategy {
            return try fn(nullDec) as! T
        }
        if type == JSONValue.self {
            return JSONValue.null as! T
        }
        return try T(from: nullDec)
    }
}

private struct PopTapeUnkeyedDecodingContainer: UnkeyedDecodingContainer {
    let tape: UnsafeMutablePointer<JSONTape>
    let arrayIndex: Int
    let count: Int?
    let endIndex: Int
    let depth: Int
    let pathNode: Int32
    var codingPath: [any CodingKey] { tape.pointee.materializeCodingPath(pathNode: pathNode) }
    var currentIndex: Int = 0
    var tapeCursor: Int

    init(
        tape: UnsafeMutablePointer<JSONTape>,
        arrayIndex: Int,
        count: Int,
        endIndex: Int,
        depth: Int,
        pathNode: Int32
    ) {
        self.tape = tape
        self.arrayIndex = arrayIndex
        self.count = count
        self.endIndex = endIndex
        self.depth = depth
        self.pathNode = pathNode
        self.tapeCursor = arrayIndex &+ 1
    }

    var isAtEnd: Bool { tapeCursor >= endIndex }

    @inline(never)
    private func throwEndOfArray(_ type: Any.Type) throws -> Never {
        throw DecodingError.valueNotFound(
            type,
            .init(
                codingPath: tape.pointee.materializeCodingPath(pathNode: pathNode, leafStep: .arrayIndex(currentIndex)),
                debugDescription: "Unkeyed container is at end"
            )
        )
    }

    @inline(__always)
    private func peekValueIndex(for type: Any.Type) throws -> Int {
        guard tapeCursor < endIndex else {
            try throwEndOfArray(type)
        }
        return tapeCursor
    }

    @inline(__always)
    private mutating func advanceCursor(past idx: Int) {
        tapeCursor = tape.pointee.nextIndex(after: idx)
        currentIndex &+= 1
    }

    @inline(__always)
    private mutating func decodeCurrent<R>(_ body: (UnsafeMutablePointer<JSONTape>, Int, Int32, Int) throws -> R) throws -> R {
        let idx = try peekValueIndex(for: R.self)
        let result = try body(tape, idx, pathNode, currentIndex)
        advanceCursor(past: idx)
        return result
    }

    mutating func decodeNil() throws -> Bool {
        let idx = try peekValueIndex(for: Any?.self)
        if tape.pointee.entries[idx].tag == .null {
            tapeCursor &+= 1
            currentIndex &+= 1
            return true
        }
        return false
    }

    mutating func decode(_ type: Bool.Type) throws -> Bool {
        try decodeCurrent { try $0.pointee.decodeBool(at: $1, pathNode: $2, leafStep: .arrayIndex($3)) }
    }

    mutating func decode(_ type: String.Type) throws -> String {
        try decodeCurrent { try $0.pointee.decodeString(at: $1, pathNode: $2, leafStep: .arrayIndex($3)) }
    }

    mutating func decode(_ type: Double.Type) throws -> Double {
        try decodeCurrent { try $0.pointee.decodeDouble(at: $1, pathNode: $2, leafStep: .arrayIndex($3)) }
    }

    mutating func decode(_ type: Float.Type) throws -> Float {
        try decodeCurrent { try $0.pointee.decodeFloat(at: $1, pathNode: $2, leafStep: .arrayIndex($3)) }
    }

    mutating func decode(_ type: Int.Type) throws -> Int { try decodeCurrent { try $0.pointee.decodeSigned(Int.self, at: $1, pathNode: $2, leafStep: .arrayIndex($3)) } }
    mutating func decode(_ type: Int8.Type) throws -> Int8 { try decodeCurrent { try $0.pointee.decodeSigned(Int8.self, at: $1, pathNode: $2, leafStep: .arrayIndex($3)) } }
    mutating func decode(_ type: Int16.Type) throws -> Int16 { try decodeCurrent { try $0.pointee.decodeSigned(Int16.self, at: $1, pathNode: $2, leafStep: .arrayIndex($3)) } }
    mutating func decode(_ type: Int32.Type) throws -> Int32 { try decodeCurrent { try $0.pointee.decodeSigned(Int32.self, at: $1, pathNode: $2, leafStep: .arrayIndex($3)) } }
    mutating func decode(_ type: Int64.Type) throws -> Int64 { try decodeCurrent { try $0.pointee.decodeInt64(at: $1, pathNode: $2, leafStep: .arrayIndex($3)) } }
    mutating func decode(_ type: UInt.Type) throws -> UInt { try decodeCurrent { try $0.pointee.decodeUnsigned(UInt.self, at: $1, pathNode: $2, leafStep: .arrayIndex($3)) } }
    mutating func decode(_ type: UInt8.Type) throws -> UInt8 { try decodeCurrent { try $0.pointee.decodeUnsigned(UInt8.self, at: $1, pathNode: $2, leafStep: .arrayIndex($3)) } }
    mutating func decode(_ type: UInt16.Type) throws -> UInt16 { try decodeCurrent { try $0.pointee.decodeUnsigned(UInt16.self, at: $1, pathNode: $2, leafStep: .arrayIndex($3)) } }
    mutating func decode(_ type: UInt32.Type) throws -> UInt32 { try decodeCurrent { try $0.pointee.decodeUnsigned(UInt32.self, at: $1, pathNode: $2, leafStep: .arrayIndex($3)) } }
    mutating func decode(_ type: UInt64.Type) throws -> UInt64 { try decodeCurrent { try $0.pointee.decodeUInt64(at: $1, pathNode: $2, leafStep: .arrayIndex($3)) } }
    @available(macOS 15.0, iOS 18.0, watchOS 11.0, tvOS 18.0, visionOS 2.0, *)
    mutating func decode(_ type: Int128.Type) throws -> Int128 { try decodeCurrent { try $0.pointee.decodeInt128(at: $1, pathNode: $2, leafStep: .arrayIndex($3)) } }
    @available(macOS 15.0, iOS 18.0, watchOS 11.0, tvOS 18.0, visionOS 2.0, *)
    mutating func decode(_ type: UInt128.Type) throws -> UInt128 { try decodeCurrent { try $0.pointee.decodeUInt128(at: $1, pathNode: $2, leafStep: .arrayIndex($3)) } }

    mutating func decode<T: Decodable>(_ type: T.Type) throws -> T {
        let idx = try peekValueIndex(for: type)
        let savedNodes = tape.pointee.pathNodeCount
        let childNode = tape.pointee.pushPathNode(parent: pathNode, step: .arrayIndex(currentIndex))
        defer { tape.pointee.pathNodeCount = savedNodes }
        let decoder = PopTapeDecoder(
            tape: tape,
            index: idx,
            depth: depth &+ 1,
            pathNode: childNode
        )
        let result = try decoder.unbox(type, at: idx)
        advanceCursor(past: idx)
        return result
    }

    mutating func nestedContainer<NestedKey: CodingKey>(
        keyedBy type: NestedKey.Type
    ) throws -> KeyedDecodingContainer<NestedKey> {
        let idx = try peekValueIndex(for: KeyedDecodingContainer<NestedKey>.self)
        let childNode = tape.pointee.pushPathNode(parent: pathNode, step: .arrayIndex(currentIndex))
        let decoder = PopTapeDecoder(
            tape: tape,
            index: idx,
            depth: depth &+ 1,
            pathNode: childNode
        )
        let result = try decoder.container(keyedBy: type)
        advanceCursor(past: idx)
        return result
    }

    mutating func nestedUnkeyedContainer() throws -> any UnkeyedDecodingContainer {
        let idx = try peekValueIndex(for: (any UnkeyedDecodingContainer).self)
        let childNode = tape.pointee.pushPathNode(parent: pathNode, step: .arrayIndex(currentIndex))
        let decoder = PopTapeDecoder(
            tape: tape,
            index: idx,
            depth: depth &+ 1,
            pathNode: childNode
        )
        let result = try decoder.unkeyedContainer()
        advanceCursor(past: idx)
        return result
    }

    mutating func superDecoder() throws -> any Decoder {
        let idx = try peekValueIndex(for: (any Decoder).self)
        let childNode = tape.pointee.pushPathNode(parent: pathNode, step: .arrayIndex(currentIndex))
        advanceCursor(past: idx)
        return PopTapeDecoder(
            tape: tape,
            index: idx,
            depth: depth &+ 1,
            pathNode: childNode
        )
    }
}

private struct PopTapeSingleValueDecodingContainer: SingleValueDecodingContainer {
    let tape: UnsafeMutablePointer<JSONTape>
    let index: Int
    let depth: Int
    let pathNode: Int32
    var codingPath: [any CodingKey] { tape.pointee.materializeCodingPath(pathNode: pathNode) }

    func decodeNil() -> Bool { tape.pointee.entries[index].tag == .null }

    func decode(_ type: Bool.Type) throws -> Bool { try tape.pointee.decodeBool(at: index, pathNode: pathNode) }
    func decode(_ type: String.Type) throws -> String { try tape.pointee.decodeString(at: index, pathNode: pathNode) }
    func decode(_ type: Double.Type) throws -> Double { try tape.pointee.decodeDouble(at: index, pathNode: pathNode) }
    func decode(_ type: Float.Type) throws -> Float { try tape.pointee.decodeFloat(at: index, pathNode: pathNode) }

    func decode(_ type: Int.Type) throws -> Int { try tape.pointee.decodeSigned(Int.self, at: index, pathNode: pathNode) }
    func decode(_ type: Int8.Type) throws -> Int8 { try tape.pointee.decodeSigned(Int8.self, at: index, pathNode: pathNode) }
    func decode(_ type: Int16.Type) throws -> Int16 { try tape.pointee.decodeSigned(Int16.self, at: index, pathNode: pathNode) }
    func decode(_ type: Int32.Type) throws -> Int32 { try tape.pointee.decodeSigned(Int32.self, at: index, pathNode: pathNode) }
    func decode(_ type: Int64.Type) throws -> Int64 { try tape.pointee.decodeInt64(at: index, pathNode: pathNode) }
    func decode(_ type: UInt.Type) throws -> UInt { try tape.pointee.decodeUnsigned(UInt.self, at: index, pathNode: pathNode) }
    func decode(_ type: UInt8.Type) throws -> UInt8 { try tape.pointee.decodeUnsigned(UInt8.self, at: index, pathNode: pathNode) }
    func decode(_ type: UInt16.Type) throws -> UInt16 { try tape.pointee.decodeUnsigned(UInt16.self, at: index, pathNode: pathNode) }
    func decode(_ type: UInt32.Type) throws -> UInt32 { try tape.pointee.decodeUnsigned(UInt32.self, at: index, pathNode: pathNode) }
    func decode(_ type: UInt64.Type) throws -> UInt64 { try tape.pointee.decodeUInt64(at: index, pathNode: pathNode) }
    @available(macOS 15.0, iOS 18.0, watchOS 11.0, tvOS 18.0, visionOS 2.0, *)
    func decode(_ type: Int128.Type) throws -> Int128 { try tape.pointee.decodeInt128(at: index, pathNode: pathNode) }
    @available(macOS 15.0, iOS 18.0, watchOS 11.0, tvOS 18.0, visionOS 2.0, *)
    func decode(_ type: UInt128.Type) throws -> UInt128 { try tape.pointee.decodeUInt128(at: index, pathNode: pathNode) }

    func decode<T: Decodable>(_ type: T.Type) throws -> T {
        let decoder = PopTapeDecoder(
            tape: tape,
            index: index,
            depth: depth,
            pathNode: pathNode
        )
        return try decoder.unbox(type, at: index)
    }
}
