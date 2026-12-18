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
import FoundationEssentials
#else
import Foundation
#endif

// MARK: - Compact 12-Byte Tape Entry

internal enum TapeTag: UInt8 {
    case null = 0
    case boolFalse = 1
    case boolTrue = 2
    case number = 3
    case string = 4
    case array = 5
    case object = 6
}

/// Compact 12-byte tape token (4-byte aligned, zero padding).
/// - `.string`: `flags` bit 0 = hasEscapes, `aux` = firstByte | (lastByte << 8), `a` = start, `b` = length.
/// - `.number`: `flags` = `NumberFlags` (`0` int, `1` float, `2` +Infinity, `3` -Infinity, `4` NaN), `a` = start, `b` = length.
/// - `.object`: `aux` = 16-bit key bloom filter (`0xFFFF` if any escaped key), `a` = memberCount, `b` = endIndex.
/// - `.array`: `a` = elementCount, `b` = endIndex.
internal struct TapeEntry {
    internal enum NumberFlags {
        static let integer: UInt8 = 0
        static let float: UInt8 = 1
        static let positiveInfinity: UInt8 = 2
        static let negativeInfinity: UInt8 = 3
        static let nan: UInt8 = 4
    }

    var tag: TapeTag
    var flags: UInt8
    var aux: UInt16
    var a: Int32
    var b: Int32
}

@inline(__always)
internal func keyBloomBit(length: Int, first: UInt8, last: UInt8) -> UInt16 {
    let h = (length &* 7) ^ Int(first) ^ (Int(last) &<< 2)
    return UInt16(1) &<< (h & 15)
}

@inline(__always)
internal func fastBytesEqual(_ lhs: UnsafePointer<UInt8>, _ rhs: UnsafePointer<UInt8>, count: Int) -> Bool {
    if count <= 2 {
        // First & last bytes already matched via `aux`.
        return true
    }
    if count == 3 {
        return lhs[1] == rhs[1]
    }
    if count <= 8 {
        let lp = UnsafeRawPointer(lhs)
        let rp = UnsafeRawPointer(rhs)
        let tail = count &- 4
        return lp.loadUnaligned(as: UInt32.self) == rp.loadUnaligned(as: UInt32.self)
            && lp.advanced(by: tail).loadUnaligned(as: UInt32.self) == rp.advanced(by: tail).loadUnaligned(as: UInt32.self)
    }
    if count <= 16 {
        let lp = UnsafeRawPointer(lhs)
        let rp = UnsafeRawPointer(rhs)
        let tail = count &- 8
        return lp.loadUnaligned(as: UInt64.self) == rp.loadUnaligned(as: UInt64.self)
            && lp.advanced(by: tail).loadUnaligned(as: UInt64.self) == rp.advanced(by: tail).loadUnaligned(as: UInt64.self)
    }
    return memcmp(lhs, rhs, count) == 0
}

@inline(__always)
internal func hashUTF8Bytes(_ ptr: UnsafePointer<UInt8>?, count: Int) -> UInt64 {
    var h: UInt64 = 0xCBF2_9CE4_8422_2325
    guard let ptr, count > 0 else { return h }
    var i = 0
    while i < count {
        h ^= UInt64(ptr[i])
        h &*= 0x0000_0100_0000_01B3
        i &+= 1
    }
    return h ^ (h &>> 33)
}

// MARK: - Single-Pass Raw-Buffer Tape Builder

internal struct TapeBuilder {
    let bytes: UnsafePointer<UInt8>
    let count: Int
    let maxDepth: Int
    var cursor: Int = 0
    var entries: UnsafeMutablePointer<TapeEntry>
    var entryCount: Int = 0
    var entryCapacity: Int
    var ownsEntries: Bool

    init(
        bytes: UnsafePointer<UInt8>,
        count: Int,
        maxDepth: Int,
        entries: UnsafeMutablePointer<TapeEntry>,
        entryCapacity: Int,
        ownsEntries: Bool
    ) {
        self.bytes = bytes
        self.count = count
        self.maxDepth = maxDepth
        self.entries = entries
        self.entryCapacity = entryCapacity
        self.ownsEntries = ownsEntries
    }

    /// Scans a full RFC 8259 JSON document into a newly heap-allocated tape buffer.
    /// Frees the buffer automatically if parsing fails.
    static func buildOwned(
        bytes: UnsafePointer<UInt8>,
        count: Int,
        maxDepth: Int,
        assumesTopLevelDictionary: Bool = false
    ) throws -> (entries: UnsafeMutablePointer<TapeEntry>, entryCount: Int) {
        let initialCap = max(16, count / 8)
        let (initialBytes, ov) = initialCap.multipliedReportingOverflow(by: MemoryLayout<TapeEntry>.stride)
        guard !ov, let raw = malloc(initialBytes) else {
            fatalError("TapeBuilder allocation failed")
        }
        var builder = TapeBuilder(
            bytes: bytes,
            count: count,
            maxDepth: maxDepth,
            entries: raw.assumingMemoryBound(to: TapeEntry.self),
            entryCapacity: initialCap,
            ownsEntries: true
        )
        do {
            builder.skipWhitespace()
            if assumesTopLevelDictionary && (builder.cursor == count || bytes[builder.cursor] != 0x7B) {
                try builder.scanImplicitObject()
            } else {
                guard builder.cursor < count else { throw DirectJSONError.emptyInput }
                try builder.scanValue(depth: 0)
            }
            builder.skipWhitespace()
            guard builder.cursor == builder.count else {
                throw DirectJSONError.trailingGarbage(offset: builder.cursor)
            }
        } catch {
            free(builder.entries)
            throw error
        }

        // Reclaim excessive slack when input consists mostly of a few very large strings.
        if builder.entryCapacity > 256 && builder.entryCount &* 2 < builder.entryCapacity {
            let shrunkBytes = max(1, builder.entryCount) &* MemoryLayout<TapeEntry>.stride
            if let shrunk = realloc(builder.entries, shrunkBytes) {
                builder.entries = shrunk.assumingMemoryBound(to: TapeEntry.self)
            }
        }
        return (builder.entries, builder.entryCount)
    }

    @inline(__always)
    mutating func append(_ entry: TapeEntry) {
        if entryCount == entryCapacity {
            grow()
        }
        entries[entryCount] = entry
        entryCount &+= 1
    }

    @inline(never)
    mutating func grow() {
        let newCap = JSONByteScanner.grownCapacity(current: entryCapacity, minCapacity: entryCapacity &+ 1, floor: 32)
        let (byteSize, overflow) = newCap.multipliedReportingOverflow(by: MemoryLayout<TapeEntry>.stride)
        guard !overflow else {
            fatalError("TapeBuilder capacity overflow")
        }
        if ownsEntries {
            guard let raw = realloc(entries, byteSize) else {
                fatalError("TapeBuilder reallocation failed")
            }
            entries = raw.assumingMemoryBound(to: TapeEntry.self)
        } else {
            guard let raw = malloc(byteSize) else {
                fatalError("TapeBuilder allocation failed")
            }
            memcpy(raw, entries, entryCount &* MemoryLayout<TapeEntry>.stride)
            entries = raw.assumingMemoryBound(to: TapeEntry.self)
            ownsEntries = true
        }
        entryCapacity = newCap
    }

    @inline(__always)
    mutating func skipWhitespace() {
        guard cursor < count else { return }
        let first = bytes[cursor]
        if first > 0x20 { return }
        if first == 0x20 || first == 0x0A || first == 0x0D || first == 0x09 {
            cursor &+= 1
            if cursor < count && bytes[cursor] <= 0x20 {
                skipWhitespaceLoop()
            }
        }
    }

    @inline(never)
    private mutating func skipWhitespaceLoop() {
        let rawBase = UnsafeRawPointer(bytes)
        while cursor < count {
            let b = bytes[cursor]
            if b > 0x20 { return }
            if b == 0x20 {
                while cursor &+ 8 <= count
                    && rawBase.loadUnaligned(fromByteOffset: cursor, as: UInt64.self) == 0x2020_2020_2020_2020 {
                    cursor &+= 8
                }
                while cursor < count && bytes[cursor] == 0x20 {
                    cursor &+= 1
                }
            } else if b == 0x0A || b == 0x0D || b == 0x09 {
                cursor &+= 1
            } else {
                return
            }
        }
    }

    mutating func scanValue(depth: Int) throws {
        guard depth <= maxDepth else {
            throw DirectJSONError.depthLimitExceeded
        }
        guard cursor < count else {
            throw DirectJSONError.unexpectedEndOfInput
        }
        switch bytes[cursor] {
        case 0x22: // '"'
            try scanString()
        case 0x7B: // '{'
            try scanObject(depth: depth)
        case 0x5B: // '['
            try scanArray(depth: depth)
        case 0x74: // 't'
            guard cursor &+ 3 < count,
                  bytes[cursor &+ 1] == 0x72,
                  bytes[cursor &+ 2] == 0x75,
                  bytes[cursor &+ 3] == 0x65 else {
                throw DirectJSONError.invalidLiteral(offset: cursor)
            }
            cursor &+= 4
            append(TapeEntry(tag: .boolTrue, flags: 0, aux: 0, a: 0, b: 0))
        case 0x66: // 'f'
            guard cursor &+ 4 < count,
                  bytes[cursor &+ 1] == 0x61,
                  bytes[cursor &+ 2] == 0x6C,
                  bytes[cursor &+ 3] == 0x73,
                  bytes[cursor &+ 4] == 0x65 else {
                throw DirectJSONError.invalidLiteral(offset: cursor)
            }
            cursor &+= 5
            append(TapeEntry(tag: .boolFalse, flags: 0, aux: 0, a: 0, b: 0))
        case 0x6E: // 'n'
            guard cursor &+ 3 < count,
                  bytes[cursor &+ 1] == 0x75,
                  bytes[cursor &+ 2] == 0x6C,
                  bytes[cursor &+ 3] == 0x6C else {
                throw DirectJSONError.invalidLiteral(offset: cursor)
            }
            cursor &+= 4
            append(TapeEntry(tag: .null, flags: 0, aux: 0, a: 0, b: 0))
        case 0x2D, 0x30...0x39:
            try scanNumber()
        default:
            throw DirectJSONError.unexpectedByte(offset: cursor)
        }
    }

    // Only an unbraced root may end at EOF instead of a closing brace.
    @inline(never)
    private mutating func scanImplicitObject() throws {
        guard maxDepth >= 1 else { throw DirectJSONError.depthLimitExceeded }
        let headerIdx = entryCount
        append(TapeEntry(tag: .object, flags: 0, aux: 0, a: 0, b: 0))
        var members: Int32 = 0
        var bloom: UInt16 = 0
        while cursor < count {
            try scanObjectMember(depth: 1, bloom: &bloom)
            members &+= 1
            skipWhitespace()
            if cursor == count { break }
            guard bytes[cursor] == 0x2C else { throw DirectJSONError.unexpectedByte(offset: cursor) }
            cursor &+= 1
            skipWhitespace()
            guard cursor < count else { throw DirectJSONError.unexpectedEndOfInput }
        }
        entries[headerIdx].aux = bloom
        entries[headerIdx].a = members
        entries[headerIdx].b = Int32(entryCount)
    }

    @inline(__always)
    private mutating func scanObjectMember(depth: Int, bloom: inout UInt16) throws {
        guard cursor < count, bytes[cursor] == 0x22 else {
            throw DirectJSONError.unexpectedByte(offset: cursor)
        }
        let keyIdx = entryCount
        try scanString()
        let keyEntry = entries[keyIdx]
        if keyEntry.flags == 0 {
            let first = UInt8(truncatingIfNeeded: keyEntry.aux)
            let last = UInt8(truncatingIfNeeded: keyEntry.aux >> 8)
            bloom |= keyBloomBit(length: Int(keyEntry.b), first: first, last: last)
        } else {
            bloom = 0xFFFF
        }
        skipWhitespace()
        guard cursor < count else { throw DirectJSONError.unexpectedEndOfInput }
        guard bytes[cursor] == 0x3A else { throw DirectJSONError.unexpectedByte(offset: cursor) }
        cursor &+= 1
        skipWhitespace()
        try scanValue(depth: depth)
    }

    mutating func scanObject(depth: Int) throws {
        let nextDepth = depth &+ 1
        guard nextDepth <= maxDepth else {
            throw DirectJSONError.depthLimitExceeded
        }
        let headerIdx = entryCount
        append(TapeEntry(tag: .object, flags: 0, aux: 0, a: 0, b: 0))
        cursor &+= 1 // '{'
        skipWhitespace()
        guard cursor < count else { throw DirectJSONError.unexpectedEndOfInput }
        if bytes[cursor] == 0x7D {
            cursor &+= 1
            entries[headerIdx].b = Int32(entryCount)
            return
        }
        var members: Int32 = 0
        var bloom: UInt16 = 0
        while true {
            try scanObjectMember(depth: nextDepth, bloom: &bloom)
            members &+= 1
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
                entries[headerIdx].aux = bloom
                entries[headerIdx].a = members
                entries[headerIdx].b = Int32(entryCount)
                return
            }
            throw DirectJSONError.unexpectedByte(offset: cursor)
        }
    }

    mutating func scanArray(depth: Int) throws {
        let nextDepth = depth &+ 1
        guard nextDepth <= maxDepth else {
            throw DirectJSONError.depthLimitExceeded
        }
        let headerIdx = entryCount
        append(TapeEntry(tag: .array, flags: 0, aux: 0, a: 0, b: 0))
        cursor &+= 1 // '['
        skipWhitespace()
        guard cursor < count else { throw DirectJSONError.unexpectedEndOfInput }
        if bytes[cursor] == 0x5D {
            cursor &+= 1
            entries[headerIdx].b = Int32(entryCount)
            return
        }
        var elems: Int32 = 0
        while true {
            try scanValue(depth: nextDepth)
            elems &+= 1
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
                entries[headerIdx].a = elems
                entries[headerIdx].b = Int32(entryCount)
                return
            }
            throw DirectJSONError.unexpectedByte(offset: cursor)
        }
    }

    @inline(__always)
    mutating func skipPlainASCII8() {
        JSONByteScanner.skipPlainASCII8(bytes: bytes, count: count, cursor: &cursor)
    }

    mutating func scanString() throws {
        cursor &+= 1 // '"'
        let contentStart = cursor
        var hasEscapes: UInt8 = 0
        while cursor < count {
            skipPlainASCII8()
            while cursor < count {
                let b = bytes[cursor]
                if b == 0x22 {
                    let len = cursor &- contentStart
                    let aux: UInt16 = len > 0
                        ? (UInt16(bytes[contentStart]) | (UInt16(bytes[cursor &- 1]) &<< 8))
                        : 0
                    cursor &+= 1
                    append(TapeEntry(tag: .string, flags: hasEscapes, aux: aux, a: Int32(contentStart), b: Int32(len)))
                    return
                }
                if b == 0x5C {
                    hasEscapes = 1
                    try validateEscape()
                    break
                }
                if b < 0x20 {
                    throw DirectJSONError.unescapedControlCharacter(offset: cursor)
                }
                if b >= 0x80 {
                    try validateUTF8Run()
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

    mutating func validateEscape() throws {
        try JSONByteScanner.validateEscape(bytes: bytes, count: count, cursor: &cursor)
    }

    mutating func validateUTF8Run() throws {
        try JSONByteScanner.validateUTF8Run(bytes: bytes, count: count, cursor: &cursor)
    }

    mutating func scanNumber() throws {
        let start = cursor
        let isFloat = try JSONByteScanner.scanNumber(bytes: bytes, count: count, cursor: &cursor)
        append(TapeEntry(tag: .number, flags: isFloat ? 1 : 0, aux: 0, a: Int32(start), b: Int32(cursor &- start)))
    }
}

// MARK: - Pure Read-Only Tape Primitives (Shared by PopJSONDecoder & PopJSONDocument)

internal enum TapeReader {
    internal static let posixLocale = Locale(identifier: "en_US_POSIX")

    internal struct ScannedDecimal {
        let start: Int
        let end: Int
        let mantissa: UInt64
        let sigDigits: Int
        let exp10: Int
        let isNegative: Bool
        let truncated: Bool
        let expOverflowed: Bool
    }

    @inline(__always)
    static func keyMeta(utf8Base: UnsafePointer<UInt8>?, length: Int) -> (first: UInt8, last: UInt8, aux: UInt16) {
        guard length > 0, let ptr = utf8Base else {
            return (0, 0, 0)
        }
        let first = ptr[0]
        let last = ptr[length &- 1]
        return (first, last, UInt16(first) | (UInt16(last) &<< 8))
    }

    /// Computes a power-of-two open-addressed hash table capacity with load factor <= 0.5.
    static func computeKeyTableSize(memberCount: Int, minimum: Int) -> Int {
        var tableSize = minimum
        let minSlots = max(minimum, memberCount &* 2)
        while tableSize < minSlots {
            let (doubled, ov) = tableSize.multipliedReportingOverflow(by: 2)
            if ov { fatalError("JSONTape key table size overflow") }
            tableSize = doubled
        }
        return tableSize
    }

    /// Populates a zero-initialized (`0xFF` = `-1`) open-addressed key index table for an
    /// object tape slice using first-key-wins semantics. Returns `true` if duplicate keys
    /// were encountered.
    @inline(never)
    static func populateKeyTable(
        base: UnsafePointer<UInt8>,
        entries: UnsafePointer<TapeEntry>,
        objectIndex: Int,
        endIndex: Int,
        buckets: UnsafeMutablePointer<Int32>,
        mask: Int
    ) -> Bool {
        var hadDuplicates = false

        @inline(__always)
        func insertKey(
            keyTapeIndex: Int,
            utf8Base: UnsafePointer<UInt8>?,
            length: Int,
            length32: Int32,
            aux: UInt16
        ) {
            var bucket = Int(truncatingIfNeeded: hashUTF8Bytes(utf8Base, count: length)) & mask
            while true {
                let existing = Int(buckets[bucket])
                if existing < 0 {
                    buckets[bucket] = Int32(keyTapeIndex)
                    return
                }
                if stringEquals(
                    base: base,
                    entry: entries[existing],
                    utf8Base: utf8Base,
                    length: length,
                    length32: length32,
                    aux: aux
                ) {
                    hadDuplicates = true
                    return
                }
                bucket = (bucket &+ 1) & mask
            }
        }

        var cur = objectIndex &+ 1
        while cur < endIndex {
            let keyEntry = entries[cur]
            if keyEntry.flags == 0 {
                let len = Int(keyEntry.b)
                let ptr = len > 0 ? base.advanced(by: Int(keyEntry.a)) : nil
                insertKey(keyTapeIndex: cur, utf8Base: ptr, length: len, length32: keyEntry.b, aux: keyEntry.aux)
            } else {
                withDecodedStringBytes(base: base, entry: keyEntry) { utf8 in
                    let len = utf8.count
                    let meta = keyMeta(utf8Base: utf8.baseAddress, length: len)
                    insertKey(
                        keyTapeIndex: cur,
                        utf8Base: utf8.baseAddress,
                        length: len,
                        length32: Int32(len),
                        aux: meta.aux
                    )
                }
            }
            cur = nextIndex(entries: entries, after: cur &+ 1)
        }
        return hadDuplicates
    }

    /// Probes an open-addressed key table built by `populateKeyTable` and returns the
    /// matching key's tape index (`keyIndex`), or `nil` if absent.
    @inline(__always)
    static func probeKeyTable(
        base: UnsafePointer<UInt8>,
        entries: UnsafePointer<TapeEntry>,
        buckets: UnsafePointer<Int32>,
        mask: Int,
        utf8Base: UnsafePointer<UInt8>?,
        length: Int,
        length32: Int32,
        aux: UInt16
    ) -> Int? {
        var bucket = Int(truncatingIfNeeded: hashUTF8Bytes(utf8Base, count: length)) & mask
        while true {
            let keyIdx = Int(buckets[bucket])
            if keyIdx < 0 {
                return nil
            }
            if stringEquals(
                base: base,
                entry: entries[keyIdx],
                utf8Base: utf8Base,
                length: length,
                length32: length32,
                aux: aux
            ) {
                return keyIdx
            }
            bucket = (bucket &+ 1) & mask
        }
    }

    @inline(__always)
    static func nextIndex(entries: UnsafePointer<TapeEntry>, after index: Int) -> Int {
        let entry = entries[index]
        if entry.tag == .array || entry.tag == .object {
            return Int(entry.b)
        }
        return index &+ 1
    }

    @inline(__always)
    static func finishInt64(isNeg: Bool, mag: UInt64) -> Int64? {
        if isNeg {
            if mag == 0 { return 0 }
            if mag <= UInt64(Int64.max) { return -Int64(mag) }
            if mag == UInt64(Int64.max) &+ 1 { return Int64.min }
            return nil
        }
        guard mag <= UInt64(Int64.max) else { return nil }
        return Int64(mag)
    }

    /// Parses an exact `Int64` from a validated `.number` entry.
    @inline(__always)
    static func parseInt64(base: UnsafePointer<UInt8>, entry: TapeEntry) -> Int64? {
        if entry.flags != TapeEntry.NumberFlags.integer {
            guard entry.flags == TapeEntry.NumberFlags.float else { return nil }
            let start = Int(entry.a)
            let end = start &+ Int(entry.b)
            guard let (isNeg, mag) = JSONByteScanner.parseExactDecimalMagnitude(bytes: base, start: start, end: end) else {
                return nil
            }
            return finishInt64(isNeg: isNeg, mag: mag)
        }
        var p = Int(entry.a)
        let end = p &+ Int(entry.b)
        let isNeg: Bool
        if base[p] == 0x2D {
            isNeg = true
            p &+= 1
        } else {
            isNeg = false
        }
        var mag: UInt64 = 0
        var digits = 0
        while p < end {
            let d = base[p] &- 0x30
            guard digits < 19 else { return nil }
            mag = mag &* 10 &+ UInt64(d)
            digits &+= 1
            p &+= 1
        }
        return finishInt64(isNeg: isNeg, mag: mag)
    }

    /// Parses an exact `UInt64` from a validated `.number` entry.
    @inline(__always)
    static func parseUInt64(base: UnsafePointer<UInt8>, entry: TapeEntry) -> UInt64? {
        if entry.flags != TapeEntry.NumberFlags.integer {
            guard entry.flags == TapeEntry.NumberFlags.float else { return nil }
            let start = Int(entry.a)
            let end = start &+ Int(entry.b)
            guard let (isNeg, mag) = JSONByteScanner.parseExactDecimalMagnitude(bytes: base, start: start, end: end) else {
                return nil
            }
            if isNeg && mag != 0 { return nil }
            return mag
        }
        var p = Int(entry.a)
        let end = p &+ Int(entry.b)
        let isNeg: Bool
        if base[p] == 0x2D {
            isNeg = true
            p &+= 1
        } else {
            isNeg = false
        }
        var mag: UInt64 = 0
        while p < end {
            let d = UInt64(base[p] &- 0x30)
            let (m1, o1) = mag.multipliedReportingOverflow(by: 10)
            let (m2, o2) = m1.addingReportingOverflow(d)
            if o1 || o2 { return nil }
            mag = m2
            p &+= 1
        }
        if isNeg && mag != 0 { return nil }
        return mag
    }

    @available(macOS 15.0, iOS 18.0, watchOS 11.0, tvOS 18.0, visionOS 2.0, *)
    @inline(never)
    private static func parseSignedMagnitude128(
        base: UnsafePointer<UInt8>,
        entry: TapeEntry
    ) -> (isNegative: Bool, magnitude: UInt128)? {
        if entry.flags != TapeEntry.NumberFlags.integer {
            guard entry.flags == TapeEntry.NumberFlags.float else { return nil }
            let start = Int(entry.a)
            let end = start &+ Int(entry.b)
            return JSONByteScanner.parseExactDecimalMagnitude128(bytes: base, start: start, end: end)
        }
        var p = Int(entry.a)
        let end = p &+ Int(entry.b)
        let isNeg: Bool
        if base[p] == 0x2D {
            isNeg = true
            p &+= 1
        } else {
            isNeg = false
        }
        var mag: UInt128 = 0
        while p < end {
            let d = UInt128(base[p] &- 0x30)
            let (m1, o1) = mag.multipliedReportingOverflow(by: 10)
            let (m2, o2) = m1.addingReportingOverflow(d)
            if o1 || o2 { return nil }
            mag = m2
            p &+= 1
        }
        return (isNeg, mag)
    }

    @available(macOS 15.0, iOS 18.0, watchOS 11.0, tvOS 18.0, visionOS 2.0, *)
    @inline(never)
    static func parseInt128(base: UnsafePointer<UInt8>, entry: TapeEntry) -> Int128? {
        guard let (isNeg, mag) = parseSignedMagnitude128(base: base, entry: entry) else {
            return nil
        }
        if isNeg {
            if mag == 0 { return 0 }
            if mag <= UInt128(Int128.max) { return -Int128(mag) }
            if mag == UInt128(Int128.max) &+ 1 { return Int128.min }
            return nil
        }
        guard mag <= UInt128(Int128.max) else { return nil }
        return Int128(mag)
    }

    @available(macOS 15.0, iOS 18.0, watchOS 11.0, tvOS 18.0, visionOS 2.0, *)
    @inline(never)
    static func parseUInt128(base: UnsafePointer<UInt8>, entry: TapeEntry) -> UInt128? {
        guard let (isNeg, mag) = parseSignedMagnitude128(base: base, entry: entry) else {
            return nil
        }
        if isNeg && mag != 0 { return nil }
        return mag
    }

    @inline(__always)
    static func scanDecimalComponents(base: UnsafePointer<UInt8>, entry: TapeEntry) -> ScannedDecimal {
        let start = Int(entry.a)
        let end = start &+ Int(entry.b)
        var p = start
        let isNegative: Bool
        if base[p] == 0x2D {
            isNegative = true
            p &+= 1
        } else {
            isNegative = false
        }

        var mantissa: UInt64 = 0
        var sigDigits = 0
        var exp10 = 0
        var truncated = false

        while p < end {
            let d = base[p] &- 0x30
            if d > 9 { break }
            if mantissa == 0 && d == 0 {
                // leading zero
            } else if sigDigits < 19 {
                mantissa = mantissa &* 10 &+ UInt64(d)
                sigDigits &+= 1
            } else {
                if d != 0 { truncated = true }
                exp10 &+= 1
            }
            p &+= 1
        }

        if p < end, base[p] == 0x2E {
            p &+= 1
            while p < end {
                let d = base[p] &- 0x30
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
                p &+= 1
            }
        }

        var expOverflowed = false
        if p < end, base[p] == 0x65 || base[p] == 0x45 {
            p &+= 1
            var expNeg = false
            if p < end {
                if base[p] == 0x2D { expNeg = true; p &+= 1 }
                else if base[p] == 0x2B { p &+= 1 }
            }
            var parsedExp = 0
            while p < end {
                let d = base[p] &- 0x30
                if parsedExp < 100_000_000 {
                    parsedExp = parsedExp &* 10 &+ Int(d)
                } else {
                    expOverflowed = true
                }
                p &+= 1
            }
            let (combined, ov) = exp10.addingReportingOverflow(expNeg ? -parsedExp : parsedExp)
            if ov { expOverflowed = true } else { exp10 = combined }
        }

        return ScannedDecimal(
            start: start,
            end: end,
            mantissa: mantissa,
            sigDigits: sigDigits,
            exp10: exp10,
            isNegative: isNegative,
            truncated: truncated,
            expOverflowed: expOverflowed
        )
    }

    @inline(never)
    private static func parseNonFiniteDouble(flags: UInt8) -> Double? {
        switch flags {
        case TapeEntry.NumberFlags.positiveInfinity: return .infinity
        case TapeEntry.NumberFlags.negativeInfinity: return -.infinity
        case TapeEntry.NumberFlags.nan: return .nan
        default: return nil
        }
    }

    @inline(never)
    private static func parseNonFiniteFloat(flags: UInt8) -> Float? {
        switch flags {
        case TapeEntry.NumberFlags.positiveInfinity: return .infinity
        case TapeEntry.NumberFlags.negativeInfinity: return -.infinity
        case TapeEntry.NumberFlags.nan: return .nan
        default: return nil
        }
    }

    /// Parses an exact single-rounding IEEE-754 `Double` from a validated `.number` entry.
    @inline(__always)
    static func parseDouble(base: UnsafePointer<UInt8>, entry: TapeEntry) -> Double? {
        if entry.flags > TapeEntry.NumberFlags.float {
            return parseNonFiniteDouble(flags: entry.flags)
        }
        let dec = scanDecimalComponents(base: base, entry: entry)
        return try? JSONByteScanner.finalizeDouble(
            bytes: base,
            start: dec.start,
            end: dec.end,
            mantissa: dec.mantissa,
            sigDigits: dec.sigDigits,
            exp10: dec.exp10,
            isNegative: dec.isNegative,
            truncated: dec.truncated,
            expOverflowed: dec.expOverflowed
        )
    }

    /// Parses an exact single-rounding IEEE-754 `Float` from a validated `.number` entry.
    @inline(__always)
    static func parseFloat(base: UnsafePointer<UInt8>, entry: TapeEntry) -> Float? {
        if entry.flags > TapeEntry.NumberFlags.float {
            return parseNonFiniteFloat(flags: entry.flags)
        }
        let dec = scanDecimalComponents(base: base, entry: entry)
        return try? JSONByteScanner.finalizeFloat(
            bytes: base,
            start: dec.start,
            end: dec.end,
            mantissa: dec.mantissa,
            sigDigits: dec.sigDigits,
            exp10: dec.exp10,
            isNegative: dec.isNegative,
            truncated: dec.truncated,
            expOverflowed: dec.expOverflowed
        )
    }

    /// Parses a `Decimal` from a validated `.number` entry.
    @inline(never)
    static func parseDecimal(base: UnsafePointer<UInt8>, entry: TapeEntry) -> Decimal? {
        guard entry.flags <= TapeEntry.NumberFlags.float else { return nil }
        let str = String(
            decoding: UnsafeBufferPointer(start: base.advanced(by: Int(entry.a)), count: Int(entry.b)),
            as: UTF8.self
        )
        guard let dec = Decimal(string: str, locale: posixLocale), !dec.isNaN else {
            return nil
        }
        return dec
    }

    /// Decodes a validated `.string` entry into a `String` without mutating any shared scratch.
    @inline(__always)
    static func decodeString(base: UnsafePointer<UInt8>, entry: TapeEntry) -> String {
        let start = Int(entry.a)
        let len = Int(entry.b)
        if len == 0 { return "" }
        if entry.flags == 0 {
            return String(
                decoding: UnsafeBufferPointer(start: base.advanced(by: start), count: len),
                as: UTF8.self
            )
        }
        return decodeEscapedString(base: base, start: start, length: len)
    }

    @inline(never)
    static func decodeEscapedString(base: UnsafePointer<UInt8>, start: Int, length: Int) -> String {
        withUnsafeTemporaryAllocation(of: UInt8.self, capacity: max(1, length)) { buf in
            let dst = buf.baseAddress!
            let outLen = JSONByteScanner.unescapeValidatedJSONString(
                src: base.advanced(by: start),
                length: length,
                into: dst
            )
            return String(decoding: UnsafeBufferPointer(start: dst, count: outLen), as: UTF8.self)
        }
    }

    /// Invokes `body` with decoded UTF-8 bytes of a validated `.string` entry without allocating
    /// a `String`. Plain unescaped strings incur zero copy and zero allocation.
    @inline(__always)
    static func withDecodedStringBytes<R>(
        base: UnsafePointer<UInt8>,
        entry: TapeEntry,
        _ body: (UnsafeBufferPointer<UInt8>) throws -> R
    ) rethrows -> R {
        let start = Int(entry.a)
        let len = Int(entry.b)
        if entry.flags == 0 {
            return try body(UnsafeBufferPointer(start: len > 0 ? base.advanced(by: start) : nil, count: len))
        }
        return try withUnsafeTemporaryAllocation(of: UInt8.self, capacity: max(1, len)) { buf in
            let dst = buf.baseAddress!
            let outLen = JSONByteScanner.unescapeValidatedJSONString(
                src: base.advanced(by: start),
                length: len,
                into: dst
            )
            return try body(UnsafeBufferPointer(start: outLen > 0 ? dst : nil, count: outLen))
        }
    }

    /// Compares a validated `.string` tape entry against raw UTF-8 bytes without allocating a `String`.
    @inline(__always)
    static func stringEquals(
        base: UnsafePointer<UInt8>,
        entry: TapeEntry,
        utf8Base: UnsafePointer<UInt8>?,
        length: Int,
        length32: Int32,
        aux: UInt16
    ) -> Bool {
        if entry.flags == 0 {
            guard entry.b == length32 && entry.aux == aux else { return false }
            if length <= 2 { return true }
            return fastBytesEqual(base.advanced(by: Int(entry.a)), utf8Base!, count: length)
        }
        return escapedStringEquals(base: base, entry: entry, utf8Base: utf8Base, length: length)
    }

    @inline(never)
    private static func escapedStringEquals(
        base: UnsafePointer<UInt8>,
        entry: TapeEntry,
        utf8Base: UnsafePointer<UInt8>?,
        length: Int
    ) -> Bool {
        let rawLen = Int(entry.b)
        return withUnsafeTemporaryAllocation(of: UInt8.self, capacity: max(1, rawLen)) { buf in
            let dst = buf.baseAddress!
            let outLen = JSONByteScanner.unescapeValidatedJSONString(
                src: base.advanced(by: Int(entry.a)),
                length: rawLen,
                into: dst
            )
            guard outLen == length else { return false }
            if length == 0 { return true }
            return memcmp(dst, utf8Base!, length) == 0
        }
    }

    /// Materializes a tape subtree into a `JSONValue` using first-key-wins semantics for
    /// duplicate object keys.
    static func materializeJSONValue(
        base: UnsafePointer<UInt8>,
        entries: UnsafePointer<TapeEntry>,
        at index: Int
    ) throws -> JSONValue {
        let entry = entries[index]
        switch entry.tag {
        case .null:
            return .null
        case .boolFalse:
            return .bool(false)
        case .boolTrue:
            return .bool(true)
        case .number:
            guard let num = parseDouble(base: base, entry: entry), num.isFinite else {
                throw DirectJSONError.invalidNumber(offset: Int(entry.a))
            }
            return .number(num)
        case .string:
            return .string(decodeString(base: base, entry: entry))
        case .array:
            let count = Int(entry.a)
            let endIndex = Int(entry.b)
            var result: [JSONValue] = []
            result.reserveCapacity(count)
            var cur = index &+ 1
            while cur < endIndex {
                result.append(try materializeJSONValue(base: base, entries: entries, at: cur))
                cur = nextIndex(entries: entries, after: cur)
            }
            return .array(result)
        case .object:
            let count = Int(entry.a)
            let endIndex = Int(entry.b)
            var dict: [String: JSONValue] = Dictionary(minimumCapacity: count)
            var cur = index &+ 1
            while cur < endIndex {
                let key = decodeString(base: base, entry: entries[cur])
                let valIdx = cur &+ 1
                let val = try materializeJSONValue(base: base, entries: entries, at: valIdx)
                if let existing = dict.updateValue(val, forKey: key) {
                    dict[key] = existing
                }
                cur = nextIndex(entries: entries, after: valIdx)
            }
            return .object(dict)
        }
    }

    private struct CompactFrame {
        let endIndex: Int
        let isObject: Bool
        var expectingValue: Bool
        var hasEmitted: Bool
    }

    @inline(__always)
    private static func writeRawQuotedString(
        base: UnsafePointer<UInt8>,
        entry: TapeEntry,
        into buf: inout RawJSONBuffer
    ) {
        let len = Int(entry.b)
        buf.ensureCapacity(len &+ 2)
        buf.buffer[buf.count] = 0x22
        if len > 0 {
            memcpy(buf.buffer.advanced(by: buf.count &+ 1), base.advanced(by: Int(entry.a)), len)
        }
        buf.buffer[buf.count &+ len &+ 1] = 0x22
        buf.count &+= len &+ 2
    }

    @inline(__always)
    private static func writeQuotedString(
        base: UnsafePointer<UInt8>,
        entry: TapeEntry,
        into buf: inout RawJSONBuffer
    ) {
        if buf.escapeOptions.isEmpty {
            writeRawQuotedString(base: base, entry: entry, into: &buf)
            return
        }
        withDecodedStringBytes(base: base, entry: entry) { decoded in
            buf.writeStringUTF8(decoded)
        }
    }

    private static func initialCompactCapacity(
        entries: UnsafePointer<TapeEntry>,
        at rootIndex: Int
    ) -> Int {
        let rootEntry = entries[rootIndex]
        switch rootEntry.tag {
        case .array, .object:
            let span = Int(rootEntry.b) &- rootIndex
            return max(64, min(1_048_576, span &* 8))
        case .string:
            return max(64, Int(rootEntry.b) &+ 2)
        case .number:
            return max(64, Int(rootEntry.b))
        case .null, .boolTrue, .boolFalse:
            return 64
        }
    }

    /// Iteratively appends a tape subtree as compact RFC 8259 UTF-8 JSON bytes into `buf`,
    /// preserving numeric tokens losslessly and honoring `buf.escapeOptions`.
    static func writeCompactJSON(
        base: UnsafePointer<UInt8>,
        entries: UnsafePointer<TapeEntry>,
        at rootIndex: Int,
        into buf: inout RawJSONBuffer
    ) {
        var frames: [CompactFrame] = []
        var cur = rootIndex
        while true {
            if !frames.isEmpty {
                let top = frames.count &- 1
                if frames[top].isObject {
                    if frames[top].expectingValue {
                        buf.writeByte(0x3A) // ':'
                        frames[top].expectingValue = false
                    } else {
                        if frames[top].hasEmitted {
                            buf.writeByte(0x2C) // ','
                        }
                        frames[top].hasEmitted = true
                        frames[top].expectingValue = true
                        writeQuotedString(base: base, entry: entries[cur], into: &buf)
                        cur &+= 1
                        continue
                    }
                } else {
                    if frames[top].hasEmitted {
                        buf.writeByte(0x2C) // ','
                    }
                    frames[top].hasEmitted = true
                }
            }

            let entry = entries[cur]
            switch entry.tag {
            case .null:
                buf.writeNull()
                cur &+= 1
            case .boolTrue:
                buf.writeBool(true)
                cur &+= 1
            case .boolFalse:
                buf.writeBool(false)
                cur &+= 1
            case .number:
                buf.writeRawBytes(base.advanced(by: Int(entry.a)), count: Int(entry.b))
                cur &+= 1
            case .string:
                writeQuotedString(base: base, entry: entry, into: &buf)
                cur &+= 1
            case .array:
                buf.writeByte(0x5B) // '['
                let endIdx = Int(entry.b)
                cur &+= 1
                if cur == endIdx {
                    buf.writeByte(0x5D) // ']'
                } else {
                    frames.append(CompactFrame(endIndex: endIdx, isObject: false, expectingValue: false, hasEmitted: false))
                    continue
                }
            case .object:
                buf.writeByte(0x7B) // '{'
                let endIdx = Int(entry.b)
                cur &+= 1
                if cur == endIdx {
                    buf.writeByte(0x7D) // '}'
                } else {
                    frames.append(CompactFrame(endIndex: endIdx, isObject: true, expectingValue: false, hasEmitted: false))
                    continue
                }
            }

            while let last = frames.last, cur == last.endIndex {
                buf.writeByte(last.isObject ? 0x7D : 0x5D)
                frames.removeLast()
            }
            if frames.isEmpty {
                break
            }
        }
    }

    /// Iteratively serializes a tape subtree into RFC 8259 UTF-8 JSON bytes formatted
    /// according to `options`, preserving numeric tokens losslessly.
    static func serializeFormattedJSON(
        base: UnsafePointer<UInt8>,
        entries: UnsafePointer<TapeEntry>,
        at rootIndex: Int,
        options: PopJSONEncoder.OutputFormatting
    ) -> Data {
        let initialCap = initialCompactCapacity(entries: entries, at: rootIndex)
        var buf = RawJSONBuffer(
            initialCapacity: initialCap,
            escapeSlashes: options.contains(.escapeSlashes),
            escapeUnicode: options.contains(.escapeUnicode)
        )
        defer { buf.deallocate() }

        writeCompactJSON(base: base, entries: entries, at: rootIndex, into: &buf)
        return PopJSONFormatter.finalizeCompactBuffer(&buf, formatting: options)
    }
}
