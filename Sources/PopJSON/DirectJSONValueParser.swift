#if canImport(Darwin)
public import Darwin
#elseif canImport(Glibc)
public import Glibc
#elseif canImport(Musl)
public import Musl
#elseif canImport(Android)
public import Android
#elseif canImport(ucrt)
public import ucrt
#endif
#if canImport(FoundationEssentials)
public import FoundationEssentials
#else
public import Foundation
#endif

/// Errors thrown by PopJSON's direct UTF-8 JSON parser and writer.
public enum DirectJSONError: Error, Sendable, Equatable {
    case emptyInput
    case invalidUTF8
    case unexpectedByte(offset: Int)
    case unexpectedEndOfInput
    case invalidLiteral(offset: Int)
    case invalidNumber(offset: Int)
    case invalidEscape(offset: Int)
    case unescapedControlCharacter(offset: Int)
    case depthLimitExceeded
    case trailingGarbage(offset: Int)
    case typeMismatch(expected: String)
}

/// Compile-time specialized JSON tree target parsed directly from UTF-8 bytes
/// without routing through `Foundation.JSONDecoder` or throwing trial-and-error
/// `DecodingError`s.
///
/// Conforming types (such as `JSONValue` or custom domain AST enums) inherit
/// specialized `decodeDirect` and `decodeDirectLines` entrypoints via the
/// protocol extension below.
public protocol DirectJSONTree {
    static func directJSONNull() -> Self
    static func directJSONBool(_ value: Bool) -> Self
    static func directJSONInteger(_ value: Int64) -> Self
    static func directJSONDouble(_ value: Double) -> Self
    static func directJSONString(_ value: String) -> Self
    static func directJSONArray(_ values: [Self]) -> Self
    static func directJSONObject(_ values: [String: Self]) -> Self
}

extension DirectJSONTree {
    @inlinable
    public static func decodeDirect(from data: Data) throws -> Self {
        try DirectJSONParser.parse(Self.self, from: data)
    }

    @inlinable
    public static func decodeDirect(from bytes: UnsafeRawBufferPointer) throws -> Self {
        try DirectJSONParser.parse(Self.self, from: bytes)
    }

    @inlinable
    public static func decodeDirect(fromUTF8 string: String) throws -> Self {
        try DirectJSONParser.parse(Self.self, fromUTF8: string)
    }

    @inlinable
    public static func decodeDirectLines(
        from data: Data,
        ignoreUnterminatedLastLine: Bool = false,
        stripTrailingCR: Bool = true,
        objectsOnly: Bool = false
    ) -> [Self] {
        DirectJSONParser.parseLines(
            Self.self,
            from: data,
            ignoreUnterminatedLastLine: ignoreUnterminatedLastLine,
            stripTrailingCR: stripTrailingCR,
            objectsOnly: objectsOnly
        )
    }
}

/// Reusable escape-decoding scratch buffer that callers can pass across
/// multiple `DirectJSONParser` invocations (such as JSONL line loops) to avoid
/// per-line heap allocations.
public struct DirectJSONScratch {
    @usableFromInline var bytes: [UInt8] = []
    public init() {}
}

/// Non-allocating key token returned by `DirectJSONParser.readKeySlice()`.
/// Plain unescaped keys store raw byte offsets into the input buffer; escaped
/// keys fall back to a decoded `String`.
public struct DirectJSONKeySlice {
    @usableFromInline let start: Int
    @usableFromInline let end: Int
    @usableFromInline let escaped: String?

    @inlinable @inline(__always)
    public init(start: Int, end: Int) {
        self.start = start
        self.end = end
        self.escaped = nil
    }

    @inlinable @inline(__always)
    public init(escaped: String) {
        self.start = 0
        self.end = 0
        self.escaped = escaped
    }

    /// Byte length of the key in UTF-8.
    @inlinable @inline(__always)
    public var utf8Count: Int {
        if let escaped {
            return escaped.utf8.count
        }
        return end &- start
    }
}

/// Zero-copy UTF-8 JSONL line iterator using `memchr` on contiguous byte buffers.
public enum DirectJSONLines {
    /// Iterates non-empty lines in `data` as non-owning `UnsafeRawBufferPointer`
    /// slices without copying per-line `Data` objects.
    @inlinable
    public static func forEachLine(
        in data: Data,
        ignoreUnterminatedLastLine: Bool = false,
        stripTrailingCR: Bool = true,
        _ body: (UnsafeRawBufferPointer) throws -> Void
    ) rethrows {
        try data.withUnsafeBytes { bytes in
            try forEachLine(
                in: bytes,
                ignoreUnterminatedLastLine: ignoreUnterminatedLastLine,
                stripTrailingCR: stripTrailingCR,
                body
            )
        }
    }

    @inlinable
    public static func forEachLine(
        in bytes: UnsafeRawBufferPointer,
        ignoreUnterminatedLastLine: Bool = false,
        stripTrailingCR: Bool = true,
        _ body: (UnsafeRawBufferPointer) throws -> Void
    ) rethrows {
        guard !bytes.isEmpty, let rawBase = bytes.baseAddress else { return }
        let ptr = rawBase.assumingMemoryBound(to: UInt8.self)
        let count = bytes.count
        var cursor = 0

        while cursor < count {
            let start = cursor
            let endRaw: Int
            if let newline = memchr(rawBase.advanced(by: cursor), 0x0A, count - cursor) {
                endRaw = rawBase.distance(to: newline)
                cursor = endRaw + 1
            } else {
                if ignoreUnterminatedLastLine {
                    break
                }
                endRaw = count
                cursor = count
            }

            var end = endRaw
            if stripTrailingCR, end > start, ptr[end - 1] == 0x0D {
                end &-= 1
            }
            guard end > start else { continue }

            let lineSlice = UnsafeRawBufferPointer(
                start: rawBase.advanced(by: start),
                count: end - start
            )
            try body(lineSlice)
        }
    }
}

/// Portable, zero-dependency, single-pass RFC 8259 UTF-8 JSON parser.
///
/// Uses first-byte dispatch, SWAR `UInt64` string scanning, exact fast-path integer
/// and floating-point parsing, strict UTF-8 validation, and reusable scratch
/// space for escaped strings. Marked `@inlinable` across `DirectJSONTree`
/// entrypoints so cross-module tree types compile down to fully specialized
/// non-generic machine code.
public struct DirectJSONParser {
    public static let defaultMaxDepth = 512

    @usableFromInline
    static let exactPow10: (
        Double, Double, Double, Double, Double, Double, Double, Double,
        Double, Double, Double, Double, Double, Double, Double, Double,
        Double, Double, Double, Double, Double, Double, Double
    ) = (
        1e0, 1e1, 1e2, 1e3, 1e4, 1e5, 1e6, 1e7,
        1e8, 1e9, 1e10, 1e11, 1e12, 1e13, 1e14, 1e15,
        1e16, 1e17, 1e18, 1e19, 1e20, 1e21, 1e22
    )

    @usableFromInline let rawBase: UnsafeRawPointer
    @usableFromInline let bytes: UnsafePointer<UInt8>
    @usableFromInline let count: Int
    @usableFromInline let maxDepth: Int
    @usableFromInline var firstKeyWins: Bool = false
    @usableFromInline var cursor: Int = 0
    @usableFromInline var scratch: [UInt8] = []

    @usableFromInline
    init(rawBase: UnsafeRawPointer, count: Int, maxDepth: Int) {
        self.rawBase = rawBase
        self.bytes = rawBase.assumingMemoryBound(to: UInt8.self)
        self.count = count
        self.maxDepth = maxDepth
    }

    // MARK: - Entrypoints

    @inlinable
    public static func parse<Tree: DirectJSONTree>(
        _ tree: Tree.Type,
        from data: Data,
        maxDepth: Int = defaultMaxDepth
    ) throws -> Tree {
        try data.withUnsafeBytes { bytes in
            try parse(tree, from: bytes, maxDepth: maxDepth)
        }
    }

    @inlinable
    public static func parse<Tree: DirectJSONTree>(
        _ tree: Tree.Type,
        fromUTF8 string: String,
        maxDepth: Int = defaultMaxDepth
    ) throws -> Tree {
        var copy = string
        return try copy.withUTF8 { buffer in
            try parse(tree, from: UnsafeRawBufferPointer(buffer), maxDepth: maxDepth)
        }
    }

    @inlinable
    public static func parse<Tree: DirectJSONTree>(
        _ tree: Tree.Type,
        from buffer: UnsafeRawBufferPointer,
        maxDepth: Int = defaultMaxDepth
    ) throws -> Tree {
        try withRootParser(from: buffer, maxDepth: maxDepth) { parser in
            try parser.parseValue(tree, depth: 0)
        }
    }

    @inlinable
    public static func parseArray<Tree: DirectJSONTree>(
        _ tree: Tree.Type,
        from data: Data,
        maxDepth: Int = defaultMaxDepth
    ) throws -> [Tree] {
        try data.withUnsafeBytes { bytes in
            try parseArray(tree, from: bytes, maxDepth: maxDepth)
        }
    }

    @inlinable
    public static func parseArray<Tree: DirectJSONTree>(
        _ tree: Tree.Type,
        from buffer: UnsafeRawBufferPointer,
        maxDepth: Int = defaultMaxDepth
    ) throws -> [Tree] {
        try withRootParser(from: buffer, maxDepth: maxDepth) { parser in
            guard parser.bytes[parser.cursor] == 0x5B else {
                throw DirectJSONError.typeMismatch(expected: "array")
            }
            return try parser.parseArrayElements(tree, depth: 0)
        }
    }

    @inlinable
    public static func parseObject<Tree: DirectJSONTree>(
        _ tree: Tree.Type,
        from data: Data,
        maxDepth: Int = defaultMaxDepth
    ) throws -> [String: Tree] {
        try data.withUnsafeBytes { bytes in
            try parseObject(tree, from: bytes, maxDepth: maxDepth)
        }
    }

    @inlinable
    public static func parseObject<Tree: DirectJSONTree>(
        _ tree: Tree.Type,
        from buffer: UnsafeRawBufferPointer,
        maxDepth: Int = defaultMaxDepth
    ) throws -> [String: Tree] {
        try withRootParser(from: buffer, maxDepth: maxDepth) { parser in
            guard parser.bytes[parser.cursor] == 0x7B else {
                throw DirectJSONError.typeMismatch(expected: "object")
            }
            return try parser.parseObjectMembers(tree, depth: 0)
        }
    }

    @usableFromInline
    static func parseFirstKeyWins<Tree: DirectJSONTree>(
        _ tree: Tree.Type,
        from data: Data,
        maxDepth: Int = defaultMaxDepth
    ) throws -> Tree {
        try data.withUnsafeBytes { bytes in
            try withRootParser(from: bytes, maxDepth: maxDepth) { parser in
                parser.firstKeyWins = true
                return try parser.parseValue(tree, depth: 0)
            }
        }
    }

    @usableFromInline
    static func parseArrayFirstKeyWins<Tree: DirectJSONTree>(
        _ tree: Tree.Type,
        from data: Data,
        maxDepth: Int = defaultMaxDepth
    ) throws -> [Tree] {
        try data.withUnsafeBytes { bytes in
            try withRootParser(from: bytes, maxDepth: maxDepth) { parser in
                guard parser.bytes[parser.cursor] == 0x5B else {
                    throw DirectJSONError.typeMismatch(expected: "array")
                }
                parser.firstKeyWins = true
                return try parser.parseArrayElements(tree, depth: 0)
            }
        }
    }

    @usableFromInline
    static func parseObjectFirstKeyWins<Tree: DirectJSONTree>(
        _ tree: Tree.Type,
        from data: Data,
        maxDepth: Int = defaultMaxDepth
    ) throws -> [String: Tree] {
        try data.withUnsafeBytes { bytes in
            try withRootParser(from: bytes, maxDepth: maxDepth) { parser in
                guard parser.bytes[parser.cursor] == 0x7B else {
                    throw DirectJSONError.typeMismatch(expected: "object")
                }
                parser.firstKeyWins = true
                return try parser.parseObjectMembers(tree, depth: 0)
            }
        }
    }

    /// Parses every non-empty JSONL line in `data` directly from non-owning
    /// UTF-8 slices while reusing a single escape-decoding scratch buffer across
    /// all lines. Malformed lines are skipped (matching lenient JSONL readers).
    @inlinable
    public static func parseLines<Tree: DirectJSONTree>(
        _ tree: Tree.Type,
        from data: Data,
        ignoreUnterminatedLastLine: Bool = false,
        stripTrailingCR: Bool = true,
        objectsOnly: Bool = false,
        maxDepth: Int = defaultMaxDepth
    ) -> [Tree] {
        var scratch: [UInt8] = []
        var results: [Tree] = []
        DirectJSONLines.forEachLine(
            in: data,
            ignoreUnterminatedLastLine: ignoreUnterminatedLastLine,
            stripTrailingCR: stripTrailingCR
        ) { slice in
            guard !slice.isEmpty, let base = slice.baseAddress else { return }
            var parser = DirectJSONParser(rawBase: base, count: slice.count, maxDepth: maxDepth)
            swap(&parser.scratch, &scratch)
            defer { swap(&parser.scratch, &scratch) }
            parser.skipWhitespace()
            guard parser.cursor < parser.count else { return }
            if objectsOnly, parser.bytes[parser.cursor] != 0x7B {
                return
            }
            guard let value = try? parser.parseValue(tree, depth: 0) else { return }
            parser.skipWhitespace()
            guard parser.cursor == parser.count else { return }
            results.append(value)
        }
        return results
    }

    @inlinable
    @inline(__always)
    public static func withRootParser<Result>(
        from buffer: UnsafeRawBufferPointer,
        maxDepth: Int = defaultMaxDepth,
        scratch: inout DirectJSONScratch,
        _ body: (inout DirectJSONParser) throws -> Result
    ) throws -> Result {
        guard !buffer.isEmpty, let base = buffer.baseAddress else {
            throw DirectJSONError.emptyInput
        }
        var parser = DirectJSONParser(rawBase: base, count: buffer.count, maxDepth: maxDepth)
        swap(&parser.scratch, &scratch.bytes)
        defer { swap(&parser.scratch, &scratch.bytes) }
        parser.skipWhitespace()
        guard parser.cursor < parser.count else {
            throw DirectJSONError.emptyInput
        }
        let result = try body(&parser)
        parser.skipWhitespace()
        guard parser.cursor == parser.count else {
            throw DirectJSONError.trailingGarbage(offset: parser.cursor)
        }
        return result
    }

    @inlinable
    @inline(__always)
    public static func withRootParser<Result>(
        from buffer: UnsafeRawBufferPointer,
        maxDepth: Int,
        _ body: (inout DirectJSONParser) throws -> Result
    ) throws -> Result {
        var scratch = DirectJSONScratch()
        return try withRootParser(from: buffer, maxDepth: maxDepth, scratch: &scratch, body)
    }

    // MARK: - Low-Level Typed Cursor Primitives

    /// Current byte offset in the input buffer (for save/rewind on out-of-order discriminators).
    @inlinable @inline(__always)
    public var currentOffset: Int { cursor }

    /// Rewinds the parser to a previously captured offset.
    @inlinable @inline(__always)
    public mutating func seek(to offset: Int) {
        precondition(offset >= 0 && offset <= count, "DirectJSONParser.seek offset out of bounds")
        cursor = offset
    }

    /// Peeks the next byte without advancing, or `nil` at EOF.
    @inlinable @inline(__always)
    public func peekByte() -> UInt8? {
        cursor < count ? bytes[cursor] : nil
    }

    /// Consumes `null` and returns `true` if the next token is `null`; otherwise
    /// leaves `cursor` unchanged and returns `false`.
    @inlinable @inline(__always)
    public mutating func tryConsumeNull() throws -> Bool {
        guard cursor < count, bytes[cursor] == 0x6E else { return false }
        try expectNull()
        return true
    }

    @inlinable @inline(__always)
    public mutating func readString() throws -> String {
        guard cursor < count, bytes[cursor] == 0x22 else {
            throw DirectJSONError.typeMismatch(expected: "string")
        }
        let saved = cursor
        do {
            return try parseString()
        } catch {
            cursor = saved
            throw error
        }
    }

    @inlinable @inline(__always)
    public mutating func readOptionalString() throws -> String? {
        if try tryConsumeNull() { return nil }
        return try readString()
    }

    @inlinable @inline(__always)
    public mutating func readBool() throws -> Bool {
        guard cursor < count else { throw DirectJSONError.unexpectedEndOfInput }
        switch bytes[cursor] {
        case 0x74:
            try expectTrue()
            return true
        case 0x66:
            try expectFalse()
            return false
        default:
            throw DirectJSONError.typeMismatch(expected: "bool")
        }
    }

    @inlinable @inline(__always)
    public mutating func readOptionalBool() throws -> Bool? {
        if try tryConsumeNull() { return nil }
        return try readBool()
    }

    /// Reads an exact `Int64` integer token (rejecting floats/overflows).
    /// On error, `cursor` is left unchanged at the start of the token.
    public mutating func readInt64() throws -> Int64 {
        guard cursor < count else { throw DirectJSONError.unexpectedEndOfInput }
        let start = cursor
        var pos = start
        let isNegative: Bool
        if bytes[pos] == 0x2D {
            isNegative = true
            pos &+= 1
            guard pos < count else { throw DirectJSONError.invalidNumber(offset: start) }
        } else {
            isNegative = false
        }

        var magnitude: UInt64 = 0
        var digits = 0
        let firstDigit = bytes[pos]
        if firstDigit == 0x30 {
            pos &+= 1
            if pos < count, bytes[pos] >= 0x30, bytes[pos] <= 0x39 {
                throw DirectJSONError.invalidNumber(offset: start)
            }
        } else if firstDigit >= 0x31 && firstDigit <= 0x39 {
            magnitude = UInt64(firstDigit &- 0x30)
            digits = 1
            pos &+= 1
            while pos < count {
                let d = bytes[pos] &- 0x30
                if d > 9 { break }
                guard digits < 19 else {
                    throw DirectJSONError.typeMismatch(expected: "Int64")
                }
                magnitude = magnitude &* 10 &+ UInt64(d)
                digits &+= 1
                pos &+= 1
            }
        } else {
            throw DirectJSONError.typeMismatch(expected: "Int64")
        }

        if pos < count {
            let next = bytes[pos]
            if next == 0x2E || next == 0x65 || next == 0x45 {
                throw DirectJSONError.typeMismatch(expected: "Int64")
            }
        }

        if isNegative {
            if magnitude == 0 {
                cursor = pos
                return 0
            }
            if magnitude <= UInt64(Int64.max) {
                cursor = pos
                return -Int64(magnitude)
            }
            if magnitude == UInt64(Int64.max) &+ 1 {
                cursor = pos
                return Int64.min
            }
            throw DirectJSONError.typeMismatch(expected: "Int64")
        }
        guard magnitude <= UInt64(Int64.max) else {
            throw DirectJSONError.typeMismatch(expected: "Int64")
        }
        cursor = pos
        return Int64(magnitude)
    }

    @inlinable @inline(__always)
    public mutating func readOptionalInt64() throws -> Int64? {
        if try tryConsumeNull() { return nil }
        return try readInt64()
    }

    @inlinable @inline(__always)
    public mutating func readInt() throws -> Int {
        let saved = cursor
        let value = try readInt64()
        guard let converted = Int(exactly: value) else {
            cursor = saved
            throw DirectJSONError.typeMismatch(expected: "Int")
        }
        return converted
    }

    @inlinable @inline(__always)
    public mutating func readOptionalInt() throws -> Int? {
        if try tryConsumeNull() { return nil }
        return try readInt()
    }

    @inlinable @inline(__always)
    public mutating func readDouble() throws -> Double {
        guard cursor < count else { throw DirectJSONError.unexpectedEndOfInput }
        let b = bytes[cursor]
        guard b == 0x2D || (b >= 0x30 && b <= 0x39) else {
            throw DirectJSONError.typeMismatch(expected: "Double")
        }
        let saved = cursor
        do {
            return try parseDoubleDirect()
        } catch {
            cursor = saved
            throw error
        }
    }

    @inlinable @inline(__always)
    public mutating func readJSONValue(depth: Int) throws -> JSONValue {
        try parseValue(JSONValue.self, depth: depth)
    }

    @inlinable @inline(__always)
    public mutating func readOptionalJSONValue(depth: Int) throws -> JSONValue? {
        if try tryConsumeNull() { return nil }
        return try parseValue(JSONValue.self, depth: depth)
    }

    @inlinable @inline(__always)
    public mutating func readJSONObject(depth: Int) throws -> [String: JSONValue] {
        guard cursor < count, bytes[cursor] == 0x7B else {
            throw DirectJSONError.typeMismatch(expected: "object")
        }
        return try parseObjectMembers(JSONValue.self, depth: depth)
    }

    @inlinable
    public mutating func readStringArray(depth: Int) throws -> [String] {
        var result: [String] = []
        try forEachArrayElement(depth: depth) { parser in
            result.append(try parser.readString())
        }
        return result
    }

    /// Reads an object key string without allocating a `String` when unescaped.
    public mutating func readKeySlice() throws -> DirectJSONKeySlice {
        guard cursor < count, bytes[cursor] == 0x22 else {
            throw DirectJSONError.unexpectedByte(offset: cursor)
        }
        cursor &+= 1
        let start = cursor
        while cursor < count {
            skipPlainASCII8()
            while cursor < count {
                let b = bytes[cursor]
                if b == 0x22 {
                    let end = cursor
                    cursor &+= 1
                    return DirectJSONKeySlice(start: start, end: end)
                }
                if b == 0x5C {
                    return DirectJSONKeySlice(escaped: try parseEscapedString(contentStart: start))
                }
                if b < 0x20 {
                    throw DirectJSONError.unescapedControlCharacter(offset: cursor)
                }
                if b >= 0x80 {
                    try advanceValidatedUTF8Run()
                    if cursor < count && bytes[cursor] == 0x22 {
                        continue
                    }
                    break
                }
                cursor &+= 1
            }
        }
        throw DirectJSONError.unexpectedEndOfInput
    }

    /// Compares a key slice against an ASCII `StaticString` with zero heap allocations.
    @inlinable @inline(__always)
    public func key(_ slice: DirectJSONKeySlice, equals literal: StaticString) -> Bool {
        let literalCount = literal.utf8CodeUnitCount
        if let escaped = slice.escaped {
            return literal.withUTF8Buffer { pattern in
                var copy = escaped
                return copy.withUTF8 { utf8 in
                    utf8.count == literalCount &&
                        (literalCount == 0 || memcmp(utf8.baseAddress!, pattern.baseAddress!, literalCount) == 0)
                }
            }
        }
        guard (slice.end &- slice.start) == literalCount else { return false }
        if literalCount == 0 { return true }
        return literal.withUTF8Buffer { pattern in
            memcmp(bytes.advanced(by: slice.start), pattern.baseAddress!, literalCount) == 0
        }
    }

    /// Iterates every member of the JSON object at `cursor`, invoking `body`
    /// positioned at each member's value after `:` and whitespace.
    @inlinable
    public mutating func forEachObjectMember(
        depth: Int,
        _ body: (inout DirectJSONParser, DirectJSONKeySlice) throws -> Void
    ) throws {
        let nextDepth = depth &+ 1
        guard nextDepth <= maxDepth else {
            throw DirectJSONError.depthLimitExceeded
        }
        guard cursor < count, bytes[cursor] == 0x7B else {
            throw DirectJSONError.typeMismatch(expected: "object")
        }
        cursor &+= 1
        skipWhitespace()
        guard cursor < count else {
            throw DirectJSONError.unexpectedEndOfInput
        }
        if bytes[cursor] == 0x7D {
            cursor &+= 1
            return
        }

        while true {
            let key = try readKeySlice()
            skipWhitespace()
            guard cursor < count else { throw DirectJSONError.unexpectedEndOfInput }
            guard bytes[cursor] == 0x3A else { throw DirectJSONError.unexpectedByte(offset: cursor) }
            cursor &+= 1
            skipWhitespace()

            try body(&self, key)

            skipWhitespace()
            guard cursor < count else { throw DirectJSONError.unexpectedEndOfInput }
            let delim = bytes[cursor]
            if delim == 0x2C {
                cursor &+= 1
                skipWhitespace()
                continue
            }
            if delim == 0x7D {
                cursor &+= 1
                return
            }
            throw DirectJSONError.unexpectedByte(offset: cursor)
        }
    }

    /// Iterates every element of the JSON array at `cursor`, invoking `body`
    /// positioned at each element's first byte.
    @inlinable
    public mutating func forEachArrayElement(
        depth: Int,
        _ body: (inout DirectJSONParser) throws -> Void
    ) throws {
        let nextDepth = depth &+ 1
        guard nextDepth <= maxDepth else {
            throw DirectJSONError.depthLimitExceeded
        }
        guard cursor < count, bytes[cursor] == 0x5B else {
            throw DirectJSONError.typeMismatch(expected: "array")
        }
        cursor &+= 1
        skipWhitespace()
        guard cursor < count else {
            throw DirectJSONError.unexpectedEndOfInput
        }
        if bytes[cursor] == 0x5D {
            cursor &+= 1
            return
        }

        while true {
            try body(&self)

            skipWhitespace()
            guard cursor < count else { throw DirectJSONError.unexpectedEndOfInput }
            let delim = bytes[cursor]
            if delim == 0x2C {
                cursor &+= 1
                skipWhitespace()
                continue
            }
            if delim == 0x5D {
                cursor &+= 1
                return
            }
            throw DirectJSONError.unexpectedByte(offset: cursor)
        }
    }

    /// Skips any valid RFC 8259 JSON value while validating syntax, UTF-8, and depth.
    public mutating func skipValue(depth: Int) throws {
        guard depth <= maxDepth else {
            throw DirectJSONError.depthLimitExceeded
        }
        guard cursor < count else {
            throw DirectJSONError.unexpectedEndOfInput
        }
        switch bytes[cursor] {
        case 0x22:
            try skipString()
        case 0x7B:
            try forEachObjectMember(depth: depth) { parser, _ in
                try parser.skipValue(depth: depth &+ 1)
            }
        case 0x5B:
            try forEachArrayElement(depth: depth) { parser in
                try parser.skipValue(depth: depth &+ 1)
            }
        case 0x74:
            try expectTrue()
        case 0x66:
            try expectFalse()
        case 0x6E:
            try expectNull()
        case 0x2D, 0x30...0x39:
            try skipNumber()
        default:
            throw DirectJSONError.unexpectedByte(offset: cursor)
        }
    }

    private mutating func skipString() throws {
        cursor &+= 1 // skip '"'
        while cursor < count {
            skipPlainASCII8()
            while cursor < count {
                let b = bytes[cursor]
                if b == 0x22 {
                    cursor &+= 1
                    return
                }
                if b == 0x5C {
                    try JSONByteScanner.validateEscape(bytes: bytes, count: count, cursor: &cursor)
                    break
                }
                if b < 0x20 {
                    throw DirectJSONError.unescapedControlCharacter(offset: cursor)
                }
                if b >= 0x80 {
                    try advanceValidatedUTF8Run()
                    if cursor < count && bytes[cursor] == 0x22 {
                        continue
                    }
                    break
                }
                cursor &+= 1
            }
        }
        throw DirectJSONError.unexpectedEndOfInput
    }

    private mutating func skipNumber() throws {
        _ = try JSONByteScanner.scanNumber(bytes: bytes, count: count, cursor: &cursor)
    }

    // MARK: - Recursive Descent Core

    @inlinable
    @inline(__always)
    public mutating func skipWhitespace() {
        guard cursor < count, bytes[cursor] <= 0x20 else { return }
        while cursor < count {
            let b = bytes[cursor]
            if b == 0x20 || b == 0x0A || b == 0x0D || b == 0x09 {
                cursor &+= 1
            } else {
                return
            }
        }
    }

    @inlinable
    mutating func parseValue<Tree: DirectJSONTree>(
        _ tree: Tree.Type,
        depth: Int
    ) throws -> Tree {
        guard cursor < count else {
            throw DirectJSONError.unexpectedEndOfInput
        }
        switch bytes[cursor] {
        case 0x22: // '"'
            return tree.directJSONString(try parseString())
        case 0x7B: // '{'
            return tree.directJSONObject(try parseObjectMembers(tree, depth: depth))
        case 0x5B: // '['
            return tree.directJSONArray(try parseArrayElements(tree, depth: depth))
        case 0x74: // 't'
            try expectTrue()
            return tree.directJSONBool(true)
        case 0x66: // 'f'
            try expectFalse()
            return tree.directJSONBool(false)
        case 0x6E: // 'n'
            try expectNull()
            return tree.directJSONNull()
        case 0x2D, 0x30...0x39: // '-', '0'...'9'
            return try parseNumber(tree)
        default:
            throw DirectJSONError.unexpectedByte(offset: cursor)
        }
    }

    @inlinable
    mutating func parseObjectMembers<Tree: DirectJSONTree>(
        _ tree: Tree.Type,
        depth: Int
    ) throws -> [String: Tree] {
        let nextDepth = depth &+ 1
        guard nextDepth <= maxDepth else {
            throw DirectJSONError.depthLimitExceeded
        }
        cursor &+= 1 // skip '{'
        skipWhitespace()
        guard cursor < count else {
            throw DirectJSONError.unexpectedEndOfInput
        }
        if bytes[cursor] == 0x7D { // '}'
            cursor &+= 1
            return [:]
        }

        var dict: [String: Tree] = [:]
        dict.reserveCapacity(4)

        while true {
            guard cursor < count else {
                throw DirectJSONError.unexpectedEndOfInput
            }
            guard bytes[cursor] == 0x22 else {
                throw DirectJSONError.unexpectedByte(offset: cursor)
            }
            let key = try parseString()

            skipWhitespace()
            guard cursor < count else {
                throw DirectJSONError.unexpectedEndOfInput
            }
            guard bytes[cursor] == 0x3A else { // ':'
                throw DirectJSONError.unexpectedByte(offset: cursor)
            }
            cursor &+= 1
            skipWhitespace()

            let value = try parseValue(tree, depth: nextDepth)
            if firstKeyWins {
                if let existing = dict.updateValue(value, forKey: key) {
                    dict[key] = existing
                }
            } else {
                dict[key] = value
            }

            skipWhitespace()
            guard cursor < count else {
                throw DirectJSONError.unexpectedEndOfInput
            }
            let delim = bytes[cursor]
            if delim == 0x2C { // ','
                cursor &+= 1
                skipWhitespace()
                continue
            }
            if delim == 0x7D { // '}'
                cursor &+= 1
                return dict
            }
            throw DirectJSONError.unexpectedByte(offset: cursor)
        }
    }

    @inlinable
    mutating func parseArrayElements<Tree: DirectJSONTree>(
        _ tree: Tree.Type,
        depth: Int
    ) throws -> [Tree] {
        let nextDepth = depth &+ 1
        guard nextDepth <= maxDepth else {
            throw DirectJSONError.depthLimitExceeded
        }
        cursor &+= 1 // skip '['
        skipWhitespace()
        guard cursor < count else {
            throw DirectJSONError.unexpectedEndOfInput
        }
        if bytes[cursor] == 0x5D { // ']'
            cursor &+= 1
            return []
        }

        var array: [Tree] = []
        array.reserveCapacity(4)

        while true {
            array.append(try parseValue(tree, depth: nextDepth))

            skipWhitespace()
            guard cursor < count else {
                throw DirectJSONError.unexpectedEndOfInput
            }
            let delim = bytes[cursor]
            if delim == 0x2C { // ','
                cursor &+= 1
                skipWhitespace()
                continue
            }
            if delim == 0x5D { // ']'
                cursor &+= 1
                return array
            }
            throw DirectJSONError.unexpectedByte(offset: cursor)
        }
    }

    // MARK: - Literals

    @inlinable
    @inline(__always)
    mutating func expectTrue() throws {
        guard cursor + 4 <= count,
              bytes[cursor &+ 1] == 0x72,
              bytes[cursor &+ 2] == 0x75,
              bytes[cursor &+ 3] == 0x65 else {
            throw DirectJSONError.invalidLiteral(offset: cursor)
        }
        cursor &+= 4
    }

    @inlinable
    @inline(__always)
    mutating func expectFalse() throws {
        guard cursor + 5 <= count,
              bytes[cursor &+ 1] == 0x61,
              bytes[cursor &+ 2] == 0x6C,
              bytes[cursor &+ 3] == 0x73,
              bytes[cursor &+ 4] == 0x65 else {
            throw DirectJSONError.invalidLiteral(offset: cursor)
        }
        cursor &+= 5
    }

    @inlinable
    @inline(__always)
    mutating func expectNull() throws {
        guard cursor + 4 <= count,
              bytes[cursor &+ 1] == 0x75,
              bytes[cursor &+ 2] == 0x6C,
              bytes[cursor &+ 3] == 0x6C else {
            throw DirectJSONError.invalidLiteral(offset: cursor)
        }
        cursor &+= 4
    }

    // MARK: - Strings (SWAR UInt64 + Tight Scalar Tail + Strict UTF-8)

    @inline(__always)
    private mutating func skipPlainASCII8() {
        JSONByteScanner.skipPlainASCII8(bytes: bytes, count: count, cursor: &cursor)
    }

    @usableFromInline
    mutating func parseString() throws -> String {
        cursor &+= 1 // skip opening '"'
        let start = cursor

        while cursor < count {
            skipPlainASCII8()
            while cursor < count {
                let b = bytes[cursor]
                if b == 0x22 { // closing '"'
                    let length = cursor - start
                    cursor &+= 1
                    if length == 0 {
                        return ""
                    }
                    return String(
                        decoding: UnsafeBufferPointer(start: bytes.advanced(by: start), count: length),
                        as: UTF8.self
                    )
                }
                if b == 0x5C { // '\'
                    return try parseEscapedString(contentStart: start)
                }
                if b < 0x20 {
                    throw DirectJSONError.unescapedControlCharacter(offset: cursor)
                }
                if b >= 0x80 {
                    try advanceValidatedUTF8Run()
                    if cursor < count && bytes[cursor] == 0x22 {
                        continue
                    }
                    break
                }
                cursor &+= 1
            }
        }

        throw DirectJSONError.unexpectedEndOfInput
    }

    private mutating func parseEscapedString(contentStart: Int) throws -> String {
        scratch.removeAll(keepingCapacity: true)
        var chunkStart = contentStart

        while cursor < count {
            skipPlainASCII8()
            while cursor < count {
                let b = bytes[cursor]
                if b == 0x22 {
                    if cursor > chunkStart {
                        appendRawBytes(from: chunkStart, to: cursor)
                    }
                    cursor &+= 1
                    return String(decoding: scratch, as: UTF8.self)
                }
                if b == 0x5C {
                    if cursor > chunkStart {
                        appendRawBytes(from: chunkStart, to: cursor)
                    }
                    try decodeEscapeIntoScratch()
                    chunkStart = cursor
                    break
                }
                if b < 0x20 {
                    throw DirectJSONError.unescapedControlCharacter(offset: cursor)
                }
                if b >= 0x80 {
                    try advanceValidatedUTF8Run()
                    if cursor < count && bytes[cursor] == 0x22 {
                        continue
                    }
                    break
                }
                cursor &+= 1
            }
        }

        throw DirectJSONError.unexpectedEndOfInput
    }

    @inline(__always)
    private mutating func appendRawBytes(from start: Int, to end: Int) {
        let span = UnsafeBufferPointer(start: bytes.advanced(by: start), count: end - start)
        scratch.append(contentsOf: span)
    }

    private mutating func decodeEscapeIntoScratch() throws {
        let escapeStart = cursor
        cursor &+= 1 // skip '\'
        guard cursor < count else {
            throw DirectJSONError.invalidEscape(offset: escapeStart)
        }
        let esc = bytes[cursor]
        cursor &+= 1
        switch esc {
        case 0x22: scratch.append(0x22) // \"
        case 0x5C: scratch.append(0x5C) // \\
        case 0x2F: scratch.append(0x2F) // \/
        case 0x62: scratch.append(0x08) // \b
        case 0x66: scratch.append(0x0C) // \f
        case 0x6E: scratch.append(0x0A) // \n
        case 0x72: scratch.append(0x0D) // \r
        case 0x74: scratch.append(0x09) // \t
        case 0x75: // \uXXXX
            let unit = try parseHex4(errorOffset: escapeStart)
            if unit >= 0xD800 && unit <= 0xDBFF {
                guard cursor + 6 <= count,
                      bytes[cursor] == 0x5C,
                      bytes[cursor &+ 1] == 0x75 else {
                    throw DirectJSONError.invalidEscape(offset: escapeStart)
                }
                cursor &+= 2
                let low = try parseHex4(errorOffset: escapeStart)
                guard low >= 0xDC00 && low <= 0xDFFF else {
                    throw DirectJSONError.invalidEscape(offset: escapeStart)
                }
                let scalar = 0x10000 &+ ((unit &- 0xD800) << 10) &+ (low &- 0xDC00)
                appendUTF8Scalar(scalar)
            } else if unit >= 0xDC00 && unit <= 0xDFFF {
                throw DirectJSONError.invalidEscape(offset: escapeStart)
            } else {
                appendUTF8Scalar(unit)
            }
        default:
            throw DirectJSONError.invalidEscape(offset: escapeStart)
        }
    }

    @inline(__always)
    private mutating func parseHex4(errorOffset: Int) throws -> UInt32 {
        UInt32(try JSONByteScanner.parseValidatedHex4(
            bytes: bytes,
            count: count,
            cursor: &cursor,
            errorOffset: errorOffset
        ))
    }

    @inline(__always)
    private mutating func appendUTF8Scalar(_ scalar: UInt32) {
        if scalar < 0x80 {
            scratch.append(UInt8(scalar))
        } else if scalar < 0x800 {
            scratch.append(UInt8(0xC0 | (scalar >> 6)))
            scratch.append(UInt8(0x80 | (scalar & 0x3F)))
        } else if scalar < 0x10000 {
            scratch.append(UInt8(0xE0 | (scalar >> 12)))
            scratch.append(UInt8(0x80 | ((scalar >> 6) & 0x3F)))
            scratch.append(UInt8(0x80 | (scalar & 0x3F)))
        } else {
            scratch.append(UInt8(0xF0 | (scalar >> 18)))
            scratch.append(UInt8(0x80 | ((scalar >> 12) & 0x3F)))
            scratch.append(UInt8(0x80 | ((scalar >> 6) & 0x3F)))
            scratch.append(UInt8(0x80 | (scalar & 0x3F)))
        }
    }

    @inline(__always)
    private mutating func advanceValidatedUTF8Run() throws {
        try JSONByteScanner.validateUTF8Run(bytes: bytes, count: count, cursor: &cursor)
    }

    // MARK: - Numbers (Strict RFC 8259 + Fast Exact Int64 / Eisel-Lemire Double)

    @inlinable
    mutating func parseDoubleDirect() throws -> Double {
        let start = cursor
        let isNegative: Bool
        if bytes[cursor] == 0x2D {
            isNegative = true
            cursor &+= 1
            guard cursor < count else {
                throw DirectJSONError.invalidNumber(offset: start)
            }
        } else {
            isNegative = false
        }

        var mantissa: UInt64 = 0
        var sigDigits = 0
        var exp10 = 0
        var truncated = false

        let firstDigit = bytes[cursor]
        if firstDigit == 0x30 { // '0'
            cursor &+= 1
            if cursor < count, bytes[cursor] >= 0x30, bytes[cursor] <= 0x39 {
                throw DirectJSONError.invalidNumber(offset: start)
            }
        } else if firstDigit >= 0x31 && firstDigit <= 0x39 {
            mantissa = UInt64(firstDigit &- 0x30)
            sigDigits = 1
            cursor &+= 1
            while cursor < count {
                let d = bytes[cursor] &- 0x30
                if d > 9 { break }
                if sigDigits < 19 {
                    mantissa = mantissa &* 10 &+ UInt64(d)
                    sigDigits &+= 1
                } else {
                    if d != 0 { truncated = true }
                    exp10 &+= 1
                }
                cursor &+= 1
            }
        } else {
            throw DirectJSONError.invalidNumber(offset: start)
        }

        let nextByte: UInt8 = cursor < count ? bytes[cursor] : 0
        if nextByte != 0x2E && nextByte != 0x65 && nextByte != 0x45 {
            if !truncated && exp10 == 0 && sigDigits <= 15 {
                let v = Double(mantissa)
                return isNegative ? -v : v
            }
            if let fast = EiselLemire.parse(mantissa: mantissa, exp10: exp10, isNegative: isNegative, truncated: truncated) {
                return fast
            }
            return try parseExactDoubleFallback(start: start, end: cursor)
        }

        if cursor < count, bytes[cursor] == 0x2E { // '.'
            cursor &+= 1
            guard cursor < count, (bytes[cursor] &- 0x30) <= 9 else {
                throw DirectJSONError.invalidNumber(offset: start)
            }
            while cursor < count {
                let d = bytes[cursor] &- 0x30
                if d > 9 { break }
                if mantissa == 0 && d == 0 {
                    exp10 &-= 1
                } else if sigDigits < 19 {
                    mantissa = mantissa &* 10 &+ UInt64(d)
                    sigDigits &+= 1
                    exp10 &-= 1
                } else if d != 0 {
                    truncated = true
                }
                cursor &+= 1
            }
        }

        if cursor < count, bytes[cursor] == 0x65 || bytes[cursor] == 0x45 { // 'e' or 'E'
            cursor &+= 1
            var expNegative = false
            if cursor < count {
                if bytes[cursor] == 0x2D {
                    expNegative = true
                    cursor &+= 1
                } else if bytes[cursor] == 0x2B {
                    cursor &+= 1
                }
            }
            guard cursor < count, (bytes[cursor] &- 0x30) <= 9 else {
                throw DirectJSONError.invalidNumber(offset: start)
            }
            var parsedExp = 0
            var expOverflowed = false
            while cursor < count {
                let d = bytes[cursor] &- 0x30
                if d > 9 { break }
                if parsedExp < 100_000_000 {
                    parsedExp = parsedExp &* 10 &+ Int(d)
                } else {
                    expOverflowed = true
                }
                cursor &+= 1
            }
            let (combined, ov) = exp10.addingReportingOverflow(expNegative ? -parsedExp : parsedExp)
            if ov { expOverflowed = true } else { exp10 = combined }
            return try JSONByteScanner.finalizeDouble(
                bytes: bytes,
                start: start,
                end: cursor,
                mantissa: mantissa,
                sigDigits: sigDigits,
                exp10: exp10,
                isNegative: isNegative,
                truncated: truncated,
                expOverflowed: expOverflowed
            )
        }

        return try JSONByteScanner.finalizeDouble(
            bytes: bytes,
            start: start,
            end: cursor,
            mantissa: mantissa,
            sigDigits: sigDigits,
            exp10: exp10,
            isNegative: isNegative,
            truncated: truncated,
            expOverflowed: false
        )
    }

    @inlinable
    mutating func parseNumber<Tree: DirectJSONTree>(
        _ tree: Tree.Type
    ) throws -> Tree {
        let start = cursor
        let isNegative: Bool
        if bytes[cursor] == 0x2D {
            isNegative = true
            cursor &+= 1
            guard cursor < count else {
                throw DirectJSONError.invalidNumber(offset: start)
            }
        } else {
            isNegative = false
        }

        var mantissa: UInt64 = 0
        var sigDigits = 0
        var intOverflowed = false
        var exp10 = 0
        var truncated = false

        let firstDigit = bytes[cursor]
        if firstDigit == 0x30 { // '0'
            cursor &+= 1
            if cursor < count, bytes[cursor] >= 0x30, bytes[cursor] <= 0x39 {
                throw DirectJSONError.invalidNumber(offset: start)
            }
        } else if firstDigit >= 0x31 && firstDigit <= 0x39 {
            mantissa = UInt64(firstDigit &- 0x30)
            sigDigits = 1
            cursor &+= 1
            while cursor < count {
                let d = bytes[cursor] &- 0x30
                if d > 9 { break }
                if sigDigits < 19 {
                    mantissa = mantissa &* 10 &+ UInt64(d)
                    sigDigits &+= 1
                } else {
                    intOverflowed = true
                    if d != 0 { truncated = true }
                    exp10 &+= 1
                }
                cursor &+= 1
            }
        } else {
            throw DirectJSONError.invalidNumber(offset: start)
        }

        // Pure integer fast path (no '.' and no 'e'/'E').
        let nextByte: UInt8 = cursor < count ? bytes[cursor] : 0
        if nextByte != 0x2E && nextByte != 0x65 && nextByte != 0x45 {
            if !intOverflowed {
                if isNegative {
                    if mantissa == 0 {
                        return tree.directJSONDouble(-0.0)
                    }
                    if mantissa <= UInt64(Int64.max) {
                        return tree.directJSONInteger(-Int64(mantissa))
                    }
                    if mantissa == UInt64(Int64.max) &+ 1 {
                        return tree.directJSONInteger(Int64.min)
                    }
                } else if mantissa <= UInt64(Int64.max) {
                    return tree.directJSONInteger(Int64(mantissa))
                }
            }
            if let fast = EiselLemire.parse(mantissa: mantissa, exp10: exp10, isNegative: isNegative, truncated: truncated) {
                return tree.directJSONDouble(fast)
            }
            return tree.directJSONDouble(try parseExactDoubleFallback(start: start, end: cursor))
        }

        // Fractional / scientific float path.
        if cursor < count, bytes[cursor] == 0x2E { // '.'
            cursor &+= 1
            guard cursor < count, (bytes[cursor] &- 0x30) <= 9 else {
                throw DirectJSONError.invalidNumber(offset: start)
            }
            while cursor < count {
                let d = bytes[cursor] &- 0x30
                if d > 9 { break }
                if mantissa == 0 && d == 0 {
                    // Leading fractional zeros don't consume significant digits.
                    exp10 &-= 1
                } else if sigDigits < 19 {
                    mantissa = mantissa &* 10 &+ UInt64(d)
                    sigDigits &+= 1
                    exp10 &-= 1
                } else if d != 0 {
                    truncated = true
                }
                cursor &+= 1
            }
        }

        var expOverflowed = false
        if cursor < count, bytes[cursor] == 0x65 || bytes[cursor] == 0x45 { // 'e' or 'E'
            cursor &+= 1
            var expNegative = false
            if cursor < count {
                if bytes[cursor] == 0x2D {
                    expNegative = true
                    cursor &+= 1
                } else if bytes[cursor] == 0x2B {
                    cursor &+= 1
                }
            }
            guard cursor < count, (bytes[cursor] &- 0x30) <= 9 else {
                throw DirectJSONError.invalidNumber(offset: start)
            }
            var parsedExp = 0
            while cursor < count {
                let d = bytes[cursor] &- 0x30
                if d > 9 { break }
                if parsedExp < 100_000_000 {
                    parsedExp = parsedExp &* 10 &+ Int(d)
                } else {
                    expOverflowed = true
                }
                cursor &+= 1
            }
            let (combined, ov) = exp10.addingReportingOverflow(expNegative ? -parsedExp : parsedExp)
            if ov { expOverflowed = true } else { exp10 = combined }
        }

        return tree.directJSONDouble(try JSONByteScanner.finalizeDouble(
            bytes: bytes,
            start: start,
            end: cursor,
            mantissa: mantissa,
            sigDigits: sigDigits,
            exp10: exp10,
            isNegative: isNegative,
            truncated: truncated,
            expOverflowed: expOverflowed
        ))
    }

    @inlinable
    @inline(__always)
    static func powerOf10(_ exp: Int) -> Double {
        withUnsafeBytes(of: exactPow10) { raw in
            raw.assumingMemoryBound(to: Double.self)[exp]
        }
    }

    @usableFromInline
    func parseExactDoubleFallback(start: Int, end: Int) throws -> Double {
        try JSONByteScanner.parseExactDoubleFallback(bytes: bytes, start: start, end: end)
    }

}

// MARK: - JSONValue Direct Decoding

extension JSONValue: DirectJSONTree {
    @inlinable @inline(__always) public static func directJSONNull() -> JSONValue { .null }
    @inlinable @inline(__always) public static func directJSONBool(_ value: Bool) -> JSONValue { .bool(value) }
    @inlinable @inline(__always) public static func directJSONInteger(_ value: Int64) -> JSONValue { .number(Double(value)) }
    @inlinable @inline(__always) public static func directJSONDouble(_ value: Double) -> JSONValue { .number(value) }
    @inlinable @inline(__always) public static func directJSONString(_ value: String) -> JSONValue { .string(value) }
    @inlinable @inline(__always) public static func directJSONArray(_ values: [JSONValue]) -> JSONValue { .array(values) }
    @inlinable @inline(__always) public static func directJSONObject(_ values: [String: JSONValue]) -> JSONValue { .object(values) }
}

extension JSONValue {
    /// Decodes a `JSONValue` directly from UTF-8 JSON bytes without `JSONDecoder`.
    public static func decode(from data: Data) throws -> JSONValue {
        try DirectJSONParser.parse(JSONValue.self, from: data)
    }

    /// Decodes a `JSONValue` directly from a non-owning UTF-8 byte buffer.
    public static func decode(from bytes: UnsafeRawBufferPointer) throws -> JSONValue {
        try DirectJSONParser.parse(JSONValue.self, from: bytes)
    }

    /// Decodes a `JSONValue` directly from a UTF-8 Swift `String`.
    public static func decode(fromUTF8 string: String) throws -> JSONValue {
        try DirectJSONParser.parse(JSONValue.self, fromUTF8: string)
    }

    /// Decodes a top-level JSON array of `JSONValue`s directly from UTF-8 bytes.
    public static func decodeArray(from data: Data) throws -> [JSONValue] {
        try DirectJSONParser.parseArray(JSONValue.self, from: data)
    }

    /// Decodes a top-level JSON array of `JSONValue`s directly from a byte buffer.
    public static func decodeArray(from bytes: UnsafeRawBufferPointer) throws -> [JSONValue] {
        try DirectJSONParser.parseArray(JSONValue.self, from: bytes)
    }

    /// Decodes a top-level JSON array of `JSONValue`s directly from a UTF-8 Swift `String`.
    public static func decodeArray(fromUTF8 string: String) throws -> [JSONValue] {
        var copy = string
        return try copy.withUTF8 { try DirectJSONParser.parseArray(JSONValue.self, from: UnsafeRawBufferPointer($0)) }
    }

    /// Decodes a top-level JSON object directly from UTF-8 bytes.
    public static func decodeObject(from data: Data) throws -> [String: JSONValue] {
        try DirectJSONParser.parseObject(JSONValue.self, from: data)
    }

    /// Decodes a top-level JSON object directly from a byte buffer.
    public static func decodeObject(from bytes: UnsafeRawBufferPointer) throws -> [String: JSONValue] {
        try DirectJSONParser.parseObject(JSONValue.self, from: bytes)
    }

    /// Decodes a top-level JSON object directly from a UTF-8 Swift `String`.
    public static func decodeObject(fromUTF8 string: String) throws -> [String: JSONValue] {
        var copy = string
        return try copy.withUTF8 { try DirectJSONParser.parseObject(JSONValue.self, from: UnsafeRawBufferPointer($0)) }
    }

    /// Decodes every valid JSONL line in `data` directly from UTF-8 slices,
    /// skipping malformed or empty lines.
    public static func decodeLines(
        from data: Data,
        ignoreUnterminatedLastLine: Bool = false,
        stripTrailingCR: Bool = true,
        objectsOnly: Bool = false
    ) -> [JSONValue] {
        DirectJSONParser.parseLines(
            JSONValue.self,
            from: data,
            ignoreUnterminatedLastLine: ignoreUnterminatedLastLine,
            stripTrailingCR: stripTrailingCR,
            objectsOnly: objectsOnly
        )
    }
}
