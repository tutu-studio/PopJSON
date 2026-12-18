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

/// Pay-only-if-used raw-byte post-processor for compact RFC 8259 JSON produced by
/// `PopJSONEncoder` and `PopJSONDocument`. Handles `.sortedKeys`, `.prettyPrinted`,
/// `.indentationTwoSpaces`, and `.newlineAtEnd` in pure Swift without building an
/// intermediate AST or losing precision on `Decimal`, `Int128`, `UInt128`, `-0.0`,
/// or `\uXXXX`/`\/` escapes.
internal enum PopJSONFormatter {
    static let postFormatMask: UInt =
        PopJSONEncoder.OutputFormatting.prettyPrinted.rawValue
        | PopJSONEncoder.OutputFormatting.indentationTwoSpaces.rawValue
        | PopJSONEncoder.OutputFormatting.sortedKeys.rawValue
        | PopJSONEncoder.OutputFormatting.newlineAtEnd.rawValue

    private static let sixtyFourSpaces: StaticString =
        "                                                                "

    /// Finalizes a compact JSON `RawJSONBuffer` into `Data` according to `formatting`,
    /// taking the zero-copy `finishData()` fast path when no post-processing is needed.
    static func finalizeCompactBuffer(
        _ raw: inout RawJSONBuffer,
        formatting: PopJSONEncoder.OutputFormatting
    ) -> Data {
        guard (formatting.rawValue & postFormatMask) != 0 else {
            return raw.finishData()
        }
        let sortedKeys = formatting.contains(.sortedKeys)
        let prettyIndent: Int
        if formatting.contains(.indentationTwoSpaces) {
            prettyIndent = 2
        } else if formatting.contains(.prettyPrinted) {
            prettyIndent = 4
        } else {
            prettyIndent = 0
        }
        let newlineAtEnd = formatting.contains(.newlineAtEnd)
        if !sortedKeys && prettyIndent == 0 {
            if newlineAtEnd {
                raw.writeByte(0x0A)
            }
            return raw.finishData()
        }
        if sortedKeys {
            return sortAndFormatCompactJSON(
                src: raw.buffer,
                count: raw.count,
                prettyIndent: prettyIndent,
                newlineAtEnd: newlineAtEnd
            )
        }
        return prettyPrintCompactJSON(
            src: raw.buffer,
            count: raw.count,
            indentStep: prettyIndent,
            newlineAtEnd: newlineAtEnd
        )
    }

    @inline(__always)
    private static func writeIndent(_ spaces: Int, to out: inout RawJSONBuffer) {
        guard spaces > 0 else { return }
        out.ensureCapacity(spaces)
        sixtyFourSpaces.withUTF8Buffer { src in
            guard let base = src.baseAddress else { return }
            var remaining = spaces
            while remaining >= 64 {
                memcpy(out.buffer.advanced(by: out.count), base, 64)
                out.count &+= 64
                remaining &-= 64
            }
            if remaining > 0 {
                memcpy(out.buffer.advanced(by: out.count), base, remaining)
                out.count &+= remaining
            }
        }
    }

    // MARK: - Iterative Linear Pretty-Printer (No Sorting)

    private static func prettyPrintCompactJSON(
        src: UnsafePointer<UInt8>,
        count: Int,
        indentStep: Int,
        newlineAtEnd: Bool
    ) -> Data {
        var out = RawJSONBuffer(
            initialCapacity: max(64, count &+ (count &>> 1) &+ (newlineAtEnd ? 1 : 0)),
            escapeSlashes: false
        )
        defer { out.deallocate() }

        var depth = 0
        var i = 0
        while i < count {
            let b = src[i]
            switch b {
            case 0x22: // '"' — copy entire escaped JSON string verbatim
                let start = i
                i = JSONByteScanner.skipCompactJSONString(in: src, from: start, limit: count).end
                out.writeRawBytes(src.advanced(by: start), count: i &- start)

            case 0x7B: // '{'
                if i &+ 1 < count && src[i &+ 1] == 0x7D {
                    out.ensureCapacity(2)
                    out.buffer[out.count] = 0x7B
                    out.buffer[out.count &+ 1] = 0x7D
                    out.count &+= 2
                    i &+= 2
                } else {
                    depth &+= 1
                    out.ensureCapacity(2)
                    out.buffer[out.count] = 0x7B
                    out.buffer[out.count &+ 1] = 0x0A
                    out.count &+= 2
                    writeIndent(depth &* indentStep, to: &out)
                    i &+= 1
                }

            case 0x5B: // '['
                if i &+ 1 < count && src[i &+ 1] == 0x5D {
                    out.ensureCapacity(2)
                    out.buffer[out.count] = 0x5B
                    out.buffer[out.count &+ 1] = 0x5D
                    out.count &+= 2
                    i &+= 2
                } else {
                    depth &+= 1
                    out.ensureCapacity(2)
                    out.buffer[out.count] = 0x5B
                    out.buffer[out.count &+ 1] = 0x0A
                    out.count &+= 2
                    writeIndent(depth &* indentStep, to: &out)
                    i &+= 1
                }

            case 0x7D, 0x5D: // '}' or ']'
                if depth > 0 { depth &-= 1 }
                out.writeByte(0x0A)
                writeIndent(depth &* indentStep, to: &out)
                out.writeByte(b)
                i &+= 1

            case 0x2C: // ','
                out.ensureCapacity(2)
                out.buffer[out.count] = 0x2C
                out.buffer[out.count &+ 1] = 0x0A
                out.count &+= 2
                writeIndent(depth &* indentStep, to: &out)
                i &+= 1

            case 0x3A: // ':'
                out.ensureCapacity(2)
                out.buffer[out.count] = 0x3A
                out.buffer[out.count &+ 1] = 0x20
                out.count &+= 2
                i &+= 1

            default:
                // Scalar literal (number, true, false, null): bulk copy until delimiter.
                let start = i
                i &+= 1
                while i < count {
                    let c = src[i]
                    if c == 0x2C || c == 0x7D || c == 0x5D { break }
                    i &+= 1
                }
                out.writeRawBytes(src.advanced(by: start), count: i &- start)
            }
        }

        if newlineAtEnd {
            out.writeByte(0x0A)
        }
        return out.finishData()
    }

    // MARK: - Iterative Key Sorter + Optional Pretty-Printer

    private struct MemberSpan {
        var keyStart: Int
        var keyEnd: Int
        var valStart: Int
        var valEnd: Int
        var hasEscapes: Bool
    }

    private enum SortFrame {
        case object(poolStart: Int, count: Int, nextIndex: Int)
        case array(pos: Int, end: Int, first: Bool)
    }

    private static func sortAndFormatCompactJSON(
        src: UnsafePointer<UInt8>,
        count: Int,
        prettyIndent: Int,
        newlineAtEnd: Bool
    ) -> Data {
        let initialCap = prettyIndent > 0
            ? max(64, count &+ (count &>> 1) &+ (newlineAtEnd ? 1 : 0))
            : max(64, count &+ (newlineAtEnd ? 1 : 0))
        var out = RawJSONBuffer(initialCapacity: initialCap, escapeSlashes: false)
        defer { out.deallocate() }

        var frames: [SortFrame] = []
        frames.reserveCapacity(16)
        var memberPool: [MemberSpan] = []
        memberPool.reserveCapacity(32)

        func emitValue(start: Int, end: Int) {
            guard start < end else { return }
            let first = src[start]
            if first == 0x7B { // '{'
                if start &+ 1 < end && src[start &+ 1] == 0x7D {
                    out.ensureCapacity(2)
                    out.buffer[out.count] = 0x7B
                    out.buffer[out.count &+ 1] = 0x7D
                    out.count &+= 2
                    return
                }
                let poolStart = memberPool.count
                let objLimit = end &- 1 // excludes closing '}'
                var p = start &+ 1
                var alreadySorted = true
                while p < objLimit {
                    let kStart = p
                    let scanned = JSONByteScanner.skipCompactJSONString(in: src, from: kStart, limit: objLimit)
                    let kEnd = scanned.end
                    let vStart = kEnd &+ 1 // skip ':'
                    let vEnd = JSONByteScanner.skipCompactJSONValue(in: src, from: vStart, limit: objLimit)
                    let span = MemberSpan(
                        keyStart: kStart,
                        keyEnd: kEnd,
                        valStart: vStart,
                        valEnd: vEnd,
                        hasEscapes: scanned.hasEscapes
                    )
                    if alreadySorted && memberPool.count > poolStart {
                        let prev = memberPool[memberPool.count &- 1]
                        if compareKeys(src: src, lhs: span, rhs: prev) {
                            alreadySorted = false
                        }
                    }
                    memberPool.append(span)
                    p = vEnd < objLimit && src[vEnd] == 0x2C ? (vEnd &+ 1) : vEnd
                }
                let memberCount = memberPool.count &- poolStart
                if memberCount > 1 && !alreadySorted {
                    memberPool[poolStart..<(poolStart &+ memberCount)].sort { lhs, rhs in
                        compareKeys(src: src, lhs: lhs, rhs: rhs)
                    }
                }
                out.writeByte(0x7B)
                frames.append(.object(poolStart: poolStart, count: memberCount, nextIndex: 0))
            } else if first == 0x5B { // '['
                if start &+ 1 < end && src[start &+ 1] == 0x5D {
                    out.ensureCapacity(2)
                    out.buffer[out.count] = 0x5B
                    out.buffer[out.count &+ 1] = 0x5D
                    out.count &+= 2
                    return
                }
                out.writeByte(0x5B)
                frames.append(.array(pos: start &+ 1, end: end &- 1, first: true))
            } else {
                out.writeRawBytes(src.advanced(by: start), count: end &- start)
            }
        }

        emitValue(start: 0, end: count)

        while !frames.isEmpty {
            let topIdx = frames.count &- 1
            switch frames[topIdx] {
            case .object(let poolStart, let memberCount, let nextIndex):
                if nextIndex == memberCount {
                    frames.removeLast()
                    assert(memberPool.count == poolStart &+ memberCount)
                    memberPool.removeLast(memberCount)
                    if prettyIndent > 0 {
                        out.writeByte(0x0A)
                        writeIndent(frames.count &* prettyIndent, to: &out)
                    }
                    out.writeByte(0x7D)
                } else {
                    frames[topIdx] = .object(poolStart: poolStart, count: memberCount, nextIndex: nextIndex &+ 1)
                    let m = memberPool[poolStart &+ nextIndex]
                    if nextIndex > 0 {
                        out.writeByte(0x2C)
                    }
                    if prettyIndent > 0 {
                        out.writeByte(0x0A)
                        writeIndent(frames.count &* prettyIndent, to: &out)
                    }
                    out.writeRawBytes(src.advanced(by: m.keyStart), count: m.keyEnd &- m.keyStart)
                    if prettyIndent > 0 {
                        out.ensureCapacity(2)
                        out.buffer[out.count] = 0x3A
                        out.buffer[out.count &+ 1] = 0x20
                        out.count &+= 2
                    } else {
                        out.writeByte(0x3A)
                    }
                    emitValue(start: m.valStart, end: m.valEnd)
                }

            case .array(let pos, let end, let first):
                if pos >= end {
                    frames.removeLast()
                    if prettyIndent > 0 {
                        out.writeByte(0x0A)
                        writeIndent(frames.count &* prettyIndent, to: &out)
                    }
                    out.writeByte(0x5D)
                } else {
                    let elemEnd = JSONByteScanner.skipCompactJSONValue(in: src, from: pos, limit: end)
                    let nextPos = elemEnd < end && src[elemEnd] == 0x2C ? (elemEnd &+ 1) : elemEnd
                    frames[topIdx] = .array(pos: nextPos, end: end, first: false)
                    if !first {
                        out.writeByte(0x2C)
                    }
                    if prettyIndent > 0 {
                        out.writeByte(0x0A)
                        writeIndent(frames.count &* prettyIndent, to: &out)
                    }
                    emitValue(start: pos, end: elemEnd)
                }
            }
        }

        if newlineAtEnd {
            out.writeByte(0x0A)
        }
        return out.finishData()
    }

    // MARK: - Unescaped UTF-8 Key Comparison

    /// Lexicographical UTF-8 comparison of two JSON keys, comparing unescaped
    /// UTF-8 code units so control characters (`\t`), slashes (`\/`), and
    /// `\uXXXX` escapes sort identically to `Foundation.JSONEncoder(.sortedKeys)`.
    @inline(__always)
    private static func compareKeys(src: UnsafePointer<UInt8>, lhs: MemberSpan, rhs: MemberSpan) -> Bool {
        if !lhs.hasEscapes && !rhs.hasEscapes {
            let lStart = lhs.keyStart &+ 1
            let rStart = rhs.keyStart &+ 1
            let lLen = (lhs.keyEnd &- 1) &- lStart
            let rLen = (rhs.keyEnd &- 1) &- rStart
            return compareRawBytes(src.advanced(by: lStart), lLen, src.advanced(by: rStart), rLen)
        }
        return compareEscapedKeys(src: src, lhs: lhs, rhs: rhs)
    }

    @inline(__always)
    private static func compareRawBytes(
        _ lhs: UnsafePointer<UInt8>,
        _ lLen: Int,
        _ rhs: UnsafePointer<UInt8>,
        _ rLen: Int
    ) -> Bool {
        let minLen = min(lLen, rLen)
        if minLen > 0 {
            let cmp = memcmp(lhs, rhs, minLen)
            if cmp != 0 { return cmp < 0 }
        }
        return lLen < rLen
    }

    @inline(never)
    private static func compareEscapedKeys(src: UnsafePointer<UInt8>, lhs: MemberSpan, rhs: MemberSpan) -> Bool {
        let lStart = lhs.keyStart &+ 1
        let lRawLen = max(0, (lhs.keyEnd &- 1) &- lStart)
        let rStart = rhs.keyStart &+ 1
        let rRawLen = max(0, (rhs.keyEnd &- 1) &- rStart)

        let lSrc = src.advanced(by: lStart)
        let rSrc = src.advanced(by: rStart)

        if lhs.hasEscapes && rhs.hasEscapes {
            return withUnsafeTemporaryAllocation(of: UInt8.self, capacity: max(1, lRawLen)) { lBuf in
                let lOut = JSONByteScanner.unescapeValidatedJSONString(src: lSrc, length: lRawLen, into: lBuf.baseAddress!)
                return withUnsafeTemporaryAllocation(of: UInt8.self, capacity: max(1, rRawLen)) { rBuf in
                    let rOut = JSONByteScanner.unescapeValidatedJSONString(src: rSrc, length: rRawLen, into: rBuf.baseAddress!)
                    return compareRawBytes(lBuf.baseAddress!, lOut, rBuf.baseAddress!, rOut)
                }
            }
        }
        if lhs.hasEscapes {
            return withUnsafeTemporaryAllocation(of: UInt8.self, capacity: max(1, lRawLen)) { lBuf in
                let lOut = JSONByteScanner.unescapeValidatedJSONString(src: lSrc, length: lRawLen, into: lBuf.baseAddress!)
                return compareRawBytes(lBuf.baseAddress!, lOut, rSrc, rRawLen)
            }
        }
        return withUnsafeTemporaryAllocation(of: UInt8.self, capacity: max(1, rRawLen)) { rBuf in
            let rOut = JSONByteScanner.unescapeValidatedJSONString(src: rSrc, length: rRawLen, into: rBuf.baseAddress!)
            return compareRawBytes(lSrc, lRawLen, rBuf.baseAddress!, rOut)
        }
    }
}
