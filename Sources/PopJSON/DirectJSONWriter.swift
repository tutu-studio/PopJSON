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

// MARK: - Shared Raw UTF-8 JSON Buffer (Zero-Duplication Value Core)

@usableFromInline
internal struct StringEscapeOptions: OptionSet, Sendable {
    @usableFromInline let rawValue: UInt8
    @inlinable init(rawValue: UInt8) { self.rawValue = rawValue }

    @usableFromInline static let escapeSlashes = StringEscapeOptions(rawValue: 1 << 0)
    @usableFromInline static let escapeUnicode = StringEscapeOptions(rawValue: 1 << 1)
}

/// Low-level contiguous raw UTF-8 JSON byte buffer shared by `DirectJSONWriter`
/// and `PopJSONEncoder`. Stored inline inside owning classes so both public
/// streaming writes and `Codable` encoding share one implementation with zero
/// extra heap allocation or indirection.
@usableFromInline
struct RawJSONBuffer {
    @usableFromInline var buffer: UnsafeMutablePointer<UInt8>
    @usableFromInline var capacity: Int
    @usableFromInline var count: Int = 0
    @usableFromInline var ownsBuffer: Bool = true
    @usableFromInline let escapeOptions: StringEscapeOptions

    @inlinable @inline(__always)
    var escapeSlashes: Bool { escapeOptions.contains(.escapeSlashes) }

    @inlinable @inline(__always)
    var escapeUnicode: Bool { escapeOptions.contains(.escapeUnicode) }

    @usableFromInline
    static let twoDigitTable: StaticString =
        "00010203040506070809101112131415161718192021222324252627282930313233343536373839404142434445464748495051525354555657585960616263646566676869707172737475767778798081828384858687888990919293949596979899"

    @usableFromInline
    static let hexTable: StaticString = "0123456789abcdef"

    @usableFromInline
    init(initialCapacity: Int, escapeSlashes: Bool, escapeUnicode: Bool = false) {
        let cap = max(64, initialCapacity)
        guard let raw = malloc(cap) else {
            fatalError("PopJSON failed to allocate \(cap) bytes")
        }
        self.buffer = raw.assumingMemoryBound(to: UInt8.self)
        self.capacity = cap
        var opts: StringEscapeOptions = []
        if escapeSlashes { opts.insert(.escapeSlashes) }
        if escapeUnicode { opts.insert(.escapeUnicode) }
        self.escapeOptions = opts
    }

    @usableFromInline
    mutating func deallocate() {
        if ownsBuffer {
            free(buffer)
            ownsBuffer = false
            capacity = 0
            count = 0
        }
    }

    @inlinable @inline(__always)
    mutating func ensureCapacity(_ additional: Int) {
        let needed = count &+ additional
        if needed > capacity {
            grow(minCapacity: needed)
        }
    }

    @usableFromInline
    @inline(never)
    mutating func grow(minCapacity: Int) {
        let newCap = JSONByteScanner.grownCapacity(current: capacity, minCapacity: minCapacity, floor: 512)
        let raw: UnsafeMutableRawPointer?
        if ownsBuffer {
            raw = realloc(buffer, newCap)
        } else {
            raw = malloc(newCap)
        }
        guard let raw else {
            fatalError("PopJSON failed to allocate \(newCap) bytes")
        }
        buffer = raw.assumingMemoryBound(to: UInt8.self)
        capacity = newCap
        ownsBuffer = true
    }

    /// Consumes the internal buffer into a zero-copy `Data`. Safe to reuse
    /// afterward: subsequent writes allocate a fresh backing buffer automatically.
    @usableFromInline
    mutating func finishData() -> Data {
        guard ownsBuffer else { return Data() }
        ownsBuffer = false
        let ptr = buffer
        let len = count
        count = 0
        capacity = 0
        return Data(bytesNoCopy: ptr, count: len, deallocator: .free)
    }

    @usableFromInline
    func copyData() -> Data {
        guard count > 0 else { return Data() }
        return Data(bytes: buffer, count: count)
    }

    @usableFromInline
    mutating func reset() {
        count = 0
    }

    // MARK: - Primitive Byte & Literal Writes

    @inlinable @inline(__always)
    mutating func writeByte(_ byte: UInt8) {
        ensureCapacity(1)
        buffer[count] = byte
        count &+= 1
    }

    @inlinable @inline(__always)
    mutating func writeRawBytes(_ src: UnsafePointer<UInt8>, count len: Int) {
        guard len > 0 else { return }
        ensureCapacity(len)
        memcpy(buffer.advanced(by: count), src, len)
        count &+= len
    }

    @inlinable @inline(__always)
    mutating func writeRawASCII(_ literal: StaticString) {
        let len = literal.utf8CodeUnitCount
        ensureCapacity(len)
        literal.withUTF8Buffer { src in
            if let base = src.baseAddress {
                memcpy(buffer.advanced(by: count), base, len)
            }
        }
        count &+= len
    }

    @inlinable @inline(__always)
    mutating func writeNull() {
        ensureCapacity(4)
        let p = buffer.advanced(by: count)
        p[0] = 0x6E; p[1] = 0x75; p[2] = 0x6C; p[3] = 0x6C
        count &+= 4
    }

    @inlinable @inline(__always)
    mutating func writeBool(_ value: Bool) {
        if value {
            ensureCapacity(4)
            let p = buffer.advanced(by: count)
            p[0] = 0x74; p[1] = 0x72; p[2] = 0x75; p[3] = 0x65
            count &+= 4
        } else {
            ensureCapacity(5)
            let p = buffer.advanced(by: count)
            p[0] = 0x66; p[1] = 0x61; p[2] = 0x6C; p[3] = 0x73; p[4] = 0x65
            count &+= 5
        }
    }

    // MARK: - Fast Integer Formatting

    @inlinable @inline(__always)
    mutating func writeInt64(_ value: Int64) {
        if value >= 0 {
            writeUInt64(UInt64(bitPattern: value))
        } else {
            ensureCapacity(21)
            buffer[count] = 0x2D // '-'
            count &+= 1
            writeUInt64(UInt64(bitPattern: 0 &- value))
        }
    }

    @inlinable @inline(__always)
    mutating func writeInt(_ value: Int) {
        writeInt64(Int64(value))
    }

    @inlinable @inline(__always)
    mutating func writeUInt64(_ value: UInt64) {
        ensureCapacity(20)
        if value < 10 {
            buffer[count] = UInt8(value) &+ 0x30
            count &+= 1
            return
        }
        if value < 100 {
            let idx = Int(value) &* 2
            Self.twoDigitTable.withUTF8Buffer { digits in
                buffer[count] = digits[idx]
                buffer[count &+ 1] = digits[idx &+ 1]
            }
            count &+= 2
            return
        }

        var tmp: (
            UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8,
            UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8
        ) = (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)

        withUnsafeMutableBytes(of: &tmp) { raw in
            let dst = raw.baseAddress!.assumingMemoryBound(to: UInt8.self)
            var pos = 20
            var v = value
            Self.twoDigitTable.withUTF8Buffer { digits in
                while v >= 100 {
                    let rem = Int(v % 100) &* 2
                    v /= 100
                    pos &-= 2
                    dst[pos] = digits[rem]
                    dst[pos &+ 1] = digits[rem &+ 1]
                }
                if v >= 10 {
                    let rem = Int(v) &* 2
                    pos &-= 2
                    dst[pos] = digits[rem]
                    dst[pos &+ 1] = digits[rem &+ 1]
                } else {
                    pos &-= 1
                    dst[pos] = UInt8(v) &+ 0x30
                }
            }
            let len = 20 &- pos
            memcpy(buffer.advanced(by: count), dst.advanced(by: pos), len)
            count &+= len
        }
    }

    @usableFromInline
    mutating func writePadded18Digits(_ value: UInt64) {
        ensureCapacity(18)
        let dst = buffer.advanced(by: count)
        var v = value
        Self.twoDigitTable.withUTF8Buffer { digits in
            var pos = 18
            while pos > 0 {
                let rem = Int(v % 100) &* 2
                v /= 100
                pos &-= 2
                dst[pos] = digits[rem]
                dst[pos &+ 1] = digits[rem &+ 1]
            }
        }
        count &+= 18
    }

    @available(macOS 15.0, iOS 18.0, watchOS 11.0, tvOS 18.0, visionOS 2.0, *)
    @usableFromInline
    mutating func writeUInt128(_ value: UInt128) {
        if value <= UInt128(UInt64.max) {
            writeUInt64(UInt64(value))
            return
        }
        let chunkBase: UInt128 = 1_000_000_000_000_000_000
        let low = UInt64(value % chunkBase)
        let rest = value / chunkBase
        if rest < chunkBase {
            writeUInt64(UInt64(rest))
            writePadded18Digits(low)
        } else {
            let mid = UInt64(rest % chunkBase)
            let high = UInt64(rest / chunkBase)
            writeUInt64(high)
            writePadded18Digits(mid)
            writePadded18Digits(low)
        }
    }

    @available(macOS 15.0, iOS 18.0, watchOS 11.0, tvOS 18.0, visionOS 2.0, *)
    @usableFromInline
    mutating func writeInt128(_ value: Int128) {
        if value < 0 {
            writeByte(0x2D)
            writeUInt128(value.magnitude)
        } else {
            writeUInt128(UInt128(value))
        }
    }

    // MARK: - Floating Point Formatting

    /// Writes a pre-validated finite `Double` using integer fast path or Ryu `d2s`.
    @inlinable @inline(__always)
    mutating func writeFiniteDouble(_ value: Double) {
        if value == 0 {
            if value.sign == .minus {
                ensureCapacity(2)
                buffer[count] = 0x2D
                buffer[count &+ 1] = 0x30
                count &+= 2
            } else {
                writeByte(0x30)
            }
            return
        }
        let absVal = value.magnitude
        if absVal < 9_007_199_254_740_992.0 {
            let truncated = value.rounded(.towardZero)
            if truncated == value {
                writeInt64(Int64(truncated))
                return
            }
        }
        ensureCapacity(32)
        count &+= RyuDouble.write(value, to: buffer.advanced(by: count))
    }

    /// Writes a pre-validated finite `Float`.
    @inlinable @inline(__always)
    mutating func writeFiniteFloat(_ value: Float) {
        if value == 0 {
            if value.sign == .minus {
                ensureCapacity(2)
                buffer[count] = 0x2D
                buffer[count &+ 1] = 0x30
                count &+= 2
            } else {
                writeByte(0x30)
            }
            return
        }
        let absVal = value.magnitude
        if absVal < 16_777_216.0 {
            let truncated = value.rounded(.towardZero)
            if truncated == value {
                writeInt64(Int64(truncated))
                return
            }
        }
        var str = String(value)
        str.withUTF8 { utf8 in
            let len = utf8.count
            ensureCapacity(len)
            if let base = utf8.baseAddress {
                memcpy(buffer.advanced(by: count), base, len)
            }
            count &+= len
        }
    }

    // MARK: - String & Key Escaping (Speculative Short Copy + SWAR 8-Byte Scan)

    /// Writes optional `,` + `"` + escaped `key` + `":` in one fused operation.
    @inlinable @inline(__always)
    mutating func writeKeyElement(_ key: String, leadingComma: Bool) {
        var copy = key
        copy.withUTF8 { utf8 in
            let len = utf8.count
            ensureCapacity(len &+ 4)
            var dstPos = count
            if leadingComma {
                buffer[dstPos] = 0x2C // ','
                dstPos &+= 1
            }
            buffer[dstPos] = 0x22 // '"'
            dstPos &+= 1

            guard len > 0, let src = utf8.baseAddress else {
                buffer[dstPos] = 0x22
                buffer[dstPos &+ 1] = 0x3A
                count = dstPos &+ 2
                return
            }

            if len <= 24 && escapeOptions.isEmpty {
                var i = 0
                while i < len {
                    let b = src[i]
                    if b < 0x20 || b == 0x22 || b == 0x5C {
                        count = dstPos
                        writeEscapedTail(src: src, len: len, from: i)
                        ensureCapacity(2)
                        buffer[count] = 0x22
                        buffer[count &+ 1] = 0x3A
                        count &+= 2
                        return
                    }
                    buffer[dstPos] = b
                    dstPos &+= 1
                    i &+= 1
                }
                buffer[dstPos] = 0x22
                buffer[dstPos &+ 1] = 0x3A
                count = dstPos &+ 2
                return
            }

            count = dstPos
            writeStringBody(src: src, len: len)
            ensureCapacity(2)
            buffer[count] = 0x22
            buffer[count &+ 1] = 0x3A
            count &+= 2
        }
    }

    @inlinable @inline(__always)
    mutating func writeString(_ string: String) {
        var copy = string
        copy.withUTF8 { utf8 in
            writeStringUTF8(utf8)
        }
    }

    @inlinable @inline(__always)
    mutating func writeStringUTF8(_ utf8: UnsafeBufferPointer<UInt8>) {
        let len = utf8.count
        ensureCapacity(len &+ 2)
        var dstPos = count
        buffer[dstPos] = 0x22 // '"'
        dstPos &+= 1

        guard len > 0, let src = utf8.baseAddress else {
            buffer[dstPos] = 0x22
            count = dstPos &+ 1
            return
        }

        // Speculative single-pass copy for short strings (avoids libc memcpy call overhead).
        if len <= 24 && escapeOptions.isEmpty {
            var i = 0
            while i < len {
                let b = src[i]
                if b < 0x20 || b == 0x22 || b == 0x5C {
                    count = dstPos
                    writeEscapedTail(src: src, len: len, from: i)
                    ensureCapacity(1)
                    buffer[count] = 0x22
                    count &+= 1
                    return
                }
                buffer[dstPos] = b
                dstPos &+= 1
                i &+= 1
            }
            buffer[dstPos] = 0x22
            count = dstPos &+ 1
            return
        }

        count = dstPos
        writeStringBody(src: src, len: len)
        ensureCapacity(1)
        buffer[count] = 0x22
        count &+= 1
    }

    @inlinable @inline(__always)
    mutating func writeStringBody(src: UnsafePointer<UInt8>, len: Int) {
        let options = escapeOptions
        if options.isEmpty {
            var chunkStart = 0
            var i = 0
            while i < len {
                while i &+ 8 <= len {
                    let word = UnsafeRawPointer(src.advanced(by: i)).loadUnaligned(as: UInt64.self)
                    let lowCtrl = (word &- 0x2020_2020_2020_2020) & ~word
                    let xQuote = word ^ 0x2222_2222_2222_2222
                    let hasQuote = (xQuote &- 0x0101_0101_0101_0101) & ~xQuote
                    let xSlash = word ^ 0x5C5C_5C5C_5C5C_5C5C
                    let hasSlash = (xSlash &- 0x0101_0101_0101_0101) & ~xSlash
                    let special = (lowCtrl | hasQuote | hasSlash) & 0x8080_8080_8080_8080
                    if special == 0 {
                        i &+= 8
                        continue
                    }
                    #if _endian(little)
                    i &+= special.trailingZeroBitCount >> 3
                    #endif
                    break
                }
                while i < len {
                    let b = src[i]
                    if b >= 0x20 && b != 0x22 && b != 0x5C {
                        i &+= 1
                        continue
                    }
                    let plainLen = i &- chunkStart
                    if plainLen > 0 {
                        ensureCapacity(plainLen &+ 6)
                        memcpy(buffer.advanced(by: count), src.advanced(by: chunkStart), plainLen)
                        count &+= plainLen
                    } else {
                        ensureCapacity(6)
                    }
                    writeEscapedByte(b)
                    i &+= 1
                    chunkStart = i
                    break
                }
            }
            let remLen = len &- chunkStart
            if remLen > 0 {
                ensureCapacity(remLen)
                memcpy(buffer.advanced(by: count), src.advanced(by: chunkStart), remLen)
                count &+= remLen
            }
            return
        }
        writeStringBodyWithOptions(src: src, len: len, options: options)
    }

    @usableFromInline
    @inline(never)
    mutating func writeStringBodyWithOptions(src: UnsafePointer<UInt8>, len: Int, options: StringEscapeOptions) {
        let escapeSlash = options.contains(.escapeSlashes)
        let escapeUni = options.contains(.escapeUnicode)
        var chunkStart = 0
        var i = 0

        while i < len {
            let b = src[i]
            if b >= 0x20 && b != 0x22 && b != 0x5C && (!escapeSlash || b != 0x2F) && (!escapeUni || b < 0x80) {
                i &+= 1
                continue
            }
            let plainLen = i &- chunkStart
            if plainLen > 0 {
                ensureCapacity(plainLen &+ 12)
                memcpy(buffer.advanced(by: count), src.advanced(by: chunkStart), plainLen)
                count &+= plainLen
            } else {
                ensureCapacity(12)
            }
            if b < 0x80 {
                writeEscapedByte(b)
                i &+= 1
            } else {
                i = writeEscapedUTF8Scalar(src: src, len: len, at: i)
            }
            chunkStart = i
        }
        let remLen = len &- chunkStart
        if remLen > 0 {
            ensureCapacity(remLen)
            memcpy(buffer.advanced(by: count), src.advanced(by: chunkStart), remLen)
            count &+= remLen
        }
    }

    @usableFromInline
    @inline(__always)
    mutating func writeUnicodeEscapeUnit(_ unit: UInt16) {
        Self.hexTable.withUTF8Buffer { hex in
            buffer[count] = 0x5C
            buffer[count &+ 1] = 0x75
            buffer[count &+ 2] = hex[Int((unit >> 12) & 0x0F)]
            buffer[count &+ 3] = hex[Int((unit >> 8) & 0x0F)]
            buffer[count &+ 4] = hex[Int((unit >> 4) & 0x0F)]
            buffer[count &+ 5] = hex[Int(unit & 0x0F)]
        }
        count &+= 6
    }

    @usableFromInline
    mutating func writeEscapedUTF8Scalar(src: UnsafePointer<UInt8>, len: Int, at index: Int) -> Int {
        let b0 = src[index]
        let scalar: UInt32
        let nextIndex: Int
        if b0 >= 0xC2 && b0 <= 0xDF && index &+ 1 < len {
            scalar = (UInt32(b0 & 0x1F) &<< 6) | UInt32(src[index &+ 1] & 0x3F)
            nextIndex = index &+ 2
        } else if b0 >= 0xE0 && b0 <= 0xEF && index &+ 2 < len {
            scalar = (UInt32(b0 & 0x0F) &<< 12)
                | (UInt32(src[index &+ 1] & 0x3F) &<< 6)
                | UInt32(src[index &+ 2] & 0x3F)
            nextIndex = index &+ 3
        } else if b0 >= 0xF0 && b0 <= 0xF4 && index &+ 3 < len {
            scalar = (UInt32(b0 & 0x07) &<< 18)
                | (UInt32(src[index &+ 1] & 0x3F) &<< 12)
                | (UInt32(src[index &+ 2] & 0x3F) &<< 6)
                | UInt32(src[index &+ 3] & 0x3F)
            nextIndex = index &+ 4
        } else {
            scalar = 0xFFFD
            nextIndex = index &+ 1
        }

        if scalar <= 0xFFFF {
            writeUnicodeEscapeUnit(UInt16(truncatingIfNeeded: scalar))
        } else {
            let adj = scalar &- 0x10000
            let hi = UInt16(0xD800 &+ (adj >> 10))
            let lo = UInt16(0xDC00 &+ (adj & 0x3FF))
            writeUnicodeEscapeUnit(hi)
            writeUnicodeEscapeUnit(lo)
        }
        return nextIndex
    }

    @usableFromInline
    @inline(never)
    mutating func writeEscapedTail(src: UnsafePointer<UInt8>, len: Int, from start: Int) {
        var i = start
        while i < len {
            let b = src[i]
            if b >= 0x20 && b != 0x22 && b != 0x5C && (!escapeSlashes || b != 0x2F) {
                ensureCapacity(1)
                buffer[count] = b
                count &+= 1
            } else {
                ensureCapacity(6)
                writeEscapedByte(b)
            }
            i &+= 1
        }
    }

    @inlinable @inline(__always)
    mutating func writeEscapedByte(_ b: UInt8) {
        switch b {
        case 0x22: buffer[count] = 0x5C; buffer[count &+ 1] = 0x22; count &+= 2
        case 0x5C: buffer[count] = 0x5C; buffer[count &+ 1] = 0x5C; count &+= 2
        case 0x2F: buffer[count] = 0x5C; buffer[count &+ 1] = 0x2F; count &+= 2
        case 0x08: buffer[count] = 0x5C; buffer[count &+ 1] = 0x62; count &+= 2
        case 0x0C: buffer[count] = 0x5C; buffer[count &+ 1] = 0x66; count &+= 2
        case 0x0A: buffer[count] = 0x5C; buffer[count &+ 1] = 0x6E; count &+= 2
        case 0x0D: buffer[count] = 0x5C; buffer[count &+ 1] = 0x72; count &+= 2
        case 0x09: buffer[count] = 0x5C; buffer[count &+ 1] = 0x74; count &+= 2
        default:
            Self.hexTable.withUTF8Buffer { hex in
                buffer[count] = 0x5C
                buffer[count &+ 1] = 0x75
                buffer[count &+ 2] = 0x30
                buffer[count &+ 3] = 0x30
                buffer[count &+ 4] = hex[Int(b >> 4)]
                buffer[count &+ 5] = hex[Int(b & 0x0F)]
            }
            count &+= 6
        }
    }

    @usableFromInline
    mutating func writeJSONValue(_ value: JSONValue, sortedKeys: Bool = false) throws {
        switch value {
        case .null:
            writeNull()
        case .bool(let b):
            writeBool(b)
        case .number(let n):
            guard n.isFinite else {
                throw DirectJSONError.invalidNumber(offset: count)
            }
            writeFiniteDouble(n)
        case .string(let s):
            writeString(s)
        case .array(let arr):
            writeByte(0x5B)
            var first = true
            for elem in arr {
                if !first { writeByte(0x2C) }
                first = false
                try writeJSONValue(elem, sortedKeys: sortedKeys)
            }
            writeByte(0x5D)
        case .object(let dict):
            writeByte(0x7B)
            var first = true
            if sortedKeys {
                for key in dict.keys.sorted() {
                    writeKeyElement(key, leadingComma: !first)
                    first = false
                    try writeJSONValue(dict[key]!, sortedKeys: true)
                }
            } else {
                for (key, val) in dict {
                    writeKeyElement(key, leadingComma: !first)
                    first = false
                    try writeJSONValue(val, sortedKeys: false)
                }
            }
            writeByte(0x7D)
        }
    }
}

// MARK: - Public DirectJSONWriter

/// High-performance, pure-Swift UTF-8 JSON byte writer.
///
/// Writes directly into a single contiguous raw byte buffer using speculative
/// short-string copying, SWAR 8-byte string escape scanning, two-digit table
/// integer formatting, Ryu `Double` formatting, and zero-copy `Data` handoff.
public final class DirectJSONWriter {
    @usableFromInline var raw: RawJSONBuffer

    /// Whether forward slashes (`/`) are escaped as `\/`.
    public var escapeSlashes: Bool { raw.escapeSlashes }
    /// Whether non-ASCII Unicode scalars are escaped as `\uXXXX` (and UTF-16 surrogate pairs).
    public var escapeUnicode: Bool { raw.escapeUnicode }

    public init(initialCapacity: Int = 4096, escapeSlashes: Bool = false, escapeUnicode: Bool = false) {
        self.raw = RawJSONBuffer(initialCapacity: initialCapacity, escapeSlashes: escapeSlashes, escapeUnicode: escapeUnicode)
    }

    deinit {
        raw.deallocate()
    }

    /// Ensures space for at least `additional` more bytes.
    @inlinable @inline(__always)
    public func ensureCapacity(_ additional: Int) {
        raw.ensureCapacity(additional)
    }

    /// Consumes the internal buffer and returns a `Data` without copying.
    /// Safe to reuse afterward: any subsequent write allocates a fresh buffer.
    public func finishData() -> Data {
        raw.finishData()
    }

    /// Copies the currently written bytes into a `Data` without consuming the buffer.
    public func copyData() -> Data {
        raw.copyData()
    }

    /// Resets the write cursor to zero while retaining the allocated buffer.
    public func reset() {
        raw.reset()
    }

    @inlinable @inline(__always)
    public func writeByte(_ byte: UInt8) {
        raw.writeByte(byte)
    }

    @inlinable @inline(__always)
    public func writeRawASCII(_ literal: StaticString) {
        raw.writeRawASCII(literal)
    }

    /// Appends pre-validated raw UTF-8 JSON bytes verbatim without escaping or re-parsing.
    ///
    /// The caller is responsible for ensuring `utf8` contains valid UTF-8 JSON tokens
    /// appropriate for the current position in the output stream.
    @inlinable @inline(__always)
    public func writeRawJSON(_ utf8: UnsafeBufferPointer<UInt8>) {
        if let base = utf8.baseAddress, utf8.count > 0 {
            raw.writeRawBytes(base, count: utf8.count)
        }
    }

    /// Appends pre-validated raw UTF-8 JSON bytes from `data` verbatim without escaping
    /// or re-parsing.
    ///
    /// The caller is responsible for ensuring `data` contains valid UTF-8 JSON tokens
    /// appropriate for the current position in the output stream.
    @inlinable @inline(__always)
    public func writeRawJSON(_ data: Data) {
        guard !data.isEmpty else { return }
        data.withUnsafeBytes { bytes in
            if let base = bytes.baseAddress?.assumingMemoryBound(to: UInt8.self) {
                raw.writeRawBytes(base, count: bytes.count)
            }
        }
    }

    /// Writes a pre-validated `PopJSONDocument.Value` subtree directly from its tape
    /// into this writer without allocating an intermediate `Data`, preserving numeric
    /// tokens losslessly and honoring `escapeSlashes` and `escapeUnicode`.
    public func writeDocumentValue(_ value: PopJSONDocument.Value) {
        value.storage.writeCompactJSON(at: value.index, into: &raw)
    }

    /// Writes a pre-validated `PopJSONDocument` directly from its tape into this writer
    /// without allocating an intermediate `Data`, preserving numeric tokens losslessly
    /// and honoring `escapeSlashes` and `escapeUnicode`.
    public func writeDocument(_ document: PopJSONDocument) {
        writeDocumentValue(document.root)
    }

    @inlinable @inline(__always)
    public func writeNull() {
        raw.writeNull()
    }

    @inlinable @inline(__always)
    public func writeBool(_ value: Bool) {
        raw.writeBool(value)
    }

    @inlinable @inline(__always)
    public func writeInt64(_ value: Int64) {
        raw.writeInt64(value)
    }

    @inlinable @inline(__always)
    public func writeInt(_ value: Int) {
        raw.writeInt(value)
    }

    @inlinable @inline(__always)
    public func writeUInt64(_ value: UInt64) {
        raw.writeUInt64(value)
    }

    @available(macOS 15.0, iOS 18.0, watchOS 11.0, tvOS 18.0, visionOS 2.0, *)
    @inlinable
    public func writeInt128(_ value: Int128) {
        raw.writeInt128(value)
    }

    @available(macOS 15.0, iOS 18.0, watchOS 11.0, tvOS 18.0, visionOS 2.0, *)
    @inlinable
    public func writeUInt128(_ value: UInt128) {
        raw.writeUInt128(value)
    }

    @inlinable
    public func writeDouble(_ value: Double) throws {
        guard value.isFinite else {
            throw DirectJSONError.invalidNumber(offset: raw.count)
        }
        raw.writeFiniteDouble(value)
    }

    @inlinable
    public func writeFloat(_ value: Float) throws {
        guard value.isFinite else {
            throw DirectJSONError.invalidNumber(offset: raw.count)
        }
        raw.writeFiniteFloat(value)
    }

    @inlinable @inline(__always)
    public func writeString(_ string: String) {
        raw.writeString(string)
    }

    @inlinable @inline(__always)
    public func writeStringUTF8(_ utf8: UnsafeBufferPointer<UInt8>) {
        raw.writeStringUTF8(utf8)
    }

    public func writeJSONValue(_ value: JSONValue, sortedKeys: Bool = false) throws {
        try raw.writeJSONValue(value, sortedKeys: sortedKeys)
    }
}

extension JSONValue {
    /// Serializes this `JSONValue` directly to UTF-8 JSON bytes without `JSONEncoder`.
    public func encodeDirect(
        sortedKeys: Bool = false,
        escapeSlashes: Bool = false,
        escapeUnicode: Bool = false
    ) throws -> Data {
        var raw = RawJSONBuffer(initialCapacity: 512, escapeSlashes: escapeSlashes, escapeUnicode: escapeUnicode)
        defer { raw.deallocate() }
        try raw.writeJSONValue(self, sortedKeys: sortedKeys)
        return raw.finishData()
    }
}
