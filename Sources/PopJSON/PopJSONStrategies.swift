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

// MARK: - Shared 1-Byte Strategy Tags (Zero-ARC Hot-Path Representation)

internal enum FastDateStrategyTag: UInt8, Sendable {
    case deferredToDate = 0
    case secondsSince1970 = 1
    case millisecondsSince1970 = 2
    case iso8601 = 3
    case custom = 4
}

internal enum FastDataStrategyTag: UInt8, Sendable {
    case base64 = 0
    case deferredToData = 1
    case custom = 2
}

internal enum OptionPatch<Value> {
    case keep
    case set(Value)
}

// MARK: - Pure-Swift Snake-Case Key Conversion (Zero ObjC Bridging, Foundation Parity)

internal enum PopJSONKeyTransform {
    private enum ASCIIKeyResult {
        case unchanged
        case converted(String)
        case needsUnicode
    }

    /// Converts a `snake_case` key to `camelCase` with Foundation-compatible
    /// rules (preserving leading/trailing underscores, leaving single words
    /// untouched, lowercasing the first word and title-casing subsequent words
    /// when multiple words are present) without ObjC/NSString bridging.
    @inline(__always)
    static func convertFromSnakeCase(_ stringKey: String) -> String {
        var copy = stringKey
        let asciiResult: ASCIIKeyResult = copy.withUTF8 { utf8 in
            guard let base = utf8.baseAddress, utf8.count > 0 else { return .unchanged }
            return convertFromSnakeCaseASCII(bytes: base, count: utf8.count)
        }
        switch asciiResult {
        case .unchanged:
            return stringKey
        case .converted(let out):
            return out
        case .needsUnicode:
            return convertFromSnakeCaseUnicode(stringKey)
        }
    }

    /// Direct UTF-8 byte-slice variant for `PopJSONDecoder` to avoid allocating
    /// an intermediate raw `String` for unescaped ASCII JSON object keys.
    @inline(__always)
    static func convertFromSnakeCaseUTF8(_ bytes: UnsafePointer<UInt8>, count: Int) -> String {
        guard count > 0 else { return "" }
        switch convertFromSnakeCaseASCII(bytes: bytes, count: count) {
        case .unchanged:
            return String(decoding: UnsafeBufferPointer(start: bytes, count: count), as: UTF8.self)
        case .converted(let out):
            return out
        case .needsUnicode:
            let raw = String(decoding: UnsafeBufferPointer(start: bytes, count: count), as: UTF8.self)
            return convertFromSnakeCaseUnicode(raw)
        }
    }

    /// Returns `.needsUnicode` only if the input contains non-ASCII bytes or punctuation
    /// that requires Unicode word-boundary titlecasing.
    @inline(__always)
    private static func convertFromSnakeCaseASCII(bytes: UnsafePointer<UInt8>, count: Int) -> ASCIIKeyResult {
        // Quick scan: check for any '_' and verify pure ASCII alphanumeric/underscore.
        var firstUnderscore = -1
        var i = 0
        while i < count {
            let b = bytes[i]
            if b >= 0x80 {
                return .needsUnicode
            }
            if b == 0x5F { // '_'
                if firstUnderscore < 0 { firstUnderscore = i }
            } else if !isASCIIAlphanumeric(b) {
                return .needsUnicode
            }
            i &+= 1
        }
        // No underscore at all: unchanged.
        if firstUnderscore < 0 {
            return .unchanged
        }

        // Find first and last non-underscore.
        var firstNon = 0
        while firstNon < count && bytes[firstNon] == 0x5F {
            firstNon &+= 1
        }
        if firstNon == count {
            // All underscores: unchanged.
            return .unchanged
        }
        var lastNon = count &- 1
        while lastNon > firstNon && bytes[lastNon] == 0x5F {
            lastNon &-= 1
        }

        // Check whether an internal underscore exists in (firstNon...lastNon).
        var hasInternalUnderscore = false
        var scan = firstNon &+ 1
        while scan < lastNon {
            if bytes[scan] == 0x5F {
                hasInternalUnderscore = true
                break
            }
            scan &+= 1
        }
        if !hasInternalUnderscore {
            return .unchanged
        }

        // Output length is strictly <= count (internal underscores are removed).
        let converted = withUnsafeTemporaryAllocation(of: UInt8.self, capacity: count) { out in
            let written = writeConvertedFromSnakeCaseASCII(
                src: bytes,
                count: count,
                firstNon: firstNon,
                lastNon: lastNon,
                dst: out.baseAddress!
            )
            return String(decoding: UnsafeBufferPointer(start: out.baseAddress!, count: written), as: UTF8.self)
        }
        return .converted(converted)
    }

    @inline(__always)
    private static func writeConvertedFromSnakeCaseASCII(
        src: UnsafePointer<UInt8>,
        count: Int,
        firstNon: Int,
        lastNon: Int,
        dst: UnsafeMutablePointer<UInt8>
    ) -> Int {
        var outPos = 0
        // Copy leading underscores verbatim.
        if firstNon > 0 {
            memcpy(dst, src, firstNon)
            outPos = firstNon
        }

        // First word: lowercase all ASCII uppercase letters.
        var p = firstNon
        while p <= lastNon && src[p] != 0x5F {
            let b = src[p]
            dst[outPos] = (b >= 0x41 && b <= 0x5A) ? (b &+ 32) : b
            outPos &+= 1
            p &+= 1
        }

        // Subsequent words: titlecase each alphanumeric run (uppercase letter after start or digit, lowercase others).
        while p <= lastNon {
            while p <= lastNon && src[p] == 0x5F {
                p &+= 1
            }
            var prevWasLetter = false
            while p <= lastNon && src[p] != 0x5F {
                let b = src[p]
                if b >= 0x41 && b <= 0x5A {
                    dst[outPos] = prevWasLetter ? (b &+ 32) : b
                    prevWasLetter = true
                } else if b >= 0x61 && b <= 0x7A {
                    dst[outPos] = prevWasLetter ? b : (b &- 32)
                    prevWasLetter = true
                } else {
                    dst[outPos] = b
                    prevWasLetter = false
                }
                outPos &+= 1
                p &+= 1
            }
        }

        // Copy trailing underscores verbatim.
        let trailingStart = lastNon &+ 1
        let trailingLen = count &- trailingStart
        if trailingLen > 0 {
            memcpy(dst.advanced(by: outPos), src.advanced(by: trailingStart), trailingLen)
            outPos &+= trailingLen
        }
        return outPos
    }

    @inline(never)
    private static func convertFromSnakeCaseUnicode(_ stringKey: String) -> String {
        guard !stringKey.isEmpty else { return stringKey }
        guard let firstNonUnderscore = stringKey.firstIndex(where: { $0 != "_" }) else {
            return stringKey
        }
        var lastNonUnderscore = stringKey.index(before: stringKey.endIndex)
        while lastNonUnderscore > firstNonUnderscore && stringKey[lastNonUnderscore] == "_" {
            stringKey.formIndex(before: &lastNonUnderscore)
        }
        let keyRange = firstNonUnderscore...lastNonUnderscore
        let leadingUnderscoreRange = stringKey.startIndex..<firstNonUnderscore
        let trailingUnderscoreRange = stringKey.index(after: lastNonUnderscore)..<stringKey.endIndex

        let words = stringKey[keyRange].split(separator: "_")
        guard words.count > 1 else {
            return stringKey
        }

        var result = String()
        result.reserveCapacity(stringKey.utf8.count)
        result.append(contentsOf: stringKey[leadingUnderscoreRange])
        result.append(words[0].lowercased())
        for idx in 1..<words.count {
            appendTitlecasedWord(words[idx], to: &result)
        }
        result.append(contentsOf: stringKey[trailingUnderscoreRange])
        return result
    }

    /// Pure-Swift Unicode word titlecaser matching Foundation's `String.capitalized`
    /// behavior without ObjC/NSString bridging.
    private static func appendTitlecasedWord(_ word: Substring, to out: inout String) {
        // Only cased letters carry capitalization across scalars. For example,
        // the 'n' in "中文name" starts a new word even though 文 is a letter.
        var followsCasedLetter = false
        for scalar in word.unicodeScalars {
            let properties = scalar.properties
            switch properties.generalCategory {
            case .uppercaseLetter, .titlecaseLetter:
                if followsCasedLetter {
                    out.append(properties.lowercaseMapping)
                } else {
                    out.unicodeScalars.append(scalar)
                }
                followsCasedLetter = true
            case .lowercaseLetter:
                if followsCasedLetter {
                    out.unicodeScalars.append(scalar)
                } else {
                    out.append(properties.titlecaseMapping)
                }
                followsCasedLetter = true
            case .nonspacingMark, .enclosingMark, .modifierLetter, .modifierSymbol, .format:
                out.unicodeScalars.append(scalar)
            default:
                out.unicodeScalars.append(scalar)
                // Apostrophes preserve word state, but punctuation such as '.' resets it.
                if scalar != "'" && scalar != "’" { followsCasedLetter = false }
            }
        }
    }

    /// Converts a `camelCase` key to `snake_case` matching Foundation's
    /// `JSONEncoder.KeyEncodingStrategy.convertToSnakeCase` semantics with zero
    /// ObjC/NSString bridging.
    @inline(__always)
    static func convertToSnakeCase(_ stringKey: String) -> String {
        guard !stringKey.isEmpty else { return stringKey }
        var copy = stringKey
        let asciiResult: ASCIIKeyResult = copy.withUTF8 { utf8 in
            guard let base = utf8.baseAddress, utf8.count > 0 else { return .unchanged }
            return convertToSnakeCaseASCII(bytes: base, count: utf8.count)
        }
        switch asciiResult {
        case .unchanged:
            return stringKey
        case .converted(let out):
            return out
        case .needsUnicode:
            return convertToSnakeCaseUnicode(stringKey)
        }
    }

    @inline(__always)
    private static func convertToSnakeCaseASCII(bytes: UnsafePointer<UInt8>, count: Int) -> ASCIIKeyResult {
        var hasUpper = false
        var i = 0
        while i < count {
            let b = bytes[i]
            if b >= 0x80 { return .needsUnicode }
            if b >= 0x41 && b <= 0x5A { hasUpper = true }
            i &+= 1
        }
        if !hasUpper {
            return .unchanged
        }

        // Worst-case length: inserting an underscore before every character -> at most 2 * count.
        let converted = withUnsafeTemporaryAllocation(of: UInt8.self, capacity: count &* 2) { out in
            let written = writeConvertedToSnakeCaseASCII(src: bytes, count: count, dst: out.baseAddress!)
            return String(decoding: UnsafeBufferPointer(start: out.baseAddress!, count: written), as: UTF8.self)
        }
        return .converted(converted)
    }

    @inline(__always)
    private static func writeConvertedToSnakeCaseASCII(
        src: UnsafePointer<UInt8>,
        count: Int,
        dst: UnsafeMutablePointer<UInt8>
    ) -> Int {
        var outPos = 0
        @inline(__always)
        func emitLower(_ start: Int, _ end: Int) {
            var p = start
            while p < end {
                let b = src[p]
                dst[outPos] = (b >= 0x41 && b <= 0x5A) ? (b &+ 32) : b
                outPos &+= 1
                p &+= 1
            }
        }

        var wordStart = 0
        var searchStart = 1
        while searchStart < count {
            var upperIdx = searchStart
            while upperIdx < count {
                let b = src[upperIdx]
                if b >= 0x41 && b <= 0x5A { break }
                upperIdx &+= 1
            }
            if upperIdx == count { break }

            // Emit word before uppercase character.
            emitLower(wordStart, upperIdx)
            dst[outPos] = 0x5F // '_'
            outPos &+= 1

            let afterUpper = upperIdx &+ 1
            var lowerIdx = afterUpper
            while lowerIdx < count {
                let b = src[lowerIdx]
                if b >= 0x61 && b <= 0x7A { break }
                lowerIdx &+= 1
            }
            if lowerIdx == count {
                wordStart = upperIdx
                break
            }
            if lowerIdx == afterUpper {
                wordStart = upperIdx
                searchStart = lowerIdx &+ 1
            } else {
                let beforeLower = lowerIdx &- 1
                emitLower(upperIdx, beforeLower)
                dst[outPos] = 0x5F // '_'
                outPos &+= 1
                wordStart = beforeLower
                searchStart = lowerIdx &+ 1
            }
        }
        emitLower(wordStart, count)
        return outPos
    }

    @inline(never)
    private static func convertToSnakeCaseUnicode(_ stringKey: String) -> String {
        guard !stringKey.isEmpty else { return stringKey }
        var words: [Range<String.Index>] = []
        var wordStart = stringKey.startIndex
        var searchStart = stringKey.index(after: wordStart)

        // Foundation scans Unicode letter categories. Character.isUppercase
        // also includes symbols like Ⓐ and misses titlecase letters like ǅ.
        let scalars = stringKey.unicodeScalars
        while searchStart < stringKey.endIndex {
            guard let upperIdx = scalars[searchStart...].firstIndex(where: {
                let category = $0.properties.generalCategory
                return category == .uppercaseLetter || category == .titlecaseLetter
            }) else {
                break
            }
            let afterUpper = stringKey.index(after: upperIdx)
            guard afterUpper < stringKey.endIndex,
                  let lowerIdx = scalars[afterUpper...].firstIndex(where: {
                      $0.properties.generalCategory == .lowercaseLetter
                  }) else {
                words.append(wordStart..<upperIdx)
                wordStart = upperIdx
                break
            }

            if lowerIdx == afterUpper {
                words.append(wordStart..<upperIdx)
                wordStart = upperIdx
            } else {
                // Scalar matches can fall inside grapheme clusters. With Prepend
                // scalars before both letters, stepping back one Character lands
                // before upperIdx. Keep that cluster intact instead of splitting it.
                let beforeLower = stringKey.index(before: lowerIdx)
                if beforeLower < upperIdx {
                    words.append(wordStart..<beforeLower)
                } else {
                    words.append(wordStart..<upperIdx)
                    words.append(upperIdx..<beforeLower)
                }
                wordStart = beforeLower
            }
            searchStart = stringKey.index(after: lowerIdx)
        }
        words.append(wordStart..<stringKey.endIndex)

        var result = String()
        result.reserveCapacity(stringKey.utf8.count &+ words.count)
        for i in 0..<words.count {
            if i > 0 { result.append("_") }
            result.append(stringKey[words[i]].lowercased())
        }
        return result
    }

    @inline(__always)
    private static func isASCIIAlphanumeric(_ b: UInt8) -> Bool {
        (b >= 0x61 && b <= 0x7A) || (b >= 0x41 && b <= 0x5A) || (b >= 0x30 && b <= 0x39)
    }
}

// MARK: - Pure-Swift ISO-8601 Date Fast Path (Hinnant Civil Calendar, Zero ObjC)

internal enum PopJSONISO8601 {
    // Seconds between 1970-01-01T00:00:00Z and 2001-01-01T00:00:00Z (Apple Reference Date).
    private static let referenceDateOffsetSeconds: Int64 = 978_307_200
    // 1583-01-01T00:00:00Z .. 9999-12-31T23:59:59Z relative to 2001-01-01T00:00:00Z
    private static let minFastRefSeconds: Double = -13_190_860_800.0
    private static let maxFastRefSeconds: Double = 252_423_993_599.0

    /// Writes `date` as an ISO-8601 UTC string (`"YYYY-MM-DDTHH:MM:SSZ"`) directly
    /// into `raw` with zero String allocation on the common `1583...9999` range.
    @inline(__always)
    static func writeDate(_ date: Date, to raw: inout RawJSONBuffer) {
        let refSecs = date.timeIntervalSinceReferenceDate.rounded(.down)
        if refSecs >= minFastRefSeconds && refSecs <= maxFastRefSeconds {
            let whole = Int64(refSecs) &+ referenceDateOffsetSeconds
            var days = whole / 86_400
            var sod = whole % 86_400
            if sod < 0 {
                sod &+= 86_400
                days &-= 1
            }
            let (year, month, day) = civilFromDays(days)
            let hour = Int(sod / 3_600)
            let rem = Int(sod % 3_600)
            let minute = rem / 60
            let second = rem % 60

            raw.ensureCapacity(22)
            let dst = raw.buffer.advanced(by: raw.count)
            RawJSONBuffer.twoDigitTable.withUTF8Buffer { digits in
                let yHi = (year / 100) &* 2
                let yLo = (year % 100) &* 2
                let mo = month &* 2
                let dy = day &* 2
                let hr = hour &* 2
                let mn = minute &* 2
                let sc = second &* 2

                dst[0] = 0x22 // '"'
                dst[1] = digits[yHi]
                dst[2] = digits[yHi &+ 1]
                dst[3] = digits[yLo]
                dst[4] = digits[yLo &+ 1]
                dst[5] = 0x2D // '-'
                dst[6] = digits[mo]
                dst[7] = digits[mo &+ 1]
                dst[8] = 0x2D // '-'
                dst[9] = digits[dy]
                dst[10] = digits[dy &+ 1]
                dst[11] = 0x54 // 'T'
                dst[12] = digits[hr]
                dst[13] = digits[hr &+ 1]
                dst[14] = 0x3A // ':'
                dst[15] = digits[mn]
                dst[16] = digits[mn &+ 1]
                dst[17] = 0x3A // ':'
                dst[18] = digits[sc]
                dst[19] = digits[sc &+ 1]
                dst[20] = 0x5A // 'Z'
                dst[21] = 0x22 // '"'
            }
            raw.count &+= 22
            return
        }
        raw.writeString(date.ISO8601Format())
    }

    enum FastParseResult {
        case date(Date)
        case invalid
        case needsFallback
    }

    /// Parses an ISO-8601 / RFC 3339 timestamp directly from UTF-8 bytes without
    /// allocating an intermediate `String` or invoking `ISO8601FormatStyle`.
    /// Supports `YYYY-MM-DDTHH:MM:SS`, optional fractional seconds `.d+`, and
    /// timezone `Z`, `[+-]HH`, `[+-]HH:MM`, `[+-]HHMM`, `[+-]HH:MM:SS`, or `[+-]HHMMSS`.
    static func parseUTF8(_ bytes: UnsafePointer<UInt8>, count: Int) -> FastParseResult {
        guard count >= 20 else { return .invalid }
        guard bytes[4] == 0x2D, bytes[7] == 0x2D, bytes[10] == 0x54,
              bytes[13] == 0x3A, bytes[16] == 0x3A else {
            return .needsFallback
        }
        guard let y0 = digit(bytes[0]), let y1 = digit(bytes[1]),
              let y2 = digit(bytes[2]), let y3 = digit(bytes[3]),
              let mo = twoDigits(bytes[5], bytes[6]),
              let dy = twoDigits(bytes[8], bytes[9]),
              let hr = twoDigits(bytes[11], bytes[12]),
              let mn = twoDigits(bytes[14], bytes[15]),
              let sc = twoDigits(bytes[17], bytes[18]) else {
            return .invalid
        }
        let year = y0 &* 1000 &+ y1 &* 100 &+ y2 &* 10 &+ y3
        if year < 1583 {
            return .needsFallback
        }
        guard mo >= 1 && mo <= 12 else { return .invalid }
        let maxDay = daysInMonth(year: year, month: mo)
        guard dy >= 1 && dy <= maxDay else { return .invalid }
        guard hr <= 23 && mn <= 59 && sc <= 59 else {
            if (hr == 24 && mn == 0 && sc == 0) || (hr <= 23 && mn <= 59 && sc == 60) {
                return .needsFallback
            }
            return .invalid
        }

        var pos = 19
        var fractionalSeconds: Double = 0.0
        if pos < count && bytes[pos] == 0x2E { // '.'
            pos &+= 1
            var fracDigits = 0
            var fracAccum: UInt64 = 0
            var scale: Double = 1.0
            while pos < count, let d = digit(bytes[pos]) {
                if fracDigits < 9 {
                    fracAccum = fracAccum &* 10 &+ UInt64(d)
                    scale *= 10.0
                }
                fracDigits &+= 1
                pos &+= 1
            }
            guard fracDigits >= 1 else { return .invalid }
            fractionalSeconds = Double(fracAccum) / scale
        }

        guard pos < count else { return .invalid }
        let tzByte = bytes[pos]
        let offsetSeconds: Int64
        if tzByte == 0x5A || tzByte == 0x7A { // 'Z' or 'z'
            guard pos &+ 1 == count else { return .invalid }
            offsetSeconds = 0
        } else if tzByte == 0x2B || tzByte == 0x2D { // '+' or '-'
            let sign: Int64 = (tzByte == 0x2B) ? 1 : -1
            pos &+= 1
            let rem = count &- pos
            let tzH: Int
            let tzM: Int
            var tzS = 0
            if rem == 5 && bytes[pos &+ 2] == 0x3A { // HH:MM
                guard let h = twoDigits(bytes[pos], bytes[pos &+ 1]),
                      let m = twoDigits(bytes[pos &+ 3], bytes[pos &+ 4]) else {
                    return .invalid
                }
                tzH = h; tzM = m
            } else if rem == 4 { // HHMM
                guard let h = twoDigits(bytes[pos], bytes[pos &+ 1]),
                      let m = twoDigits(bytes[pos &+ 2], bytes[pos &+ 3]) else {
                    return .invalid
                }
                tzH = h; tzM = m
            } else if rem == 2 { // HH
                guard let h = twoDigits(bytes[pos], bytes[pos &+ 1]) else {
                    return .invalid
                }
                tzH = h; tzM = 0
            } else if rem == 6 || rem == 8 { // HHMMSS or HH:MM:SS
                let minuteStart = pos &+ (rem == 6 ? 2 : 3)
                guard rem == 6 || (bytes[pos &+ 2] == 0x3A && bytes[pos &+ 5] == 0x3A),
                      let h = twoDigits(bytes[pos], bytes[pos &+ 1]),
                      let m = twoDigits(bytes[minuteStart], bytes[minuteStart &+ 1]),
                      let s = twoDigits(bytes[count &- 2], bytes[count &- 1]) else {
                    return .invalid
                }
                tzH = h; tzM = m; tzS = s
            } else {
                return .invalid
            }
            // Apply Foundation's ±18-hour limit consistently across all offset forms.
            guard tzM <= 59, tzS <= 59, tzH < 18 || (tzH == 18 && tzM == 0 && tzS == 0) else {
                return .invalid
            }
            offsetSeconds = sign &* (Int64(tzH) &* 3_600 &+ Int64(tzM) &* 60 &+ Int64(tzS))
        } else {
            return .invalid
        }

        let days = daysFromCivil(year: Int64(year), month: Int64(mo), day: Int64(dy))
        let wholeSince1970 = days &* 86_400 &+ Int64(hr) &* 3_600 &+ Int64(mn) &* 60 &+ Int64(sc) &- offsetSeconds
        let wholeSinceRef = wholeSince1970 &- referenceDateOffsetSeconds
        return .date(Date(timeIntervalSinceReferenceDate: Double(wholeSinceRef) + fractionalSeconds))
    }

    @inline(__always)
    private static func digit(_ b: UInt8) -> Int? {
        let d = b &- 0x30
        return d <= 9 ? Int(d) : nil
    }

    @inline(__always)
    private static func twoDigits(_ b0: UInt8, _ b1: UInt8) -> Int? {
        let d0 = b0 &- 0x30
        let d1 = b1 &- 0x30
        guard d0 <= 9 && d1 <= 9 else { return nil }
        return Int(d0) &* 10 &+ Int(d1)
    }

    @inline(__always)
    private static func daysInMonth(year: Int, month: Int) -> Int {
        switch month {
        case 1, 3, 5, 7, 8, 10, 12: return 31
        case 4, 6, 9, 11: return 30
        case 2:
            let leap = (year % 4 == 0) && ((year % 100 != 0) || (year % 400 == 0))
            return leap ? 29 : 28
        default: return 0
        }
    }

    /// Howard Hinnant's proleptic Gregorian days-since-1970-01-01 formula.
    @inline(__always)
    private static func daysFromCivil(year y: Int64, month m: Int64, day d: Int64) -> Int64 {
        let yr = y &- (m <= 2 ? 1 : 0)
        let era = (yr >= 0 ? yr : yr &- 399) / 400
        let yoe = yr &- era &* 400
        let doy = (153 &* (m &+ (m > 2 ? -3 : 9)) &+ 2) / 5 &+ d &- 1
        let doe = yoe &* 365 &+ yoe / 4 &- yoe / 100 &+ doy
        return era &* 146_097 &+ doe &- 719_468
    }

    /// Howard Hinnant's inverse civil-date-from-days formula.
    @inline(__always)
    private static func civilFromDays(_ z0: Int64) -> (year: Int, month: Int, day: Int) {
        let z = z0 &+ 719_468
        let era = (z >= 0 ? z : z &- 146_096) / 146_097
        let doe = z &- era &* 146_097
        let yoe = (doe &- doe / 1460 &+ doe / 36524 &- doe / 146_096) / 365
        let y = yoe &+ era &* 400
        let doy = doe &- (365 &* yoe &+ yoe / 4 &- yoe / 100)
        let mp = (5 &* doy &+ 2) / 153
        let d = doy &- (153 &* mp &+ 2) / 5 &+ 1
        let m = mp &+ (mp < 10 ? 3 : -9)
        return (Int(y &+ (m <= 2 ? 1 : 0)), Int(m), Int(d))
    }
}

// MARK: - Pure-Swift Base64 Fast Path (Zero Intermediate String, Zero ObjC)

internal enum PopJSONBase64 {
    private static let encodeAlphabet: StaticString =
        "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"

    /// Encodes `data` as a quoted JSON Base64 string directly into `raw`,
    /// escaping `/` as `\/` if `raw.escapeSlashes` is enabled, with zero
    /// intermediate `String` allocation.
    static func writeEncoded(_ data: Data, to raw: inout RawJSONBuffer) {
        let count = data.count
        if count == 0 {
            raw.ensureCapacity(2)
            raw.buffer[raw.count] = 0x22
            raw.buffer[raw.count &+ 1] = 0x22
            raw.count &+= 2
            return
        }
        let encodedLen = ((count &+ 2) / 3) &* 4
        let escapeSlashes = raw.escapeSlashes
        raw.ensureCapacity((escapeSlashes ? encodedLen &* 2 : encodedLen) &+ 2)
        var dstPos = raw.count
        let dst = raw.buffer
        dst[dstPos] = 0x22 // '"'
        dstPos &+= 1

        data.withUnsafeBytes { rawIn in
            guard let src = rawIn.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
            encodeAlphabet.withUTF8Buffer { tbl in
                var i = 0
                let fullEnd = count &- (count % 3)
                if !escapeSlashes {
                    while i < fullEnd {
                        let b0 = UInt32(src[i])
                        let b1 = UInt32(src[i &+ 1])
                        let b2 = UInt32(src[i &+ 2])
                        let triple = (b0 &<< 16) | (b1 &<< 8) | b2
                        dst[dstPos] = tbl[Int((triple >> 18) & 0x3F)]
                        dst[dstPos &+ 1] = tbl[Int((triple >> 12) & 0x3F)]
                        dst[dstPos &+ 2] = tbl[Int((triple >> 6) & 0x3F)]
                        dst[dstPos &+ 3] = tbl[Int(triple & 0x3F)]
                        dstPos &+= 4
                        i &+= 3
                    }
                    let rem = count &- fullEnd
                    if rem == 1 {
                        let b0 = UInt32(src[i])
                        dst[dstPos] = tbl[Int(b0 >> 2)]
                        dst[dstPos &+ 1] = tbl[Int((b0 & 0x03) << 4)]
                        dst[dstPos &+ 2] = 0x3D // '='
                        dst[dstPos &+ 3] = 0x3D // '='
                        dstPos &+= 4
                    } else if rem == 2 {
                        let b0 = UInt32(src[i])
                        let b1 = UInt32(src[i &+ 1])
                        dst[dstPos] = tbl[Int(b0 >> 2)]
                        dst[dstPos &+ 1] = tbl[Int(((b0 & 0x03) << 4) | (b1 >> 4))]
                        dst[dstPos &+ 2] = tbl[Int((b1 & 0x0F) << 2)]
                        dst[dstPos &+ 3] = 0x3D // '='
                        dstPos &+= 4
                    }
                } else {
                    @inline(__always)
                    func writeSixBit(_ idx: Int) {
                        let c = tbl[idx]
                        if c == 0x2F {
                            dst[dstPos] = 0x5C
                            dst[dstPos &+ 1] = 0x2F
                            dstPos &+= 2
                        } else {
                            dst[dstPos] = c
                            dstPos &+= 1
                        }
                    }
                    while i < fullEnd {
                        let b0 = UInt32(src[i])
                        let b1 = UInt32(src[i &+ 1])
                        let b2 = UInt32(src[i &+ 2])
                        let triple = (b0 &<< 16) | (b1 &<< 8) | b2
                        writeSixBit(Int((triple >> 18) & 0x3F))
                        writeSixBit(Int((triple >> 12) & 0x3F))
                        writeSixBit(Int((triple >> 6) & 0x3F))
                        writeSixBit(Int(triple & 0x3F))
                        i &+= 3
                    }
                    let rem = count &- fullEnd
                    if rem == 1 {
                        let b0 = UInt32(src[i])
                        writeSixBit(Int(b0 >> 2))
                        writeSixBit(Int((b0 & 0x03) << 4))
                        dst[dstPos] = 0x3D
                        dst[dstPos &+ 1] = 0x3D
                        dstPos &+= 2
                    } else if rem == 2 {
                        let b0 = UInt32(src[i])
                        let b1 = UInt32(src[i &+ 1])
                        writeSixBit(Int(b0 >> 2))
                        writeSixBit(Int(((b0 & 0x03) << 4) | (b1 >> 4)))
                        writeSixBit(Int((b1 & 0x0F) << 2))
                        dst[dstPos] = 0x3D
                        dstPos &+= 1
                    }
                }
            }
        }
        dst[dstPos] = 0x22 // '"'
        raw.count = dstPos &+ 1
    }

    @inline(__always)
    private static func decodeValue(_ b: UInt8) -> UInt8 {
        if b >= 0x41 && b <= 0x5A { return b &- 0x41 }       // 'A'...'Z' -> 0...25
        if b >= 0x61 && b <= 0x7A { return b &- 0x61 &+ 26 } // 'a'...'z' -> 26...51
        if b >= 0x30 && b <= 0x39 { return b &- 0x30 &+ 52 } // '0'...'9' -> 52...61
        if b == 0x2B { return 62 }                           // '+'
        if b == 0x2F { return 63 }                           // '/'
        return 0xFF
    }

    /// Decodes strict RFC 4648 Base64 directly from UTF-8 bytes into a zero-copy
    /// `Data` with zero intermediate `String` allocation and zero ObjC bridging.
    static func decodeUTF8(_ bytes: UnsafePointer<UInt8>, count: Int) -> Data? {
        if count == 0 { return Data() }
        guard (count & 3) == 0 else { return nil }

        var padding = 0
        if bytes[count &- 1] == 0x3D {
            padding = 1
            if bytes[count &- 2] == 0x3D {
                padding = 2
            }
        }
        let decodedLen = (count / 4) &* 3 &- padding
        guard decodedLen > 0 else { return nil }

        guard let outRaw = malloc(decodedLen) else {
            fatalError("PopJSONBase64 allocation failed")
        }
        let out = outRaw.assumingMemoryBound(to: UInt8.self)
        var outPos = 0
        var i = 0
        let fullQuantaEnd = padding == 0 ? count : (count &- 4)

        while i < fullQuantaEnd {
            let v0 = decodeValue(bytes[i])
            let v1 = decodeValue(bytes[i &+ 1])
            let v2 = decodeValue(bytes[i &+ 2])
            let v3 = decodeValue(bytes[i &+ 3])
            if ((v0 | v1 | v2 | v3) & 0x80) != 0 {
                free(outRaw)
                return nil
            }
            out[outPos] = (v0 &<< 2) | (v1 &>> 4)
            out[outPos &+ 1] = (v1 &<< 4) | (v2 &>> 2)
            out[outPos &+ 2] = (v2 &<< 6) | v3
            outPos &+= 3
            i &+= 4
        }

        if padding == 1 {
            let v0 = decodeValue(bytes[i])
            let v1 = decodeValue(bytes[i &+ 1])
            let v2 = decodeValue(bytes[i &+ 2])
            if ((v0 | v1 | v2) & 0x80) != 0 {
                free(outRaw)
                return nil
            }
            out[outPos] = (v0 &<< 2) | (v1 &>> 4)
            out[outPos &+ 1] = (v1 &<< 4) | (v2 &>> 2)
        } else if padding == 2 {
            let v0 = decodeValue(bytes[i])
            let v1 = decodeValue(bytes[i &+ 1])
            if ((v0 | v1) & 0x80) != 0 {
                free(outRaw)
                return nil
            }
            out[outPos] = (v0 &<< 2) | (v1 &>> 4)
        }

        return Data(bytesNoCopy: outRaw, count: decodedLen, deallocator: .free)
    }
}
