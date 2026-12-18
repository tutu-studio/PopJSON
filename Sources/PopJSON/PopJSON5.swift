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

/// Isolated single-pass JSON5 1.0.0 scanner that validates UTF-8 and builds a
/// canonical RFC 8259-compatible UTF-8 byte buffer paired with PopJSON's compact
/// 12-byte flat `TapeEntry` tape.
///
/// Kept completely separate from strict RFC 8259 `TapeBuilder` so default JSON
/// compliance and hot-path codegen remain untouched.
internal struct JSON5TapeBuilder {
    private let bytes: UnsafePointer<UInt8>
    private let count: Int
    private let maxDepth: Int
    private var cursor: Int = 0
    private var normalized: RawJSONBuffer
    private var entries: UnsafeMutablePointer<TapeEntry>
    private var entryCount: Int = 0
    private var entryCapacity: Int

    private init(
        bytes: UnsafePointer<UInt8>,
        count: Int,
        maxDepth: Int,
        normalized: RawJSONBuffer,
        entries: UnsafeMutablePointer<TapeEntry>,
        entryCapacity: Int
    ) {
        self.bytes = bytes
        self.count = count
        self.maxDepth = maxDepth
        self.normalized = normalized
        self.entries = entries
        self.entryCapacity = entryCapacity
    }

    /// Parses a JSON5 1.0.0 UTF-8 input into an owned canonical byte buffer and
    /// an owned 12-byte tape buffer. Frees both buffers automatically on error.
    static func buildOwned(
        bytes: UnsafePointer<UInt8>,
        count: Int,
        maxDepth: Int,
        assumesTopLevelDictionary: Bool = false
    ) throws -> (
        bytes: UnsafeMutablePointer<UInt8>,
        byteCount: Int,
        entries: UnsafeMutablePointer<TapeEntry>,
        entryCount: Int
    ) {
        guard count > 0 else {
            throw DirectJSONError.emptyInput
        }
        guard count < Int(Int32.max) else {
            throw DecodingError.dataCorrupted(
                .init(codingPath: [], debugDescription: "JSON5 payload exceeds maximum supported size (2 GiB)")
            )
        }
        let initialCap = max(16, count / 8)
        let (initialBytes, ov) = initialCap.multipliedReportingOverflow(by: MemoryLayout<TapeEntry>.stride)
        guard !ov, let rawEntries = malloc(initialBytes) else {
            fatalError("JSON5TapeBuilder tape allocation failed")
        }
        let normalized = RawJSONBuffer(initialCapacity: max(64, count), escapeSlashes: false, escapeUnicode: false)
        var builder = JSON5TapeBuilder(
            bytes: bytes,
            count: count,
            maxDepth: maxDepth,
            normalized: normalized,
            entries: rawEntries.assumingMemoryBound(to: TapeEntry.self),
            entryCapacity: initialCap
        )
        do {
            try builder.skipWhitespaceAndComments()
            if assumesTopLevelDictionary && (builder.cursor == count || bytes[builder.cursor] != 0x7B) {
                try builder.scanImplicitObject()
            } else {
                guard builder.cursor < count else { throw DirectJSONError.emptyInput }
                try builder.scanValue(depth: 0)
            }
            try builder.skipWhitespaceAndComments()
            guard builder.cursor == builder.count else {
                throw DirectJSONError.trailingGarbage(offset: builder.cursor)
            }
        } catch {
            free(builder.entries)
            builder.normalized.deallocate()
            throw error
        }

        if builder.entryCapacity > 256 && builder.entryCount &* 2 < builder.entryCapacity {
            let shrunkBytes = max(1, builder.entryCount) &* MemoryLayout<TapeEntry>.stride
            if let shrunk = realloc(builder.entries, shrunkBytes) {
                builder.entries = shrunk.assumingMemoryBound(to: TapeEntry.self)
            }
        }
        // Reclaim slack when input is heavily dominated by comments or whitespace.
        if builder.normalized.capacity > 4096 && builder.normalized.count &* 2 < builder.normalized.capacity {
            let shrunkLen = max(64, builder.normalized.count)
            if let shrunk = realloc(builder.normalized.buffer, shrunkLen) {
                builder.normalized.buffer = shrunk.assumingMemoryBound(to: UInt8.self)
                builder.normalized.capacity = shrunkLen
            }
        }
        let outBytes = builder.normalized.buffer
        let outByteCount = builder.normalized.count
        builder.normalized.ownsBuffer = false
        return (outBytes, outByteCount, builder.entries, builder.entryCount)
    }

    // MARK: - Tape Growth

    @inline(__always)
    private mutating func append(_ entry: TapeEntry) {
        if entryCount == entryCapacity {
            growEntries()
        }
        entries[entryCount] = entry
        entryCount &+= 1
    }

    @inline(never)
    private mutating func growEntries() {
        let newCap = JSONByteScanner.grownCapacity(current: entryCapacity, minCapacity: entryCapacity &+ 1, floor: 32)
        let (byteSize, overflow) = newCap.multipliedReportingOverflow(by: MemoryLayout<TapeEntry>.stride)
        guard !overflow, let raw = realloc(entries, byteSize) else {
            fatalError("JSON5TapeBuilder reallocation failed")
        }
        entries = raw.assumingMemoryBound(to: TapeEntry.self)
        entryCapacity = newCap
    }

    private func ensureNormalizedOffsetWithinInt32() throws {
        guard normalized.count < Int(Int32.max) else {
            throw DecodingError.dataCorrupted(
                .init(codingPath: [], debugDescription: "Normalized JSON5 payload exceeds maximum supported size (2 GiB)")
            )
        }
    }

    // MARK: - UTF-8 & Unicode Classification

    /// Decodes and validates a single RFC 3629 UTF-8 scalar at `offset`.
    @inline(__always)
    private func decodeUTF8Scalar(at offset: Int) throws -> (scalar: Unicode.Scalar, length: Int) {
        let b0 = bytes[offset]
        if b0 < 0x80 {
            return (Unicode.Scalar(b0), 1)
        }
        if b0 >= 0xC2 && b0 <= 0xDF {
            guard offset &+ 2 <= count else { throw DirectJSONError.invalidUTF8 }
            let b1 = bytes[offset &+ 1]
            guard (b1 & 0xC0) == 0x80 else { throw DirectJSONError.invalidUTF8 }
            let code = (UInt32(b0 & 0x1F) << 6) | UInt32(b1 & 0x3F)
            return (Unicode.Scalar(code)!, 2)
        }
        if b0 >= 0xE0 && b0 <= 0xEF {
            guard offset &+ 3 <= count else { throw DirectJSONError.invalidUTF8 }
            let b1 = bytes[offset &+ 1]
            let b2 = bytes[offset &+ 2]
            if b0 == 0xE0 {
                guard b1 >= 0xA0 && b1 <= 0xBF else { throw DirectJSONError.invalidUTF8 }
            } else if b0 == 0xED {
                guard b1 >= 0x80 && b1 <= 0x9F else { throw DirectJSONError.invalidUTF8 }
            } else {
                guard (b1 & 0xC0) == 0x80 else { throw DirectJSONError.invalidUTF8 }
            }
            guard (b2 & 0xC0) == 0x80 else { throw DirectJSONError.invalidUTF8 }
            let code = (UInt32(b0 & 0x0F) << 12) | (UInt32(b1 & 0x3F) << 6) | UInt32(b2 & 0x3F)
            return (Unicode.Scalar(code)!, 3)
        }
        if b0 >= 0xF0 && b0 <= 0xF4 {
            guard offset &+ 4 <= count else { throw DirectJSONError.invalidUTF8 }
            let b1 = bytes[offset &+ 1]
            let b2 = bytes[offset &+ 2]
            let b3 = bytes[offset &+ 3]
            if b0 == 0xF0 {
                guard b1 >= 0x90 && b1 <= 0xBF else { throw DirectJSONError.invalidUTF8 }
            } else if b0 == 0xF4 {
                guard b1 >= 0x80 && b1 <= 0x8F else { throw DirectJSONError.invalidUTF8 }
            } else {
                guard (b1 & 0xC0) == 0x80 else { throw DirectJSONError.invalidUTF8 }
            }
            guard (b2 & 0xC0) == 0x80, (b3 & 0xC0) == 0x80 else { throw DirectJSONError.invalidUTF8 }
            let code = (UInt32(b0 & 0x07) << 18)
                | (UInt32(b1 & 0x3F) << 12)
                | (UInt32(b2 & 0x3F) << 6)
                | UInt32(b3 & 0x3F)
            return (Unicode.Scalar(code)!, 4)
        }
        throw DirectJSONError.invalidUTF8
    }

    @inline(__always)
    private static func isJSON5UnicodeWhitespace(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x00A0, 0xFEFF, 0x2028, 0x2029:
            return true
        default:
            return scalar.properties.generalCategory == .spaceSeparator
        }
    }

    @inline(__always)
    private static func isASCIIIdentifierStart(_ b: UInt8) -> Bool {
        (b >= 0x41 && b <= 0x5A) || (b >= 0x61 && b <= 0x7A) || b == 0x5F || b == 0x24
    }

    @inline(__always)
    private static func isASCIIIdentifierPart(_ b: UInt8) -> Bool {
        isASCIIIdentifierStart(b) || (b >= 0x30 && b <= 0x39)
    }

    private static func isES5IdentifierStart(_ scalar: Unicode.Scalar) -> Bool {
        let v = scalar.value
        if v < 0x80 {
            return isASCIIIdentifierStart(UInt8(truncatingIfNeeded: v))
        }
        switch scalar.properties.generalCategory {
        case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter,
             .modifierLetter, .otherLetter, .letterNumber:
            return true
        default:
            return false
        }
    }

    private static func isES5IdentifierPart(_ scalar: Unicode.Scalar) -> Bool {
        let v = scalar.value
        if v < 0x80 {
            return isASCIIIdentifierPart(UInt8(truncatingIfNeeded: v))
        }
        if v == 0x200C || v == 0x200D {
            return true
        }
        switch scalar.properties.generalCategory {
        case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter,
             .modifierLetter, .otherLetter, .letterNumber,
             .nonspacingMark, .spacingMark, .decimalNumber, .connectorPunctuation:
            return true
        default:
            return false
        }
    }

    // MARK: - Whitespace & Comments

    private mutating func skipWhitespaceAndComments() throws {
        while cursor < count {
            let b = bytes[cursor]
            if b == 0x20 || b == 0x09 || b == 0x0A || b == 0x0D || b == 0x0B || b == 0x0C {
                cursor &+= 1
                continue
            }
            if b == 0x2F { // '/'
                guard cursor &+ 1 < count else { return }
                let next = bytes[cursor &+ 1]
                if next == 0x2F { // '//'
                    cursor &+= 2
                    while cursor < count {
                        let c = bytes[cursor]
                        if c == 0x0A || c == 0x0D {
                            cursor &+= 1
                            break
                        }
                        if c < 0x80 {
                            cursor &+= 1
                            continue
                        }
                        let (scalar, len) = try decodeUTF8Scalar(at: cursor)
                        cursor &+= len
                        if scalar.value == 0x2028 || scalar.value == 0x2029 {
                            break
                        }
                    }
                    continue
                }
                if next == 0x2A { // '/*'
                    cursor &+= 2
                    var closed = false
                    while cursor < count {
                        let c = bytes[cursor]
                        if c == 0x2A && cursor &+ 1 < count && bytes[cursor &+ 1] == 0x2F {
                            cursor &+= 2
                            closed = true
                            break
                        }
                        if c < 0x80 {
                            cursor &+= 1
                        } else {
                            let (_, len) = try decodeUTF8Scalar(at: cursor)
                            cursor &+= len
                        }
                    }
                    guard closed else { throw DirectJSONError.unexpectedEndOfInput }
                    continue
                }
                return
            }
            if b >= 0x80 {
                let (scalar, len) = try decodeUTF8Scalar(at: cursor)
                if Self.isJSON5UnicodeWhitespace(scalar) {
                    cursor &+= len
                    continue
                }
            }
            return
        }
    }

    // MARK: - Recursive Value & Container Scanning

    private mutating func scanValue(depth: Int) throws {
        guard depth <= maxDepth else {
            throw DirectJSONError.depthLimitExceeded
        }
        guard cursor < count else {
            throw DirectJSONError.unexpectedEndOfInput
        }
        switch bytes[cursor] {
        case 0x22, 0x27: // '"' or '\''
            try scanQuotedString()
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
        case 0x2B, 0x2D, 0x2E, 0x30...0x39, 0x49, 0x4E: // '+', '-', '.', '0'...'9', 'I', 'N'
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
            try skipWhitespaceAndComments()
            if cursor == count { break }
            guard bytes[cursor] == 0x2C else { throw DirectJSONError.unexpectedByte(offset: cursor) }
            cursor &+= 1
            try skipWhitespaceAndComments()
        }
        entries[headerIdx].aux = bloom
        entries[headerIdx].a = members
        entries[headerIdx].b = Int32(entryCount)
    }

    @inline(__always)
    private mutating func scanObjectMember(depth: Int, bloom: inout UInt16) throws {
        guard cursor < count else { throw DirectJSONError.unexpectedEndOfInput }
        let keyIdx = entryCount
        let b = bytes[cursor]
        if b == 0x22 || b == 0x27 {
            try scanQuotedString()
        } else {
            try scanIdentifierKey()
        }
        let keyEntry = entries[keyIdx]
        if keyEntry.flags == 0 {
            let first = UInt8(truncatingIfNeeded: keyEntry.aux)
            let last = UInt8(truncatingIfNeeded: keyEntry.aux >> 8)
            bloom |= keyBloomBit(length: Int(keyEntry.b), first: first, last: last)
        } else {
            bloom = 0xFFFF
        }
        try skipWhitespaceAndComments()
        guard cursor < count else { throw DirectJSONError.unexpectedEndOfInput }
        guard bytes[cursor] == 0x3A else { throw DirectJSONError.unexpectedByte(offset: cursor) }
        cursor &+= 1
        try skipWhitespaceAndComments()
        try scanValue(depth: depth)
    }

    private mutating func scanObject(depth: Int) throws {
        let nextDepth = depth &+ 1
        guard nextDepth <= maxDepth else {
            throw DirectJSONError.depthLimitExceeded
        }
        let headerIdx = entryCount
        append(TapeEntry(tag: .object, flags: 0, aux: 0, a: 0, b: 0))
        cursor &+= 1 // '{'
        try skipWhitespaceAndComments()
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
            try skipWhitespaceAndComments()
            guard cursor < count else { throw DirectJSONError.unexpectedEndOfInput }
            let delim = bytes[cursor]
            if delim == 0x2C { // ','
                cursor &+= 1
                try skipWhitespaceAndComments()
                guard cursor < count else { throw DirectJSONError.unexpectedEndOfInput }
                if bytes[cursor] != 0x7D {
                    continue
                }
            } else if delim != 0x7D {
                throw DirectJSONError.unexpectedByte(offset: cursor)
            }
            cursor &+= 1
            entries[headerIdx].aux = bloom
            entries[headerIdx].a = members
            entries[headerIdx].b = Int32(entryCount)
            return
        }
    }

    private mutating func scanArray(depth: Int) throws {
        let nextDepth = depth &+ 1
        guard nextDepth <= maxDepth else {
            throw DirectJSONError.depthLimitExceeded
        }
        let headerIdx = entryCount
        append(TapeEntry(tag: .array, flags: 0, aux: 0, a: 0, b: 0))
        cursor &+= 1 // '['
        try skipWhitespaceAndComments()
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
            try skipWhitespaceAndComments()
            guard cursor < count else { throw DirectJSONError.unexpectedEndOfInput }
            let delim = bytes[cursor]
            if delim == 0x2C { // ','
                cursor &+= 1
                try skipWhitespaceAndComments()
                guard cursor < count else { throw DirectJSONError.unexpectedEndOfInput }
                if bytes[cursor] != 0x5D {
                    continue
                }
            } else if delim != 0x5D {
                throw DirectJSONError.unexpectedByte(offset: cursor)
            }
            cursor &+= 1
            entries[headerIdx].a = elems
            entries[headerIdx].b = Int32(entryCount)
            return
        }
    }

    // MARK: - Unquoted ES5 Identifier Keys

    private mutating func parseUnicodeEscapeScalar(errorOffset: Int) throws -> Unicode.Scalar {
        guard cursor < count, bytes[cursor] == 0x75 else { // 'u'
            throw DirectJSONError.invalidEscape(offset: errorOffset)
        }
        cursor &+= 1
        let u0 = try JSONByteScanner.parseValidatedHex4(
            bytes: bytes,
            count: count,
            cursor: &cursor,
            errorOffset: errorOffset
        )
        if u0 >= 0xD800 && u0 <= 0xDBFF {
            guard cursor &+ 2 <= count, bytes[cursor] == 0x5C, bytes[cursor &+ 1] == 0x75 else {
                throw DirectJSONError.invalidEscape(offset: errorOffset)
            }
            cursor &+= 2
            let u1 = try JSONByteScanner.parseValidatedHex4(
                bytes: bytes,
                count: count,
                cursor: &cursor,
                errorOffset: errorOffset
            )
            guard u1 >= 0xDC00 && u1 <= 0xDFFF else {
                throw DirectJSONError.invalidEscape(offset: errorOffset)
            }
            let combined = 0x10000 &+ ((UInt32(u0 &- 0xD800) << 10) | UInt32(u1 &- 0xDC00))
            return Unicode.Scalar(combined)!
        }
        if u0 >= 0xDC00 && u0 <= 0xDFFF {
            throw DirectJSONError.invalidEscape(offset: errorOffset)
        }
        return Unicode.Scalar(UInt32(u0))!
    }

    private mutating func writeScalarUTF8(_ scalar: Unicode.Scalar) {
        normalized.ensureCapacity(4)
        normalized.count = JSONByteScanner.writeUTF8Scalar(scalar.value, to: normalized.buffer, at: normalized.count)
    }

    private mutating func scanIdentifierKey() throws {
        let outStart = normalized.count
        let startOffset = cursor
        let b0 = bytes[cursor]
        if Self.isASCIIIdentifierStart(b0) {
            normalized.writeByte(b0)
            cursor &+= 1
        } else if b0 == 0x5C {
            cursor &+= 1
            let scalar = try parseUnicodeEscapeScalar(errorOffset: startOffset)
            guard Self.isES5IdentifierStart(scalar) else {
                throw DirectJSONError.invalidEscape(offset: startOffset)
            }
            writeScalarUTF8(scalar)
        } else if b0 >= 0x80 {
            let (scalar, len) = try decodeUTF8Scalar(at: cursor)
            guard Self.isES5IdentifierStart(scalar) else {
                throw DirectJSONError.unexpectedByte(offset: startOffset)
            }
            normalized.writeRawBytes(bytes.advanced(by: cursor), count: len)
            cursor &+= len
        } else {
            throw DirectJSONError.unexpectedByte(offset: startOffset)
        }

        while cursor < count {
            let b = bytes[cursor]
            if Self.isASCIIIdentifierPart(b) {
                normalized.writeByte(b)
                cursor &+= 1
            } else if b == 0x5C {
                let escOffset = cursor
                cursor &+= 1
                let scalar = try parseUnicodeEscapeScalar(errorOffset: escOffset)
                guard Self.isES5IdentifierPart(scalar) else {
                    throw DirectJSONError.invalidEscape(offset: escOffset)
                }
                writeScalarUTF8(scalar)
            } else if b >= 0x80 {
                let (scalar, len) = try decodeUTF8Scalar(at: cursor)
                guard Self.isES5IdentifierPart(scalar) else { break }
                normalized.writeRawBytes(bytes.advanced(by: cursor), count: len)
                cursor &+= len
            } else {
                break
            }
        }

        try ensureNormalizedOffsetWithinInt32()
        let outLen = normalized.count &- outStart
        let aux = TapeReader.keyMeta(
            utf8Base: outLen > 0 ? normalized.buffer.advanced(by: outStart) : nil,
            length: outLen
        ).aux
        append(TapeEntry(tag: .string, flags: 0, aux: aux, a: Int32(outStart), b: Int32(outLen)))
    }

    // MARK: - Quoted JSON5 Strings ("..." and '...')

    private mutating func writeRFC8259ControlEscape(_ byte: UInt8) {
        switch byte {
        case 0x08: normalized.writeRawASCII("\\b")
        case 0x09: normalized.writeRawASCII("\\t")
        case 0x0A: normalized.writeRawASCII("\\n")
        case 0x0C: normalized.writeRawASCII("\\f")
        case 0x0D: normalized.writeRawASCII("\\r")
        default:
            normalized.ensureCapacity(6)
            let dst = normalized.buffer.advanced(by: normalized.count)
            dst[0] = 0x5C // '\'
            dst[1] = 0x75 // 'u'
            dst[2] = 0x30 // '0'
            dst[3] = 0x30 // '0'
            RawJSONBuffer.hexTable.withUTF8Buffer { hex in
                dst[4] = hex[Int(byte >> 4)]
                dst[5] = hex[Int(byte & 0x0F)]
            }
            normalized.count &+= 6
        }
    }

    private mutating func appendNormalizedScalar(_ scalar: Unicode.Scalar, hasEscapes: inout UInt8) {
        let v = scalar.value
        if v == 0x22 {
            normalized.writeRawASCII("\\\"")
            hasEscapes = 1
        } else if v == 0x5C {
            normalized.writeRawASCII("\\\\")
            hasEscapes = 1
        } else if v < 0x20 {
            writeRFC8259ControlEscape(UInt8(truncatingIfNeeded: v))
            hasEscapes = 1
        } else {
            writeScalarUTF8(scalar)
        }
    }

    private mutating func scanQuotedString() throws {
        let quote = bytes[cursor] // '"' or '\''
        cursor &+= 1
        let outStart = normalized.count
        var hasEscapes: UInt8 = 0

        while cursor < count {
            // Fast run of plain printable ASCII that needs no escaping in RFC 8259.
            let plainStart = cursor
            while cursor < count {
                let b = bytes[cursor]
                if b == quote || b == 0x5C || b == 0x22 || b < 0x20 || b >= 0x80 {
                    break
                }
                cursor &+= 1
            }
            if cursor > plainStart {
                normalized.writeRawBytes(bytes.advanced(by: plainStart), count: cursor &- plainStart)
            }
            guard cursor < count else {
                throw DirectJSONError.unexpectedEndOfInput
            }

            let b = bytes[cursor]
            if b == quote {
                cursor &+= 1
                try ensureNormalizedOffsetWithinInt32()
                let outLen = normalized.count &- outStart
                let aux = TapeReader.keyMeta(
                    utf8Base: outLen > 0 ? normalized.buffer.advanced(by: outStart) : nil,
                    length: outLen
                ).aux
                append(TapeEntry(tag: .string, flags: hasEscapes, aux: aux, a: Int32(outStart), b: Int32(outLen)))
                return
            }
            if b == 0x22 {
                // Unescaped '"' inside single-quoted string -> escape for RFC 8259 tape invariant.
                normalized.writeRawASCII("\\\"")
                hasEscapes = 1
                cursor &+= 1
                continue
            }
            if b == 0x0A || b == 0x0D {
                throw DirectJSONError.unescapedControlCharacter(offset: cursor)
            }
            if b < 0x20 {
                writeRFC8259ControlEscape(b)
                hasEscapes = 1
                cursor &+= 1
                continue
            }
            if b >= 0x80 {
                let runStart = cursor
                try JSONByteScanner.validateUTF8Run(bytes: bytes, count: count, cursor: &cursor)
                normalized.writeRawBytes(bytes.advanced(by: runStart), count: cursor &- runStart)
                continue
            }

            // Escape sequence starting at '\'.
            let escStart = cursor
            cursor &+= 1
            guard cursor < count else {
                throw DirectJSONError.unexpectedEndOfInput
            }
            let e = bytes[cursor]
            switch e {
            case 0x0A: // \<LF> line continuation
                cursor &+= 1
            case 0x0D: // \<CR> or \<CR><LF> line continuation
                cursor &+= 1
                if cursor < count && bytes[cursor] == 0x0A {
                    cursor &+= 1
                }
            case 0x22: // \"
                normalized.writeRawASCII("\\\"")
                hasEscapes = 1
                cursor &+= 1
            case 0x27: // \'
                normalized.writeByte(0x27)
                cursor &+= 1
            case 0x5C: // \\
                normalized.writeRawASCII("\\\\")
                hasEscapes = 1
                cursor &+= 1
            case 0x2F: // \/
                normalized.writeByte(0x2F)
                cursor &+= 1
            case 0x62: // \b
                normalized.writeRawASCII("\\b")
                hasEscapes = 1
                cursor &+= 1
            case 0x66: // \f
                normalized.writeRawASCII("\\f")
                hasEscapes = 1
                cursor &+= 1
            case 0x6E: // \n
                normalized.writeRawASCII("\\n")
                hasEscapes = 1
                cursor &+= 1
            case 0x72: // \r
                normalized.writeRawASCII("\\r")
                hasEscapes = 1
                cursor &+= 1
            case 0x74: // \t
                normalized.writeRawASCII("\\t")
                hasEscapes = 1
                cursor &+= 1
            case 0x76: // \v (U+000B)
                normalized.writeRawASCII("\\u000b")
                hasEscapes = 1
                cursor &+= 1
            case 0x30: // \0 (forbidden if followed by decimal digit '0'...'9')
                cursor &+= 1
                if cursor < count && bytes[cursor] >= 0x30 && bytes[cursor] <= 0x39 {
                    throw DirectJSONError.invalidEscape(offset: escStart)
                }
                normalized.writeRawASCII("\\u0000")
                hasEscapes = 1
            case 0x31...0x39: // octal/decimal escapes forbidden in JSON5
                throw DirectJSONError.invalidEscape(offset: escStart)
            case 0x78: // \xHH (Unicode scalar U+0000...U+00FF)
                cursor &+= 1
                guard cursor &+ 2 <= count,
                      let h0 = JSONByteScanner.hexValue(bytes[cursor]),
                      let h1 = JSONByteScanner.hexValue(bytes[cursor &+ 1]) else {
                    throw DirectJSONError.invalidEscape(offset: escStart)
                }
                cursor &+= 2
                let scalar = Unicode.Scalar(UInt32((h0 &<< 4) | h1))!
                appendNormalizedScalar(scalar, hasEscapes: &hasEscapes)
            case 0x75: // \uXXXX (including UTF-16 surrogate pairs)
                let scalar = try parseUnicodeEscapeScalar(errorOffset: escStart)
                appendNormalizedScalar(scalar, hasEscapes: &hasEscapes)
            default:
                if e >= 0x80 {
                    let (scalar, len) = try decodeUTF8Scalar(at: cursor)
                    cursor &+= len
                    // \<U+2028> / \<U+2029> are line continuations in JSON5 §5.1.
                    if scalar.value != 0x2028 && scalar.value != 0x2029 {
                        writeScalarUTF8(scalar)
                    }
                } else {
                    // JSON5 NonEscapeCharacter identity escape (e.g. \a -> a).
                    appendNormalizedScalar(Unicode.Scalar(e), hasEscapes: &hasEscapes)
                    cursor &+= 1
                }
            }
        }
        throw DirectJSONError.unexpectedEndOfInput
    }

    // MARK: - JSON5 Numbers

    private mutating func scanNumber() throws {
        let numStart = cursor
        let outStart = normalized.count
        var isNegative = false
        if bytes[cursor] == 0x2D {
            isNegative = true
            cursor &+= 1
        } else if bytes[cursor] == 0x2B {
            cursor &+= 1
        }
        guard cursor < count else {
            throw DirectJSONError.invalidNumber(offset: numStart)
        }

        let b = bytes[cursor]
        if b == 0x49 { // 'I' -> Infinity
            guard cursor &+ 8 <= count,
                  bytes[cursor &+ 1] == 0x6E, // n
                  bytes[cursor &+ 2] == 0x66, // f
                  bytes[cursor &+ 3] == 0x69, // i
                  bytes[cursor &+ 4] == 0x6E, // n
                  bytes[cursor &+ 5] == 0x69, // i
                  bytes[cursor &+ 6] == 0x74, // t
                  bytes[cursor &+ 7] == 0x79 else { // y
                throw DirectJSONError.invalidLiteral(offset: numStart)
            }
            cursor &+= 8
            if isNegative {
                normalized.writeRawASCII("-Infinity")
            } else {
                normalized.writeRawASCII("Infinity")
            }
            try ensureNormalizedOffsetWithinInt32()
            let flag = isNegative ? TapeEntry.NumberFlags.negativeInfinity : TapeEntry.NumberFlags.positiveInfinity
            append(TapeEntry(tag: .number, flags: flag, aux: 0, a: Int32(outStart), b: Int32(normalized.count &- outStart)))
            return
        }

        if b == 0x4E { // 'N' -> NaN
            guard cursor &+ 3 <= count,
                  bytes[cursor &+ 1] == 0x61, // a
                  bytes[cursor &+ 2] == 0x4E else { // N
                throw DirectJSONError.invalidLiteral(offset: numStart)
            }
            cursor &+= 3
            normalized.writeRawASCII("NaN")
            try ensureNormalizedOffsetWithinInt32()
            append(TapeEntry(tag: .number, flags: TapeEntry.NumberFlags.nan, aux: 0, a: Int32(outStart), b: Int32(normalized.count &- outStart)))
            return
        }

        // Hexadecimal integer: 0x... / 0X...
        if b == 0x30 && cursor &+ 1 < count && (bytes[cursor &+ 1] == 0x78 || bytes[cursor &+ 1] == 0x58) {
            cursor &+= 2
            let hexStart = cursor
            while cursor < count, JSONByteScanner.hexValue(bytes[cursor]) != nil {
                cursor &+= 1
            }
            guard cursor > hexStart else {
                throw DirectJSONError.invalidNumber(offset: numStart)
            }
            writeCanonicalHexInteger(from: hexStart, to: cursor, isNegative: isNegative)
            try ensureNormalizedOffsetWithinInt32()
            append(TapeEntry(tag: .number, flags: TapeEntry.NumberFlags.integer, aux: 0, a: Int32(outStart), b: Int32(normalized.count &- outStart)))
            return
        }

        // Decimal number (optional leading/trailing dot, optional exponent).
        guard b == 0x2E || (b >= 0x30 && b <= 0x39) else {
            throw DirectJSONError.invalidNumber(offset: numStart)
        }
        if isNegative {
            normalized.writeByte(0x2D)
        }

        var hasDot = false
        var hasExp = false

        if b == 0x2E {
            // Leading decimal point (.5) -> normalize to 0.5.
            hasDot = true
            cursor &+= 1
            let fracStart = cursor
            while cursor < count, bytes[cursor] >= 0x30 && bytes[cursor] <= 0x39 {
                cursor &+= 1
            }
            guard cursor > fracStart else {
                throw DirectJSONError.invalidNumber(offset: numStart)
            }
            normalized.writeRawASCII("0.")
            normalized.writeRawBytes(bytes.advanced(by: fracStart), count: cursor &- fracStart)
        } else {
            let intStart = cursor
            if b == 0x30 {
                cursor &+= 1
                // Leading zeros like 01 / +01 are forbidden in JSON5 §6.
                if cursor < count && bytes[cursor] >= 0x30 && bytes[cursor] <= 0x39 {
                    throw DirectJSONError.invalidNumber(offset: numStart)
                }
            } else {
                cursor &+= 1
                while cursor < count, bytes[cursor] >= 0x30 && bytes[cursor] <= 0x39 {
                    cursor &+= 1
                }
            }
            normalized.writeRawBytes(bytes.advanced(by: intStart), count: cursor &- intStart)

            if cursor < count && bytes[cursor] == 0x2E {
                hasDot = true
                cursor &+= 1
                let fracStart = cursor
                while cursor < count, bytes[cursor] >= 0x30 && bytes[cursor] <= 0x39 {
                    cursor &+= 1
                }
                normalized.writeByte(0x2E)
                if cursor > fracStart {
                    normalized.writeRawBytes(bytes.advanced(by: fracStart), count: cursor &- fracStart)
                } else {
                    // Trailing decimal point (5. / 5.e2) -> normalize to 5.0 / 5.0e2.
                    normalized.writeByte(0x30)
                }
            }
        }

        if cursor < count && (bytes[cursor] == 0x65 || bytes[cursor] == 0x45) {
            hasExp = true
            let expStart = cursor
            cursor &+= 1
            if cursor < count && (bytes[cursor] == 0x2B || bytes[cursor] == 0x2D) {
                cursor &+= 1
            }
            let digitsStart = cursor
            while cursor < count, bytes[cursor] >= 0x30 && bytes[cursor] <= 0x39 {
                cursor &+= 1
            }
            guard cursor > digitsStart else {
                throw DirectJSONError.invalidNumber(offset: numStart)
            }
            normalized.writeRawBytes(bytes.advanced(by: expStart), count: cursor &- expStart)
        }

        try ensureNormalizedOffsetWithinInt32()
        let flag = (hasDot || hasExp) ? TapeEntry.NumberFlags.float : TapeEntry.NumberFlags.integer
        append(TapeEntry(tag: .number, flags: flag, aux: 0, a: Int32(outStart), b: Int32(normalized.count &- outStart)))
    }

    private mutating func writeCanonicalHexInteger(from start: Int, to end: Int, isNegative: Bool) {
        var sigStart = start
        while sigStart < end && bytes[sigStart] == 0x30 {
            sigStart &+= 1
        }
        let sigLen = end &- sigStart
        if isNegative {
            normalized.writeByte(0x2D)
        }
        if sigLen == 0 {
            normalized.writeByte(0x30)
            return
        }
        if sigLen <= 16 {
            var value: UInt64 = 0
            var p = sigStart
            while p < end {
                let d = UInt64(JSONByteScanner.hexValue(bytes[p])!)
                value = (value &<< 4) | d
                p &+= 1
            }
            normalized.writeUInt64(value)
            return
        }
        // Arbitrary-precision base-16 to base-10 conversion in 7-hex-digit (28-bit) chunks
        // (max limb * 2^28 + 2^28 < 2.7e17 << UInt64.max).
        let base: UInt64 = 1_000_000_000
        var limbs: [UInt32] = []
        limbs.reserveCapacity((sigLen / 7) + 2)
        var p = sigStart
        while p < end {
            var chunkVal: UInt64 = 0
            var shift = 0
            while shift < 28 && p < end {
                chunkVal = (chunkVal &<< 4) | UInt64(JSONByteScanner.hexValue(bytes[p])!)
                shift &+= 4
                p &+= 1
            }
            let mul = UInt64(1) &<< shift
            var carry = chunkVal
            for i in 0..<limbs.count {
                let prod = UInt64(limbs[i]) &* mul &+ carry
                limbs[i] = UInt32(prod % base)
                carry = prod / base
            }
            while carry > 0 {
                limbs.append(UInt32(carry % base))
                carry /= base
            }
        }
        guard let top = limbs.last else {
            normalized.writeByte(0x30)
            return
        }
        normalized.writeUInt64(UInt64(top))
        var idx = limbs.count &- 2
        while idx >= 0 {
            let chunk = limbs[idx]
            normalized.ensureCapacity(9)
            let dst = normalized.buffer.advanced(by: normalized.count)
            var v = chunk
            var pos = 8
            while pos >= 0 {
                dst[pos] = 0x30 &+ UInt8(v % 10)
                v /= 10
                pos &-= 1
            }
            normalized.count &+= 9
            idx &-= 1
        }
    }
}
