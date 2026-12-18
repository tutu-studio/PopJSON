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

/// Shared low-level UTF-8, SWAR ASCII, RFC 8259 escape/number validation, and
/// exact IEEE-754 float finalization primitives used by `DirectJSONParser` and
/// `PopJSONDecoder`.
@usableFromInline
enum JSONByteScanner {
    /// Advances `cursor` in 8-byte SWAR chunks while every byte is printable
    /// ASCII (`0x20...0x7F`) and neither `"` (`0x22`) nor `\` (`0x5C`).
    /// On little-endian targets, jumps directly to the first special byte inside
    /// the terminating chunk.
    @inline(__always)
    static func skipPlainASCII8(
        bytes: UnsafePointer<UInt8>,
        count: Int,
        cursor: inout Int
    ) {
        let rawBase = UnsafeRawPointer(bytes)
        while cursor &+ 8 <= count {
            let word = rawBase.loadUnaligned(fromByteOffset: cursor, as: UInt64.self)
            let q = word ^ 0x2222_2222_2222_2222
            let b = word ^ 0x5C5C_5C5C_5C5C_5C5C
            let hasQuote = (q &- 0x0101_0101_0101_0101) & ~q
            let hasBackslash = (b &- 0x0101_0101_0101_0101) & ~b
            // `word | (word &- 0x20..20)` sets bit 7 iff a byte is >= 0x80 or < 0x20.
            let special = (word | (word &- 0x2020_2020_2020_2020) | hasQuote | hasBackslash) & 0x8080_8080_8080_8080
            if special == 0 {
                cursor &+= 8
                continue
            }
            #if _endian(little)
            cursor &+= special.trailingZeroBitCount >> 3
            #endif
            return
        }
    }

    /// Validates a contiguous run of multibyte UTF-8 sequences (RFC 3629)
    /// starting at `cursor` until an ASCII byte (`< 0x80`) or end-of-buffer.
    @inline(__always)
    static func validateUTF8Run(
        bytes: UnsafePointer<UInt8>,
        count: Int,
        cursor: inout Int
    ) throws {
        while cursor < count {
            let first = bytes[cursor]
            if first < 0x80 {
                return
            }
            // Fast path for common 3-byte BMP scalars (CJK, Hiragana, Katakana, Hangul, symbols).
            if first >= 0xE1 && first <= 0xEF && first != 0xED {
                guard cursor &+ 3 <= count,
                      (bytes[cursor &+ 1] & 0xC0) == 0x80,
                      (bytes[cursor &+ 2] & 0xC0) == 0x80 else {
                    throw DirectJSONError.invalidUTF8
                }
                cursor &+= 3
                continue
            }
            if first >= 0xC2 && first <= 0xDF {
                guard cursor &+ 2 <= count,
                      (bytes[cursor &+ 1] & 0xC0) == 0x80 else {
                    throw DirectJSONError.invalidUTF8
                }
                cursor &+= 2
                continue
            }
            if first == 0xE0 {
                guard cursor &+ 3 <= count,
                      bytes[cursor &+ 1] >= 0xA0 && bytes[cursor &+ 1] <= 0xBF,
                      (bytes[cursor &+ 2] & 0xC0) == 0x80 else {
                    throw DirectJSONError.invalidUTF8
                }
                cursor &+= 3
                continue
            }
            if first == 0xED {
                guard cursor &+ 3 <= count,
                      bytes[cursor &+ 1] >= 0x80 && bytes[cursor &+ 1] <= 0x9F,
                      (bytes[cursor &+ 2] & 0xC0) == 0x80 else {
                    throw DirectJSONError.invalidUTF8
                }
                cursor &+= 3
                continue
            }
            if first >= 0xF0 && first <= 0xF4 {
                guard cursor &+ 4 <= count else {
                    throw DirectJSONError.invalidUTF8
                }
                let second = bytes[cursor &+ 1]
                if first == 0xF0 {
                    guard second >= 0x90 && second <= 0xBF else { throw DirectJSONError.invalidUTF8 }
                } else if first == 0xF4 {
                    guard second >= 0x80 && second <= 0x8F else { throw DirectJSONError.invalidUTF8 }
                } else {
                    guard (second & 0xC0) == 0x80 else { throw DirectJSONError.invalidUTF8 }
                }
                guard (bytes[cursor &+ 2] & 0xC0) == 0x80,
                      (bytes[cursor &+ 3] & 0xC0) == 0x80 else {
                    throw DirectJSONError.invalidUTF8
                }
                cursor &+= 4
                continue
            }
            throw DirectJSONError.invalidUTF8
        }
    }

    /// Validates a single RFC 8259 escape sequence starting at the `\` byte and
    /// advances `cursor` past it (including valid UTF-16 surrogate pairs).
    @inline(__always)
    static func validateEscape(
        bytes: UnsafePointer<UInt8>,
        count: Int,
        cursor: inout Int
    ) throws {
        let escapeStart = cursor
        cursor &+= 1 // skip '\'
        guard cursor < count else {
            throw DirectJSONError.invalidEscape(offset: escapeStart)
        }
        let esc = bytes[cursor]
        cursor &+= 1
        switch esc {
        case 0x22, 0x5C, 0x2F, 0x62, 0x66, 0x6E, 0x72, 0x74:
            return
        case 0x75:
            let unit = try parseValidatedHex4(bytes: bytes, count: count, cursor: &cursor, errorOffset: escapeStart)
            if unit >= 0xD800 && unit <= 0xDBFF {
                guard cursor &+ 6 <= count,
                      bytes[cursor] == 0x5C,
                      bytes[cursor &+ 1] == 0x75 else {
                    throw DirectJSONError.invalidEscape(offset: escapeStart)
                }
                cursor &+= 2
                let low = try parseValidatedHex4(bytes: bytes, count: count, cursor: &cursor, errorOffset: escapeStart)
                guard low >= 0xDC00 && low <= 0xDFFF else {
                    throw DirectJSONError.invalidEscape(offset: escapeStart)
                }
            } else if unit >= 0xDC00 && unit <= 0xDFFF {
                throw DirectJSONError.invalidEscape(offset: escapeStart)
            }
        default:
            throw DirectJSONError.invalidEscape(offset: escapeStart)
        }
    }

    /// Validates an RFC 8259 JSON number starting at `cursor`, advances `cursor`
    /// past it, and returns `true` iff it contains a fraction or exponent.
    @inline(__always)
    static func scanNumber(
        bytes: UnsafePointer<UInt8>,
        count: Int,
        cursor: inout Int
    ) throws -> Bool {
        let start = cursor
        var isFloat = false
        if bytes[cursor] == 0x2D {
            cursor &+= 1
            guard cursor < count else { throw DirectJSONError.invalidNumber(offset: start) }
        }
        let first = bytes[cursor]
        if first == 0x30 {
            cursor &+= 1
            if cursor < count, bytes[cursor] >= 0x30, bytes[cursor] <= 0x39 {
                throw DirectJSONError.invalidNumber(offset: start)
            }
        } else if first >= 0x31 && first <= 0x39 {
            cursor &+= 1
            while cursor < count, (bytes[cursor] &- 0x30) <= 9 { cursor &+= 1 }
        } else {
            throw DirectJSONError.invalidNumber(offset: start)
        }
        if cursor < count, bytes[cursor] == 0x2E {
            isFloat = true
            cursor &+= 1
            guard cursor < count, (bytes[cursor] &- 0x30) <= 9 else {
                throw DirectJSONError.invalidNumber(offset: start)
            }
            while cursor < count, (bytes[cursor] &- 0x30) <= 9 { cursor &+= 1 }
        }
        if cursor < count, bytes[cursor] == 0x65 || bytes[cursor] == 0x45 {
            isFloat = true
            cursor &+= 1
            if cursor < count, bytes[cursor] == 0x2B || bytes[cursor] == 0x2D {
                cursor &+= 1
            }
            guard cursor < count, (bytes[cursor] &- 0x30) <= 9 else {
                throw DirectJSONError.invalidNumber(offset: start)
            }
            while cursor < count, (bytes[cursor] &- 0x30) <= 9 { cursor &+= 1 }
        }
        return isFloat
    }

    /// Finalizes a scanned decimal number into an exact IEEE-754 `Double` using
    /// the single-rounding power-of-10 fast path, Eisel-Lemire, or exact stdlib
    /// fallback (rejecting non-finite overflow).
    @inlinable
    @inline(__always)
    static func finalizeDouble(
        bytes: UnsafePointer<UInt8>,
        start: Int,
        end: Int,
        mantissa: UInt64,
        sigDigits: Int,
        exp10: Int,
        isNegative: Bool,
        truncated: Bool,
        expOverflowed: Bool
    ) throws -> Double {
        if !expOverflowed {
            if !truncated && sigDigits <= 15 && exp10 >= -22 && exp10 <= 22 {
                let value = exp10 >= 0
                    ? Double(mantissa) * DirectJSONParser.powerOf10(exp10)
                    : Double(mantissa) / DirectJSONParser.powerOf10(-exp10)
                return isNegative ? -value : value
            }
            if let fast = EiselLemire.parse(
                mantissa: mantissa,
                exp10: exp10,
                isNegative: isNegative,
                truncated: truncated
            ) {
                return fast
            }
        }
        return try parseExactDoubleFallback(bytes: bytes, start: start, end: end)
    }

    @usableFromInline
    @inline(never)
    static func parseExactDoubleFallback(
        bytes: UnsafePointer<UInt8>,
        start: Int,
        end: Int
    ) throws -> Double {
        let text = String(
            decoding: UnsafeBufferPointer(start: bytes.advanced(by: start), count: end &- start),
            as: UTF8.self
        )
        guard let value = Double(text), value.isFinite else {
            throw DirectJSONError.invalidNumber(offset: start)
        }
        return value
    }

    @usableFromInline
    static func floatPowerOf10(_ exp: Int) -> Float {
        switch exp {
        case 0: return 1e0
        case 1: return 1e1
        case 2: return 1e2
        case 3: return 1e3
        case 4: return 1e4
        case 5: return 1e5
        case 6: return 1e6
        case 7: return 1e7
        case 8: return 1e8
        case 9: return 1e9
        case 10: return 1e10
        default: return 1e0
        }
    }

    /// Finalizes a scanned decimal number into an exact single-rounding IEEE-754
    /// `Float` using the exact power-of-10 fast path (`5^10 < 2^24`), Eisel-Lemire
    /// binary32, or exact `Float(String)` fallback (rejecting non-finite overflow).
    @inlinable
    @inline(__always)
    static func finalizeFloat(
        bytes: UnsafePointer<UInt8>,
        start: Int,
        end: Int,
        mantissa: UInt64,
        sigDigits: Int,
        exp10: Int,
        isNegative: Bool,
        truncated: Bool,
        expOverflowed: Bool
    ) throws -> Float {
        if !expOverflowed {
            if !truncated && sigDigits <= 7 && exp10 >= -10 && exp10 <= 10 {
                let value = exp10 >= 0
                    ? Float(mantissa) * floatPowerOf10(exp10)
                    : Float(mantissa) / floatPowerOf10(-exp10)
                return isNegative ? -value : value
            }
            if let fast = EiselLemire.parseFloat(
                mantissa: mantissa,
                exp10: exp10,
                isNegative: isNegative,
                truncated: truncated
            ) {
                return fast
            }
        }
        return try parseExactFloatFallback(bytes: bytes, start: start, end: end)
    }

    @usableFromInline
    @inline(never)
    static func parseExactFloatFallback(
        bytes: UnsafePointer<UInt8>,
        start: Int,
        end: Int
    ) throws -> Float {
        let text = String(
            decoding: UnsafeBufferPointer(start: bytes.advanced(by: start), count: end &- start),
            as: UTF8.self
        )
        guard let value = Float(text), value.isFinite else {
            throw DirectJSONError.typeMismatch(expected: "Float")
        }
        return value
    }

    /// Parses a pre-validated RFC 8259 decimal token (including fractional and
    /// exponent forms like `9007199254740993.0` or `90071992547409930e-1`) into an
    /// exact unsigned 64-bit integer magnitude without routing through `Double`.
    /// Returns `nil` if the token has a non-zero fractional part or overflows `UInt64`.
    @usableFromInline
    @inline(never)
    static func parseExactDecimalMagnitude(
        bytes: UnsafePointer<UInt8>,
        start: Int,
        end: Int
    ) -> (isNegative: Bool, magnitude: UInt64)? {
        var p = start
        let isNeg: Bool
        if p < end, bytes[p] == 0x2D {
            isNeg = true
            p &+= 1
        } else {
            isNeg = false
        }

        var sig: UInt64 = 0
        var pendingZeros = 0
        var trailingExp: Int64 = 0

        // Integer digits.
        while p < end {
            let d = bytes[p] &- 0x30
            if d > 9 { break }
            if d == 0 {
                if sig != 0 {
                    if pendingZeros < 20 { pendingZeros &+= 1 }
                    trailingExp &+= 1
                }
            } else if sig == 0 {
                sig = UInt64(d)
            } else {
                if pendingZeros >= 20 { return nil }
                while pendingZeros > 0 {
                    let (m, ov) = sig.multipliedReportingOverflow(by: 10)
                    if ov { return nil }
                    sig = m
                    pendingZeros &-= 1
                }
                let (m1, ov1) = sig.multipliedReportingOverflow(by: 10)
                let (m2, ov2) = m1.addingReportingOverflow(UInt64(d))
                if ov1 || ov2 { return nil }
                sig = m2
                trailingExp = 0
            }
            p &+= 1
        }

        // Fractional digits.
        if p < end, bytes[p] == 0x2E {
            p &+= 1
            var fracPos: Int64 = 0
            while p < end {
                let d = bytes[p] &- 0x30
                if d > 9 { break }
                fracPos &+= 1
                if d == 0 {
                    if sig != 0 && pendingZeros < 20 {
                        pendingZeros &+= 1
                    }
                } else if sig == 0 {
                    sig = UInt64(d)
                    trailingExp = -fracPos
                } else {
                    if pendingZeros >= 20 { return nil }
                    while pendingZeros > 0 {
                        let (m, ov) = sig.multipliedReportingOverflow(by: 10)
                        if ov { return nil }
                        sig = m
                        pendingZeros &-= 1
                    }
                    let (m1, ov1) = sig.multipliedReportingOverflow(by: 10)
                    let (m2, ov2) = m1.addingReportingOverflow(UInt64(d))
                    if ov1 || ov2 { return nil }
                    sig = m2
                    trailingExp = -fracPos
                }
                p &+= 1
            }
        }

        // Any signed or unsigned representation of zero is an exact integer regardless of exponent.
        if sig == 0 {
            return (isNeg, 0)
        }

        // Exponent digits.
        var parsedExp: Int64 = 0
        var expNeg = false
        var expOverflowed = false
        if p < end, bytes[p] == 0x65 || bytes[p] == 0x45 {
            p &+= 1
            if p < end {
                if bytes[p] == 0x2D { expNeg = true; p &+= 1 }
                else if bytes[p] == 0x2B { p &+= 1 }
            }
            while p < end {
                let d = bytes[p] &- 0x30
                if d > 9 { break }
                if parsedExp < 10_000_000_000 {
                    parsedExp = parsedExp &* 10 &+ Int64(d)
                } else {
                    expOverflowed = true
                }
                p &+= 1
            }
        }

        if expOverflowed { return nil }
        let finalExp = trailingExp &+ (expNeg ? -parsedExp : parsedExp)
        guard finalExp >= 0 && finalExp <= 19 else {
            return nil
        }

        var mag = sig
        var remaining = finalExp
        while remaining > 0 {
            let (m, ov) = mag.multipliedReportingOverflow(by: 10)
            if ov { return nil }
            mag = m
            remaining &-= 1
        }
        return (isNeg, mag)
    }

    /// Parses a pre-validated RFC 8259 decimal token into an exact unsigned
    /// 128-bit integer magnitude without routing through floating point.
    /// Returns `nil` if the token has a non-zero fractional part or overflows `UInt128`.
    @available(macOS 15.0, iOS 18.0, watchOS 11.0, tvOS 18.0, visionOS 2.0, *)
    @usableFromInline
    @inline(never)
    static func parseExactDecimalMagnitude128(
        bytes: UnsafePointer<UInt8>,
        start: Int,
        end: Int
    ) -> (isNegative: Bool, magnitude: UInt128)? {
        var p = start
        let isNeg: Bool
        if p < end, bytes[p] == 0x2D {
            isNeg = true
            p &+= 1
        } else {
            isNeg = false
        }

        var sig: UInt128 = 0
        var pendingZeros = 0
        var trailingExp: Int64 = 0

        while p < end {
            let d = bytes[p] &- 0x30
            if d > 9 { break }
            if d == 0 {
                if sig != 0 {
                    if pendingZeros < 40 { pendingZeros &+= 1 }
                    trailingExp &+= 1
                }
            } else if sig == 0 {
                sig = UInt128(d)
            } else {
                if pendingZeros >= 40 { return nil }
                while pendingZeros > 0 {
                    let (m, ov) = sig.multipliedReportingOverflow(by: 10)
                    if ov { return nil }
                    sig = m
                    pendingZeros &-= 1
                }
                let (m1, ov1) = sig.multipliedReportingOverflow(by: 10)
                let (m2, ov2) = m1.addingReportingOverflow(UInt128(d))
                if ov1 || ov2 { return nil }
                sig = m2
                trailingExp = 0
            }
            p &+= 1
        }

        if p < end, bytes[p] == 0x2E {
            p &+= 1
            var fracPos: Int64 = 0
            while p < end {
                let d = bytes[p] &- 0x30
                if d > 9 { break }
                fracPos &+= 1
                if d == 0 {
                    if sig != 0 && pendingZeros < 40 {
                        pendingZeros &+= 1
                    }
                } else if sig == 0 {
                    sig = UInt128(d)
                    trailingExp = -fracPos
                } else {
                    if pendingZeros >= 40 { return nil }
                    while pendingZeros > 0 {
                        let (m, ov) = sig.multipliedReportingOverflow(by: 10)
                        if ov { return nil }
                        sig = m
                        pendingZeros &-= 1
                    }
                    let (m1, ov1) = sig.multipliedReportingOverflow(by: 10)
                    let (m2, ov2) = m1.addingReportingOverflow(UInt128(d))
                    if ov1 || ov2 { return nil }
                    sig = m2
                    trailingExp = -fracPos
                }
                p &+= 1
            }
        }

        if sig == 0 {
            return (isNeg, 0)
        }

        var parsedExp: Int64 = 0
        var expNeg = false
        var expOverflowed = false
        if p < end, bytes[p] == 0x65 || bytes[p] == 0x45 {
            p &+= 1
            if p < end {
                if bytes[p] == 0x2D { expNeg = true; p &+= 1 }
                else if bytes[p] == 0x2B { p &+= 1 }
            }
            while p < end {
                let d = bytes[p] &- 0x30
                if d > 9 { break }
                if parsedExp < 10_000_000_000 {
                    parsedExp = parsedExp &* 10 &+ Int64(d)
                } else {
                    expOverflowed = true
                }
                p &+= 1
            }
        }

        if expOverflowed { return nil }
        let finalExp = trailingExp &+ (expNeg ? -parsedExp : parsedExp)
        guard finalExp >= 0 && finalExp <= 38 else {
            return nil
        }

        var mag = sig
        var remaining = finalExp
        while remaining > 0 {
            let (m, ov) = mag.multipliedReportingOverflow(by: 10)
            if ov { return nil }
            mag = m
            remaining &-= 1
        }
        return (isNeg, mag)
    }

    /// Computes an overflow-safe doubled capacity `>= minCapacity`.
    @inline(__always)
    static func grownCapacity(current: Int, minCapacity: Int, floor: Int = 512) -> Int {
        var newCap = max(floor, current)
        while newCap < minCapacity {
            let (doubled, overflow) = newCap.multipliedReportingOverflow(by: 2)
            if overflow || doubled <= newCap {
                return minCapacity
            }
            newCap = doubled
        }
        return newCap
    }

    @inline(__always)
    static func hexValue(_ byte: UInt8) -> UInt8? {
        switch byte {
        case 0x30...0x39: return byte &- 0x30
        case 0x41...0x46: return byte &- 0x41 &+ 10
        case 0x61...0x66: return byte &- 0x61 &+ 10
        default: return nil
        }
    }

    @inline(__always)
    static func parseValidatedHex4(
        bytes: UnsafePointer<UInt8>,
        count: Int,
        cursor: inout Int,
        errorOffset: Int
    ) throws -> UInt16 {
        guard cursor &+ 4 <= count,
              let h0 = hexValue(bytes[cursor]),
              let h1 = hexValue(bytes[cursor &+ 1]),
              let h2 = hexValue(bytes[cursor &+ 2]),
              let h3 = hexValue(bytes[cursor &+ 3]) else {
            throw DirectJSONError.invalidEscape(offset: errorOffset)
        }
        cursor &+= 4
        return (UInt16(h0) &<< 12) | (UInt16(h1) &<< 8) | (UInt16(h2) &<< 4) | UInt16(h3)
    }

    /// Parses 4 pre-validated ASCII hex digits at `offset`.
    @inline(__always)
    static func parseHex4Unchecked(bytes: UnsafePointer<UInt8>, at offset: Int) -> UInt16 {
        @inline(__always)
        func hex(_ b: UInt8) -> UInt16 {
            if b <= 0x39 { return UInt16(b &- 0x30) }
            if b <= 0x46 { return UInt16(b &- 0x41 &+ 10) }
            return UInt16(b &- 0x61 &+ 10)
        }
        return (hex(bytes[offset]) &<< 12)
            | (hex(bytes[offset &+ 1]) &<< 8)
            | (hex(bytes[offset &+ 2]) &<< 4)
            | hex(bytes[offset &+ 3])
    }

    /// Encodes a valid Unicode scalar (`0...0x10FFFF`) into `dst` at `pos` and
    /// returns the updated write offset.
    @inline(__always)
    static func writeUTF8Scalar(_ v: UInt32, to dst: UnsafeMutablePointer<UInt8>, at pos: Int) -> Int {
        if v < 0x80 {
            dst[pos] = UInt8(truncatingIfNeeded: v)
            return pos &+ 1
        } else if v < 0x800 {
            dst[pos] = UInt8(0xC0 | (v >> 6))
            dst[pos &+ 1] = UInt8(0x80 | (v & 0x3F))
            return pos &+ 2
        } else if v < 0x10000 {
            dst[pos] = UInt8(0xE0 | (v >> 12))
            dst[pos &+ 1] = UInt8(0x80 | ((v >> 6) & 0x3F))
            dst[pos &+ 2] = UInt8(0x80 | (v & 0x3F))
            return pos &+ 3
        } else {
            dst[pos] = UInt8(0xF0 | (v >> 18))
            dst[pos &+ 1] = UInt8(0x80 | ((v >> 12) & 0x3F))
            dst[pos &+ 2] = UInt8(0x80 | ((v >> 6) & 0x3F))
            dst[pos &+ 3] = UInt8(0x80 | (v & 0x3F))
            return pos &+ 4
        }
    }

    /// Decodes pre-validated RFC 8259 JSON string content bytes (excluding outer quotes)
    /// into `dst` (which must have capacity `>= length`) using bulk `memchr`/`memcpy`,
    /// returning the decoded UTF-8 byte count.
    @inline(__always)
    static func unescapeValidatedJSONString(
        src: UnsafePointer<UInt8>,
        length: Int,
        into dst: UnsafeMutablePointer<UInt8>
    ) -> Int {
        var outLen = 0
        var i = 0
        let rawSrc = UnsafeRawPointer(src)

        while i < length {
            if let slashPtr = memchr(rawSrc.advanced(by: i), 0x5C, length &- i) {
                let slashOffset = rawSrc.distance(to: slashPtr)
                let plainLen = slashOffset &- i
                if plainLen > 0 {
                    memcpy(dst.advanced(by: outLen), src.advanced(by: i), plainLen)
                    outLen &+= plainLen
                }
                i = slashOffset &+ 1
                guard i < length else { break }
                let esc = src[i]
                i &+= 1
                switch esc {
                case 0x22: dst[outLen] = 0x22; outLen &+= 1
                case 0x5C: dst[outLen] = 0x5C; outLen &+= 1
                case 0x2F: dst[outLen] = 0x2F; outLen &+= 1
                case 0x62: dst[outLen] = 0x08; outLen &+= 1
                case 0x66: dst[outLen] = 0x0C; outLen &+= 1
                case 0x6E: dst[outLen] = 0x0A; outLen &+= 1
                case 0x72: dst[outLen] = 0x0D; outLen &+= 1
                case 0x74: dst[outLen] = 0x09; outLen &+= 1
                case 0x75:
                    guard i &+ 4 <= length else { break }
                    let unit = parseHex4Unchecked(bytes: src, at: i)
                    i &+= 4
                    if unit >= 0xD800 && unit <= 0xDBFF,
                       i &+ 6 <= length,
                       src[i] == 0x5C,
                       src[i &+ 1] == 0x75 {
                        i &+= 2
                        let low = parseHex4Unchecked(bytes: src, at: i)
                        i &+= 4
                        let scalarValue = 0x10000 &+ ((UInt32(unit &- 0xD800) &<< 10) | UInt32(low &- 0xDC00))
                        outLen = writeUTF8Scalar(scalarValue, to: dst, at: outLen)
                    } else {
                        outLen = writeUTF8Scalar(UInt32(unit), to: dst, at: outLen)
                    }
                default:
                    dst[outLen] = esc
                    outLen &+= 1
                }
            } else {
                let rem = length &- i
                memcpy(dst.advanced(by: outLen), src.advanced(by: i), rem)
                outLen &+= rem
                break
            }
        }
        return outLen
    }

    /// Skips a quoted JSON string in compact (whitespace-free) JSON starting at its
    /// opening `"`, returning the byte offset immediately after the closing `"` and
    /// whether any `\` escape sequence was encountered.
    @inline(__always)
    static func skipCompactJSONString(
        in buf: UnsafePointer<UInt8>,
        from start: Int,
        limit: Int
    ) -> (end: Int, hasEscapes: Bool) {
        var i = start &+ 1
        var hasEscapes = false
        while i < limit {
            let b = buf[i]
            if b == 0x22 {
                return (i &+ 1, hasEscapes)
            }
            if b == 0x5C {
                hasEscapes = true
                if i &+ 2 <= limit {
                    i &+= 2
                    continue
                }
                return (limit, true)
            }
            i &+= 1
        }
        return (i, hasEscapes)
    }

    /// Skips a single JSON value in compact (whitespace-free) JSON starting at `start`,
    /// returning the byte offset immediately after the value.
    @inline(__always)
    static func skipCompactJSONValue(
        in buf: UnsafePointer<UInt8>,
        from start: Int,
        limit: Int
    ) -> Int {
        guard start < limit else { return start }
        let first = buf[start]
        if first == 0x22 {
            return skipCompactJSONString(in: buf, from: start, limit: limit).end
        }
        if first == 0x7B || first == 0x5B {
            var depth = 1
            var i = start &+ 1
            while i < limit && depth > 0 {
                let b = buf[i]
                if b == 0x22 {
                    i = skipCompactJSONString(in: buf, from: i, limit: limit).end
                    continue
                }
                if b == 0x7B || b == 0x5B {
                    depth &+= 1
                } else if b == 0x7D || b == 0x5D {
                    depth &-= 1
                }
                i &+= 1
            }
            return i
        }
        var i = start &+ 1
        while i < limit {
            let b = buf[i]
            if b == 0x2C || b == 0x7D || b == 0x5D { break }
            i &+= 1
        }
        return i
    }
}
