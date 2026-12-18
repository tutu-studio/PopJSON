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
import Synchronization

/// Read-only, zero-bridging lazy JSON DOM backed by PopJSON's single-pass 12-byte
/// flat UTF-8 tape.
///
/// Parsing validates RFC 8259 syntax and UTF-8 in one pass and builds a compact
/// tape with per-object 16-bit key Bloom filters and O(1) subtree skip offsets.
/// Strings and numbers are decoded lazily on access, wide objects (`> 48` keys)
/// build a thread-safe open-addressed hash table lazily on repeated lookups, and
/// any subtree can be decoded into a `Codable` type via `PopJSONDecoder` without
/// re-parsing the JSON bytes.
public struct PopJSONDocument: Sendable, CustomDebugStringConvertible {
    /// Finite JSON value kinds represented in a `PopJSONDocument`.
    public enum ValueKind: UInt8, Sendable, Equatable, Hashable {
        case null
        case bool
        case number
        case string
        case array
        case object
    }

    internal let storage: PopJSONDocumentStorage

    /// Parses a UTF-8 JSON (or JSON5 when `allowsJSON5` is `true`) payload from `Data`
    /// into an immutable lazy document.
    public init(
        data: Data,
        maxDepth: Int = DirectJSONParser.defaultMaxDepth,
        allowsJSON5: Bool = false
    ) throws {
        self.storage = try data.withUnsafeBytes { raw in
            try PopJSONDocumentStorage.parse(
                bytes: raw.baseAddress?.assumingMemoryBound(to: UInt8.self),
                count: raw.count,
                maxDepth: maxDepth,
                allowsJSON5: allowsJSON5
            )
        }
    }

    /// Parses a UTF-8 JSON (or JSON5 when `allowsJSON5` is `true`) payload from raw bytes
    /// into an immutable lazy document.
    public init(
        bytes: UnsafeRawBufferPointer,
        maxDepth: Int = DirectJSONParser.defaultMaxDepth,
        allowsJSON5: Bool = false
    ) throws {
        self.storage = try PopJSONDocumentStorage.parse(
            bytes: bytes.baseAddress?.assumingMemoryBound(to: UInt8.self),
            count: bytes.count,
            maxDepth: maxDepth,
            allowsJSON5: allowsJSON5
        )
    }

    /// Parses a JSON (or JSON5 when `allowsJSON5` is `true`) payload directly from a Swift
    /// `String`'s UTF-8 storage without allocating an intermediate `Data`.
    public init(
        utf8 string: String,
        maxDepth: Int = DirectJSONParser.defaultMaxDepth,
        allowsJSON5: Bool = false
    ) throws {
        var copy = string
        self.storage = try copy.withUTF8 { utf8 in
            try PopJSONDocumentStorage.parse(
                bytes: utf8.baseAddress,
                count: utf8.count,
                maxDepth: maxDepth,
                allowsJSON5: allowsJSON5
            )
        }
    }

    /// The root JSON value of this document.
    public var root: Value {
        Value(storage: storage, index: 0)
    }

    /// The JSON kind of the root value.
    public var kind: ValueKind {
        root.kind
    }

    /// Element count if the root is an array, raw member count if the root is an
    /// object, or `nil` for scalar roots.
    public var count: Int? {
        root.count
    }

    /// Sequence view if the root value is an array.
    public var array: ArrayView? {
        root.array
    }

    /// Sequence view if the root value is an object.
    public var object: ObjectView? {
        root.object
    }

    /// Looks up the first matching member for `key` if the root value is an object.
    public subscript(key: String) -> Value? {
        root[key]
    }

    /// Looks up the element at `index` if the root value is an array.
    public subscript(index: Int) -> Value? {
        root[index]
    }

    /// Evaluates an RFC 6901 JSON Pointer against the root value (`""` returns `root`).
    public subscript(pointer pointer: String) -> Value? {
        root[pointer: pointer]
    }

    /// Materializes the entire document into a `JSONValue` tree using first-key-wins
    /// semantics for duplicate object keys.
    public func jsonValue() throws -> JSONValue {
        try root.jsonValue()
    }

    /// Serializes the document back into compact RFC 8259 UTF-8 JSON bytes, preserving
    /// numeric tokens and validated string slices losslessly.
    public func compactJSONData() -> Data {
        root.compactJSONData()
    }

    /// Serializes the document into RFC 8259 UTF-8 JSON bytes formatted according to
    /// `options`, preserving numeric tokens losslessly (including integers beyond
    /// 53-bit `Double` precision, `Decimal`, `-0.0`, and arbitrary precision exponents).
    ///
    /// String slices are preserved verbatim unless `.escapeSlashes` or `.escapeUnicode`
    /// is specified, in which case strings are re-encoded with the requested escaping.
    /// Supports `.prettyPrinted` (4-space indent), `.indentationTwoSpaces` (2-space
    /// indent, takes precedence over `.prettyPrinted`), `.sortedKeys`,
    /// `.escapeSlashes`, `.escapeUnicode`, and `.newlineAtEnd`.
    public func formattedJSONData(
        options: PopJSONEncoder.OutputFormatting = []
    ) -> Data {
        root.formattedJSONData(options: options)
    }

    /// Decodes the document into `type` using `decoder` directly from the pre-built
    /// tape without re-scanning or re-validating JSON bytes.
    public func decode<T: Decodable>(
        _ type: T.Type,
        using decoder: PopJSONDecoder = PopJSONDecoder()
    ) throws -> T {
        try root.decode(type, using: decoder)
    }

    public var debugDescription: String {
        "PopJSONDocument(kind: .\(kind), bytes: \(storage.byteCount), entries: \(storage.entryCount))"
    }
}

// MARK: - Value

extension PopJSONDocument {
    /// A lightweight, `Sendable` cursor pointing to a value inside a `PopJSONDocument`.
    ///
    /// Retaining a `Value` keeps the owning document's immutable tape storage alive, so
    /// subtrees can safely outlive the `PopJSONDocument` wrapper that produced them.
    public struct Value: Sendable, CustomDebugStringConvertible {
        internal let storage: PopJSONDocumentStorage
        internal let index: Int

        internal init(storage: PopJSONDocumentStorage, index: Int) {
            self.storage = storage
            self.index = index
        }

        // MARK: - Kind

        /// The JSON kind of this value.
        public var kind: ValueKind {
            storage.kind(at: index)
        }

        /// Returns `true` if this value is JSON `null`.
        public var isNull: Bool {
            storage.tag(at: index) == .null
        }

        // MARK: - Scalar Accessors

        /// Boolean value if this value is a JSON boolean, or `nil` otherwise.
        public var boolValue: Bool? {
            storage.boolValue(at: index)
        }

        /// Decoded `String` if this value is a JSON string, or `nil` otherwise.
        public var stringValue: String? {
            storage.stringValue(at: index)
        }

        /// Exact `Int` if this value is a JSON number representing an integer in `Int`
        /// range (including exact decimal/exponent integers such as `42.0` or `1e5`),
        /// or `nil` otherwise.
        public var intValue: Int? {
            guard let v = storage.int64Value(at: index) else { return nil }
            return Int(exactly: v)
        }

        /// Exact `Int64` if this value is a JSON number representing an integer in
        /// `Int64` range, or `nil` otherwise.
        public var int64Value: Int64? {
            storage.int64Value(at: index)
        }

        /// Exact `UInt64` if this value is a JSON number representing a non-negative
        /// integer in `UInt64` range, or `nil` otherwise.
        public var uint64Value: UInt64? {
            storage.uint64Value(at: index)
        }

        /// Exact `Int128` if this value is a JSON number representing an integer in
        /// `Int128` range, or `nil` otherwise.
        @available(macOS 15.0, iOS 18.0, watchOS 11.0, tvOS 18.0, visionOS 2.0, *)
        public var int128Value: Int128? {
            storage.int128Value(at: index)
        }

        /// Exact `UInt128` if this value is a JSON number representing a non-negative
        /// integer in `UInt128` range, or `nil` otherwise.
        @available(macOS 15.0, iOS 18.0, watchOS 11.0, tvOS 18.0, visionOS 2.0, *)
        public var uint128Value: UInt128? {
            storage.uint128Value(at: index)
        }

        /// Exact single-rounding IEEE-754 `Double` if this value is a finite JSON
        /// number, preserving `-0.0`, or `nil` otherwise.
        public var doubleValue: Double? {
            storage.doubleValue(at: index)
        }

        /// Exact single-rounding IEEE-754 `Float` if this value is a finite JSON
        /// number in `Float` range, preserving `-0.0`, or `nil` otherwise.
        public var floatValue: Float? {
            storage.floatValue(at: index)
        }

        /// Exact `Decimal` parsed from the raw RFC 8259 numeric token if this value
        /// is a JSON number in `Decimal` range, or `nil` otherwise.
        public var decimalValue: Decimal? {
            storage.decimalValue(at: index)
        }

        // MARK: - Zero-Allocation String & Number Inspection

        /// Passes the decoded UTF-8 bytes of a JSON string value to `body`.
        ///
        /// Plain unescaped strings incur zero copy and zero allocation; escaped strings
        /// are unescaped into a temporary buffer without creating a `String`.
        /// Returns `nil` if this value is not a JSON string.
        public func withUTF8Bytes<R>(
            _ body: (UnsafeBufferPointer<UInt8>) throws -> R
        ) rethrows -> R? {
            try storage.withUTF8Bytes(at: index, body)
        }

        /// Decoded UTF-8 byte length if this value is a JSON string, or `nil` otherwise.
        /// O(1) for unescaped strings; avoids allocating a `String` for escaped strings.
        public var utf8Count: Int? {
            storage.utf8Count(at: index)
        }

        /// Returns `true` if this value is a JSON string whose decoded UTF-8 bytes
        /// equal `other`, without allocating a `String`.
        public func utf8Equals(_ other: String) -> Bool {
            storage.utf8Equals(other, at: index)
        }

        /// Passes the raw RFC 8259 numeric UTF-8 slice directly to `body` with zero copy.
        /// Returns `nil` if this value is not a JSON number.
        public func withRawNumberUTF8Bytes<R>(
            _ body: (UnsafeBufferPointer<UInt8>) throws -> R
        ) rethrows -> R? {
            try storage.withRawNumberUTF8Bytes(at: index, body)
        }

        // MARK: - Container Inspection & Navigation

        /// Element count for arrays, raw member count for objects, or `nil` for scalars.
        public var count: Int? {
            storage.containerCount(at: index)
        }

        /// Sequence view over elements if this value is an array, or `nil` otherwise.
        public var array: ArrayView? {
            guard storage.tag(at: index) == .array else { return nil }
            return ArrayView(storage: storage, arrayIndex: index)
        }

        /// Sequence view over `(key, value)` members if this value is an object, or `nil` otherwise.
        public var object: ObjectView? {
            guard storage.tag(at: index) == .object else { return nil }
            return ObjectView(storage: storage, objectIndex: index)
        }

        /// Looks up the first matching member for `key` if this value is an object.
        public subscript(key: String) -> Value? {
            guard storage.tag(at: index) == .object,
                  let foundIdx = storage.findValueIndex(inObject: index, key: key) else {
                return nil
            }
            return Value(storage: storage, index: foundIdx)
        }

        /// Looks up the element at `elementOffset` (`0 <= elementOffset < count`) if this value is an array.
        public subscript(_ elementOffset: Int) -> Value? {
            guard storage.tag(at: index) == .array,
                  let foundIdx = storage.elementIndex(inArray: index, at: elementOffset) else {
                return nil
            }
            return Value(storage: storage, index: foundIdx)
        }

        /// Evaluates an RFC 6901 JSON Pointer relative to this value (`""` returns `self`).
        ///
        /// Supports `~1` (`/`) and `~0` (`~`) unescaping, rejects invalid escapes and
        /// leading-zero array indices per RFC 6901 §4, and performs zero heap allocations.
        public subscript(pointer pointer: String) -> Value? {
            guard let targetIdx = storage.resolvePointer(pointer, from: index) else {
                return nil
            }
            return Value(storage: storage, index: targetIdx)
        }

        // MARK: - Materialization, Serialization & Zero-Reparse Codable

        /// Materializes this subtree into a `JSONValue` using first-key-wins semantics
        /// for duplicate object keys.
        public func jsonValue() throws -> JSONValue {
            try storage.materializeJSONValue(at: index)
        }

        /// Serializes this subtree into compact RFC 8259 UTF-8 JSON bytes, preserving
        /// numeric tokens and validated string slices losslessly.
        public func compactJSONData() -> Data {
            formattedJSONData(options: [])
        }

        /// Serializes this subtree into RFC 8259 UTF-8 JSON bytes formatted according to
        /// `options`, preserving numeric tokens losslessly.
        ///
        /// String slices are preserved verbatim unless `.escapeSlashes` or `.escapeUnicode`
        /// is specified, in which case strings are re-encoded with the requested escaping.
        /// Supports `.prettyPrinted` (4-space indent), `.indentationTwoSpaces` (2-space
        /// indent, takes precedence over `.prettyPrinted`), `.sortedKeys`,
        /// `.escapeSlashes`, `.escapeUnicode`, and `.newlineAtEnd`.
        public func formattedJSONData(
            options: PopJSONEncoder.OutputFormatting = []
        ) -> Data {
            storage.serializeFormattedJSON(at: index, options: options)
        }

        /// Decodes this subtree into `type` using `decoder` directly from the pre-built
        /// tape without re-parsing JSON bytes. Error `codingPath` starts relative to
        /// this subtree.
        public func decode<T: Decodable>(
            _ type: T.Type,
            using decoder: PopJSONDecoder = PopJSONDecoder()
        ) throws -> T {
            try storage.decode(type, at: index, using: decoder)
        }

        public var debugDescription: String {
            switch storage.tag(at: index) {
            case .null:
                return "PopJSONDocument.Value(null)"
            case .boolTrue:
                return "PopJSONDocument.Value(true)"
            case .boolFalse:
                return "PopJSONDocument.Value(false)"
            case .number:
                let raw = withRawNumberUTF8Bytes { String(decoding: $0, as: UTF8.self) } ?? ""
                return "PopJSONDocument.Value(\(raw))"
            case .string:
                return "PopJSONDocument.Value(\(String(reflecting: stringValue ?? "")))"
            case .array:
                return "PopJSONDocument.Value(array[\(count ?? 0)])"
            case .object:
                return "PopJSONDocument.Value(object{\(count ?? 0)})"
            }
        }
    }
}

// MARK: - ArrayView & ObjectView

extension PopJSONDocument {
    /// Zero-copy `Sequence` view over a JSON array inside a `PopJSONDocument`.
    public struct ArrayView: Sequence, Sendable {
        internal let storage: PopJSONDocumentStorage
        internal let arrayIndex: Int

        internal init(storage: PopJSONDocumentStorage, arrayIndex: Int) {
            self.storage = storage
            self.arrayIndex = arrayIndex
        }

        /// Number of elements in the array.
        public var count: Int {
            storage.containerMemberCount(at: arrayIndex)
        }

        /// Returns `true` if the array has zero elements.
        public var isEmpty: Bool {
            count == 0
        }

        public var underestimatedCount: Int {
            count
        }

        /// First element of the array in O(1), or `nil` if empty.
        public var first: Value? {
            guard count > 0 else { return nil }
            return Value(storage: storage, index: arrayIndex &+ 1)
        }

        /// Returns the element at `index`, or `nil` if out of bounds.
        public subscript(index: Int) -> Value? {
            guard let foundIdx = storage.elementIndex(inArray: arrayIndex, at: index) else {
                return nil
            }
            return Value(storage: storage, index: foundIdx)
        }

        public func makeIterator() -> Iterator {
            Iterator(
                storage: storage,
                cursor: arrayIndex &+ 1,
                endIndex: storage.containerEndIndex(at: arrayIndex)
            )
        }

        public struct Iterator: IteratorProtocol, Sendable {
            private let storage: PopJSONDocumentStorage
            private var cursor: Int
            private let endIndex: Int

            internal init(storage: PopJSONDocumentStorage, cursor: Int, endIndex: Int) {
                self.storage = storage
                self.cursor = cursor
                self.endIndex = endIndex
            }

            public mutating func next() -> Value? {
                guard cursor < endIndex else { return nil }
                let idx = cursor
                cursor = storage.nextIndex(after: idx)
                return Value(storage: storage, index: idx)
            }
        }
    }

    /// Zero-copy `Sequence` view over a JSON object's `(key, value)` pairs in original
    /// document order.
    ///
    /// Iteration yields every member present in the JSON object (`count` equals the raw
    /// member count), while keyed lookup (`object[key]`, `contains(_:)`) resolves the
    /// first matching occurrence (matching `PopJSONDecoder` and `Foundation.JSONDecoder`).
    public struct ObjectView: Sequence, Sendable {
        internal let storage: PopJSONDocumentStorage
        internal let objectIndex: Int

        internal init(storage: PopJSONDocumentStorage, objectIndex: Int) {
            self.storage = storage
            self.objectIndex = objectIndex
        }

        /// Raw number of key-value pairs in the JSON object.
        public var count: Int {
            storage.containerMemberCount(at: objectIndex)
        }

        /// Returns `true` if the object has zero members.
        public var isEmpty: Bool {
            count == 0
        }

        public var underestimatedCount: Int {
            count
        }

        /// Looks up the first matching member for `key`.
        public subscript(key: String) -> Value? {
            guard let foundIdx = storage.findValueIndex(inObject: objectIndex, key: key) else {
                return nil
            }
            return Value(storage: storage, index: foundIdx)
        }

        /// Returns `true` if the object contains at least one member matching `key`.
        public func contains(_ key: String) -> Bool {
            storage.findValueIndex(inObject: objectIndex, key: key) != nil
        }

        /// All member keys in original JSON document order.
        public var keys: [String] {
            storage.keys(inObject: objectIndex)
        }

        public func makeIterator() -> Iterator {
            Iterator(
                storage: storage,
                cursor: objectIndex &+ 1,
                endIndex: storage.containerEndIndex(at: objectIndex)
            )
        }

        public struct Iterator: IteratorProtocol, Sendable {
            private let storage: PopJSONDocumentStorage
            private var cursor: Int
            private let endIndex: Int

            internal init(storage: PopJSONDocumentStorage, cursor: Int, endIndex: Int) {
                self.storage = storage
                self.cursor = cursor
                self.endIndex = endIndex
            }

            public mutating func next() -> (key: String, value: Value)? {
                guard cursor < endIndex else { return nil }
                let keyIdx = cursor
                let valIdx = keyIdx &+ 1
                cursor = storage.nextIndex(after: valIdx)
                let key = storage.decodeKeyString(at: keyIdx)
                return (key: key, value: Value(storage: storage, index: valIdx))
            }
        }
    }
}

// MARK: - Immutable Document Storage & Lazy Wide-Object Index

/// Immutable open-addressed key index table owned by `PopJSONDocumentStorage`.
/// Populated before publication into `WideObjectIndexCache` and never mutated
/// again; freed exclusively in `PopJSONDocumentStorage.deinit`.
private struct WideObjectTable: @unchecked Sendable {
    let buckets: UnsafeMutablePointer<Int32>
    let mask: Int
}

private enum WideCacheEntry: Sendable {
    case seenOnce
    case building
    case table(WideObjectTable)
}

private struct WideObjectIndexCache: Sendable {
    var entries: [Int: WideCacheEntry] = [:]

    mutating func deallocateAll() {
        for entry in entries.values {
            if case .table(let table) = entry {
                free(table.buckets)
            }
        }
        entries.removeAll(keepingCapacity: false)
    }
}

/// Sole owner of a parsed `PopJSONDocument`'s UTF-8 bytes, tape entries, and lazy
/// wide-object hash tables. Raw pointers remain `private` so every read is guarded
/// by `withExtendedLifetime(self)`, preventing Swift `-O` ARC lifetime shortening
/// from freeing backing buffers while a temporary document's bytes are borrowed.
internal final class PopJSONDocumentStorage: @unchecked Sendable {
    /// Objects with `<= 48` members use lock-free Bloom + inline linear scan so sparse
    /// lookups on typical JSON objects pay zero lock or hash-table overhead.
    private static let wideObjectKeyThreshold = 48

    private let bytes: UnsafeMutablePointer<UInt8>
    private let entries: UnsafeMutablePointer<TapeEntry>
    let byteCount: Int
    let entryCount: Int
    private let wideCache = Mutex<WideObjectIndexCache>(WideObjectIndexCache())

    private init(
        bytes: UnsafeMutablePointer<UInt8>,
        byteCount: Int,
        entries: UnsafeMutablePointer<TapeEntry>,
        entryCount: Int
    ) {
        self.bytes = bytes
        self.byteCount = byteCount
        self.entries = entries
        self.entryCount = entryCount
    }

    deinit {
        wideCache.withLock { $0.deallocateAll() }
        free(entries)
        free(bytes)
    }

    static func parse(
        bytes rawBytes: UnsafePointer<UInt8>?,
        count: Int,
        maxDepth: Int,
        allowsJSON5: Bool = false
    ) throws -> PopJSONDocumentStorage {
        guard count > 0, let src = rawBytes else {
            throw DirectJSONError.emptyInput
        }
        guard count < Int(Int32.max) else {
            throw DecodingError.dataCorrupted(
                .init(codingPath: [], debugDescription: "JSON payload exceeds maximum supported size (2 GiB)")
            )
        }
        if allowsJSON5 {
            let built = try JSON5TapeBuilder.buildOwned(
                bytes: src,
                count: count,
                maxDepth: maxDepth
            )
            return PopJSONDocumentStorage(
                bytes: built.bytes,
                byteCount: built.byteCount,
                entries: built.entries,
                entryCount: built.entryCount
            )
        }
        let (entries, entryCount) = try TapeBuilder.buildOwned(
            bytes: src,
            count: count,
            maxDepth: maxDepth
        )
        guard let ownedRaw = malloc(count) else {
            free(entries)
            fatalError("PopJSONDocument byte buffer allocation failed")
        }
        memcpy(ownedRaw, src, count)
        return PopJSONDocumentStorage(
            bytes: ownedRaw.assumingMemoryBound(to: UInt8.self),
            byteCount: count,
            entries: entries,
            entryCount: entryCount
        )
    }

    // MARK: - Lifetime-Safe Entry Metadata & Scalar Accessors

    @inline(__always)
    func tag(at index: Int) -> TapeTag {
        withExtendedLifetime(self) { entries[index].tag }
    }

    @inline(__always)
    func kind(at index: Int) -> PopJSONDocument.ValueKind {
        switch tag(at: index) {
        case .null: return .null
        case .boolFalse, .boolTrue: return .bool
        case .number: return .number
        case .string: return .string
        case .array: return .array
        case .object: return .object
        }
    }

    @inline(__always)
    func containerCount(at index: Int) -> Int? {
        withExtendedLifetime(self) {
            let entry = entries[index]
            guard entry.tag == .array || entry.tag == .object else { return nil }
            return Int(entry.a)
        }
    }

    @inline(__always)
    func containerMemberCount(at index: Int) -> Int {
        withExtendedLifetime(self) { Int(entries[index].a) }
    }

    @inline(__always)
    func containerEndIndex(at index: Int) -> Int {
        withExtendedLifetime(self) { Int(entries[index].b) }
    }

    @inline(__always)
    func nextIndex(after index: Int) -> Int {
        withExtendedLifetime(self) { TapeReader.nextIndex(entries: entries, after: index) }
    }

    @inline(__always)
    func boolValue(at index: Int) -> Bool? {
        switch tag(at: index) {
        case .boolTrue: return true
        case .boolFalse: return false
        default: return nil
        }
    }

    @inline(__always)
    func stringValue(at index: Int) -> String? {
        withExtendedLifetime(self) {
            let entry = entries[index]
            guard entry.tag == .string else { return nil }
            return TapeReader.decodeString(base: bytes, entry: entry)
        }
    }

    @inline(__always)
    func decodeKeyString(at keyIndex: Int) -> String {
        withExtendedLifetime(self) {
            TapeReader.decodeString(base: bytes, entry: entries[keyIndex])
        }
    }

    @inline(__always)
    func int64Value(at index: Int) -> Int64? {
        withExtendedLifetime(self) {
            let entry = entries[index]
            guard entry.tag == .number else { return nil }
            return TapeReader.parseInt64(base: bytes, entry: entry)
        }
    }

    @inline(__always)
    func uint64Value(at index: Int) -> UInt64? {
        withExtendedLifetime(self) {
            let entry = entries[index]
            guard entry.tag == .number else { return nil }
            return TapeReader.parseUInt64(base: bytes, entry: entry)
        }
    }

    @available(macOS 15.0, iOS 18.0, watchOS 11.0, tvOS 18.0, visionOS 2.0, *)
    func int128Value(at index: Int) -> Int128? {
        withExtendedLifetime(self) {
            let entry = entries[index]
            guard entry.tag == .number else { return nil }
            return TapeReader.parseInt128(base: bytes, entry: entry)
        }
    }

    @available(macOS 15.0, iOS 18.0, watchOS 11.0, tvOS 18.0, visionOS 2.0, *)
    func uint128Value(at index: Int) -> UInt128? {
        withExtendedLifetime(self) {
            let entry = entries[index]
            guard entry.tag == .number else { return nil }
            return TapeReader.parseUInt128(base: bytes, entry: entry)
        }
    }

    @inline(__always)
    func doubleValue(at index: Int) -> Double? {
        withExtendedLifetime(self) {
            let entry = entries[index]
            guard entry.tag == .number else { return nil }
            return TapeReader.parseDouble(base: bytes, entry: entry)
        }
    }

    @inline(__always)
    func floatValue(at index: Int) -> Float? {
        withExtendedLifetime(self) {
            let entry = entries[index]
            guard entry.tag == .number else { return nil }
            return TapeReader.parseFloat(base: bytes, entry: entry)
        }
    }

    func decimalValue(at index: Int) -> Decimal? {
        withExtendedLifetime(self) {
            let entry = entries[index]
            guard entry.tag == .number else { return nil }
            return TapeReader.parseDecimal(base: bytes, entry: entry)
        }
    }

    func withUTF8Bytes<R>(
        at index: Int,
        _ body: (UnsafeBufferPointer<UInt8>) throws -> R
    ) rethrows -> R? {
        try withExtendedLifetime(self) {
            let entry = entries[index]
            guard entry.tag == .string else { return nil }
            return try TapeReader.withDecodedStringBytes(base: bytes, entry: entry, body)
        }
    }

    @inline(__always)
    func utf8Count(at index: Int) -> Int? {
        withExtendedLifetime(self) {
            let entry = entries[index]
            guard entry.tag == .string else { return nil }
            if entry.flags == 0 {
                return Int(entry.b)
            }
            return TapeReader.withDecodedStringBytes(base: bytes, entry: entry) { $0.count }
        }
    }

    func utf8Equals(_ other: String, at index: Int) -> Bool {
        withExtendedLifetime(self) {
            let entry = entries[index]
            guard entry.tag == .string else { return false }
            var copy = other
            return copy.withUTF8 { utf8 in
                let len = utf8.count
                guard len <= Int(Int32.max) else { return false }
                let meta = TapeReader.keyMeta(utf8Base: utf8.baseAddress, length: len)
                return TapeReader.stringEquals(
                    base: bytes,
                    entry: entry,
                    utf8Base: utf8.baseAddress,
                    length: len,
                    length32: Int32(len),
                    aux: meta.aux
                )
            }
        }
    }

    func withRawNumberUTF8Bytes<R>(
        at index: Int,
        _ body: (UnsafeBufferPointer<UInt8>) throws -> R
    ) rethrows -> R? {
        try withExtendedLifetime(self) {
            let entry = entries[index]
            guard entry.tag == .number else { return nil }
            return try body(UnsafeBufferPointer(start: bytes.advanced(by: Int(entry.a)), count: Int(entry.b)))
        }
    }

    // MARK: - Materialization, Serialization & Zero-Reparse Codable

    func materializeJSONValue(at index: Int) throws -> JSONValue {
        try withExtendedLifetime(self) {
            try TapeReader.materializeJSONValue(base: bytes, entries: entries, at: index)
        }
    }

    func serializeFormattedJSON(
        at index: Int,
        options: PopJSONEncoder.OutputFormatting
    ) -> Data {
        withExtendedLifetime(self) {
            TapeReader.serializeFormattedJSON(
                base: bytes,
                entries: entries,
                at: index,
                options: options
            )
        }
    }

    func writeCompactJSON(at index: Int, into buf: inout RawJSONBuffer) {
        withExtendedLifetime(self) {
            TapeReader.writeCompactJSON(base: bytes, entries: entries, at: index, into: &buf)
        }
    }

    func decode<T: Decodable>(
        _ type: T.Type,
        at index: Int,
        using decoder: PopJSONDecoder
    ) throws -> T {
        try withExtendedLifetime(self) {
            try decoder.decode(
                type,
                fromPrebuiltTape: bytes,
                byteCount: byteCount,
                entries: entries,
                entryCount: entryCount,
                rootIndex: index
            )
        }
    }

    // MARK: - Container Navigation & Lazy Wide-Object Indexing

    func keys(inObject objectIndex: Int) -> [String] {
        withExtendedLifetime(self) {
            let memberCount = Int(entries[objectIndex].a)
            guard memberCount > 0 else { return [] }
            let endIdx = Int(entries[objectIndex].b)
            var result: [String] = []
            result.reserveCapacity(memberCount)
            var cur = objectIndex &+ 1
            while cur < endIdx {
                result.append(TapeReader.decodeString(base: bytes, entry: entries[cur]))
                cur = TapeReader.nextIndex(entries: entries, after: cur &+ 1)
            }
            return result
        }
    }

    @inline(__always)
    func elementIndex(inArray arrayIndex: Int, at elementOffset: Int) -> Int? {
        withExtendedLifetime(self) {
            let header = entries[arrayIndex]
            let count = Int(header.a)
            guard elementOffset >= 0 && elementOffset < count else { return nil }
            var cur = arrayIndex &+ 1
            var remaining = elementOffset
            while remaining > 0 {
                cur = TapeReader.nextIndex(entries: entries, after: cur)
                remaining &-= 1
            }
            return cur
        }
    }

    @inline(__always)
    func findValueIndex(inObject objectIndex: Int, key: String) -> Int? {
        var keyCopy = key
        return keyCopy.withUTF8 { utf8 in
            findValueIndex(inObject: objectIndex, utf8Base: utf8.baseAddress, length: utf8.count)
        }
    }

    @inline(__always)
    func findValueIndex(
        inObject objectIndex: Int,
        utf8Base: UnsafePointer<UInt8>?,
        length: Int
    ) -> Int? {
        withExtendedLifetime(self) {
            guard length <= Int(Int32.max) else { return nil }
            let header = entries[objectIndex]
            let memberCount = Int(header.a)
            guard memberCount > 0 else { return nil }
            let meta = TapeReader.keyMeta(utf8Base: utf8Base, length: length)
            if (header.aux & keyBloomBit(length: length, first: meta.first, last: meta.last)) == 0 {
                return nil
            }
            let len32 = Int32(length)
            let endIndex = Int(header.b)

            if memberCount <= Self.wideObjectKeyThreshold {
                return findValueIndexLinear(
                    objectIndex: objectIndex,
                    endIndex: endIndex,
                    utf8Base: utf8Base,
                    length: length,
                    length32: len32,
                    aux: meta.aux
                )
            }
            return findValueIndexWide(
                objectIndex: objectIndex,
                endIndex: endIndex,
                memberCount: memberCount,
                utf8Base: utf8Base,
                length: length,
                length32: len32,
                aux: meta.aux
            )
        }
    }

    @inline(__always)
    private func findValueIndexLinear(
        objectIndex: Int,
        endIndex: Int,
        utf8Base: UnsafePointer<UInt8>?,
        length: Int,
        length32: Int32,
        aux: UInt16
    ) -> Int? {
        var cur = objectIndex &+ 1
        while cur < endIndex {
            let valIdx = cur &+ 1
            if TapeReader.stringEquals(
                base: bytes,
                entry: entries[cur],
                utf8Base: utf8Base,
                length: length,
                length32: length32,
                aux: aux
            ) {
                return valIdx
            }
            cur = TapeReader.nextIndex(entries: entries, after: valIdx)
        }
        return nil
    }

    private enum WideLookupAction: Sendable {
        case probe(WideObjectTable)
        case scanLinear
        case buildTable
    }

    @inline(never)
    private func findValueIndexWide(
        objectIndex: Int,
        endIndex: Int,
        memberCount: Int,
        utf8Base: UnsafePointer<UInt8>?,
        length: Int,
        length32: Int32,
        aux: UInt16
    ) -> Int? {
        let action: WideLookupAction = wideCache.withLock { cache in
            switch cache.entries[objectIndex] {
            case .table(let table):
                return .probe(table)
            case .building:
                // Another thread is already building this table; scan linearly without blocking
                // or duplicating the allocation.
                return .scanLinear
            case .seenOnce:
                cache.entries[objectIndex] = .building
                return .buildTable
            case nil:
                cache.entries[objectIndex] = .seenOnce
                return .scanLinear
            }
        }
        switch action {
        case .scanLinear:
            return findValueIndexLinear(
                objectIndex: objectIndex,
                endIndex: endIndex,
                utf8Base: utf8Base,
                length: length,
                length32: length32,
                aux: aux
            )
        case .probe(let table):
            return TapeReader.probeKeyTable(
                base: bytes,
                entries: entries,
                buckets: table.buckets,
                mask: table.mask,
                utf8Base: utf8Base,
                length: length,
                length32: length32,
                aux: aux
            ).map { $0 &+ 1 }
        case .buildTable:
            let built = buildWideTable(objectIndex: objectIndex, endIndex: endIndex, memberCount: memberCount)
            wideCache.withLock { cache in
                cache.entries[objectIndex] = .table(built)
            }
            return TapeReader.probeKeyTable(
                base: bytes,
                entries: entries,
                buckets: built.buckets,
                mask: built.mask,
                utf8Base: utf8Base,
                length: length,
                length32: length32,
                aux: aux
            ).map { $0 &+ 1 }
        }
    }

    @inline(never)
    private func buildWideTable(
        objectIndex: Int,
        endIndex: Int,
        memberCount: Int
    ) -> WideObjectTable {
        let tableSize = TapeReader.computeKeyTableSize(memberCount: memberCount, minimum: 64)
        let (byteSize, ov) = tableSize.multipliedReportingOverflow(by: MemoryLayout<Int32>.stride)
        guard !ov, let raw = malloc(byteSize) else {
            fatalError("PopJSONDocument wide table allocation failed")
        }
        let buckets = raw.assumingMemoryBound(to: Int32.self)
        memset(buckets, 0xFF, byteSize)
        let mask = tableSize &- 1
        _ = TapeReader.populateKeyTable(
            base: bytes,
            entries: entries,
            objectIndex: objectIndex,
            endIndex: endIndex,
            buckets: buckets,
            mask: mask
        )
        return WideObjectTable(buckets: buckets, mask: mask)
    }

    // MARK: - RFC 6901 JSON Pointer

    func resolvePointer(_ pointer: String, from startIndex: Int) -> Int? {
        if pointer.isEmpty {
            return startIndex
        }
        return withExtendedLifetime(self) {
            var copy = pointer
            return copy.withUTF8 { utf8 in
                let total = utf8.count
                guard total > 0, utf8[0] == 0x2F, let ptrBase = utf8.baseAddress else {
                    return nil
                }
                var curIdx = startIndex
                var pos = 1
                while true {
                    var segEnd = pos
                    var hasTilde = false
                    while segEnd < total {
                        let b = ptrBase[segEnd]
                        if b == 0x2F { break }
                        if b == 0x7E { hasTilde = true }
                        segEnd &+= 1
                    }
                    let segLen = segEnd &- pos

                    switch entries[curIdx].tag {
                    case .object:
                        let resolved: Int?
                        if hasTilde {
                            resolved = resolveEscapedPointerKey(
                                inObject: curIdx,
                                rawBase: ptrBase.advanced(by: pos),
                                length: segLen
                            )
                        } else {
                            resolved = findValueIndex(
                                inObject: curIdx,
                                utf8Base: segLen > 0 ? ptrBase.advanced(by: pos) : nil,
                                length: segLen
                            )
                        }
                        guard let nextIdx = resolved else { return nil }
                        curIdx = nextIdx

                    case .array:
                        guard !hasTilde, segLen > 0,
                              let arrayOffset = Self.parseRFC6901ArrayIndex(ptrBase.advanced(by: pos), length: segLen),
                              let nextIdx = elementIndex(inArray: curIdx, at: arrayOffset) else {
                            return nil
                        }
                        curIdx = nextIdx

                    case .null, .boolFalse, .boolTrue, .number, .string:
                        return nil
                    }

                    if segEnd == total {
                        return curIdx
                    }
                    pos = segEnd &+ 1
                }
            }
        }
    }

    private func resolveEscapedPointerKey(
        inObject objectIndex: Int,
        rawBase: UnsafePointer<UInt8>,
        length: Int
    ) -> Int? {
        withUnsafeTemporaryAllocation(of: UInt8.self, capacity: max(1, length)) { buf in
            let dst = buf.baseAddress!
            var outLen = 0
            var p = 0
            while p < length {
                let b = rawBase[p]
                if b == 0x7E {
                    guard p &+ 1 < length else { return nil }
                    let next = rawBase[p &+ 1]
                    if next == 0x30 {
                        dst[outLen] = 0x7E // '~'
                    } else if next == 0x31 {
                        dst[outLen] = 0x2F // '/'
                    } else {
                        return nil
                    }
                    outLen &+= 1
                    p &+= 2
                } else {
                    dst[outLen] = b
                    outLen &+= 1
                    p &+= 1
                }
            }
            return findValueIndex(
                inObject: objectIndex,
                utf8Base: outLen > 0 ? dst : nil,
                length: outLen
            )
        }
    }

    private static func parseRFC6901ArrayIndex(_ ptr: UnsafePointer<UInt8>, length: Int) -> Int? {
        if length == 1 {
            let d = ptr[0] &- 0x30
            return d <= 9 ? Int(d) : nil
        }
        let firstDigit = ptr[0] &- 0x30
        // RFC 6901 §4: leading zeros are disallowed for multi-digit array indices.
        guard firstDigit >= 1 && firstDigit <= 9 else { return nil }
        var acc = Int(firstDigit)
        var p = 1
        while p < length {
            let d = ptr[p] &- 0x30
            guard d <= 9 else { return nil }
            let (m1, o1) = acc.multipliedReportingOverflow(by: 10)
            let (m2, o2) = m1.addingReportingOverflow(Int(d))
            if o1 || o2 { return nil }
            acc = m2
            p &+= 1
        }
        return acc
    }
}
