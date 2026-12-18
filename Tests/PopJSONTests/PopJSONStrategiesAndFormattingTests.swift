import Foundation
import PopJSON
import Testing

@Suite struct PopJSONStrategiesAndFormattingTests {
    private static let prefixKey = CodingUserInfoKey(rawValue: "prefix")!
    private static let multiplierKey = CodingUserInfoKey(rawValue: "multiplier")!

    // MARK: - Key Decoding & Encoding Strategies

    private struct DynamicKeyProbe: Codable {
        var values: [String: Int] = [:]

        struct DynKey: CodingKey {
            var stringValue: String
            var intValue: Int? { nil }
            init(stringValue: String) { self.stringValue = stringValue }
            init?(intValue: Int) { nil }
        }

        init(_ values: [String: Int]) { self.values = values }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: DynKey.self)
            for k in c.allKeys {
                values[k.stringValue] = try c.decode(Int.self, forKey: k)
            }
        }

        func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: DynKey.self)
            for (k, v) in values {
                try c.encode(v, forKey: DynKey(stringValue: k))
            }
        }
    }

    @Test func snakeCaseKeyDecodingMatchesFoundation() throws {
        let cases = [
            "", "_", "__", "___", "a", "a_b", "foo_bar", "foo_bar_baz",
            "_foo_bar", "foo_bar_", "_foo_bar_", "__foo__bar__", "foo__bar",
            "FOO", "FOO_BAR", "FOO_BAR_BAZ", "foo_BAR", "foo_barBaz", "fooBar_baz",
            "foo_1bar", "foo_1bar2baz", "foo_123bar", "foo_a1b", "1_2", "a_1_b", "a_b1_c",
            "html_url", "user_id", "alreadyCamel", "AlreadyPascal", "a_b_c",
            "_a", "a_", "_FOO_BAR_",
            "a_b-c", "a_b.c", "a_b's",
            "café_au_lait", "foo_über", "α_β", "a_ß", "a_ǆ", "a_ABc",
            "user_中文name", "user_a東京ID", "user_אבname", "user_ǄValue", "user_aⅠbc",
            "user_aⒶbc", "user_aʼb", "user_a’b", "user_a·b", "user_a\u{200D}b",
            "a_b^c", "a_b`c", "a_b''c", "a_'b", "a_b\u{20DD}c",
            "a_éÉ", "é_É", "a_1-b", "a_foo-bar", "a_foo.bar", "a_foo/bar",
            "a__b__c", "A_B_C", "_A_B_", "a_bC_dE", "a_iOS", "a_URL",
            String(repeating: "long_segment_", count: 30) + "tail",
        ]

        var popDec = PopJSONDecoder()
        popDec.keyDecodingStrategy = .convertFromSnakeCase
        let foundDec = JSONDecoder()
        foundDec.keyDecodingStrategy = .convertFromSnakeCase

        for rawKey in cases {
            let payload = try PopJSONEncoder().encode([rawKey: 1])
            let popProbe = try popDec.decode(DynamicKeyProbe.self, from: payload)
            let foundProbe = try foundDec.decode(DynamicKeyProbe.self, from: payload)
            #expect(popProbe.values == foundProbe.values, "Mismatch for key \(rawKey.debugDescription): pop=\(popProbe.values) found=\(foundProbe.values)")
        }

        // JSON-escaped underscore key (\u005f) converts identically.
        struct EscapedTarget: Decodable, Equatable { let firstName: String }
        let escapedData = Data(#"{"first\u005fname":"Ada"}"#.utf8)
        #expect(try popDec.decode(EscapedTarget.self, from: escapedData) == EscapedTarget(firstName: "Ada"))
        #expect(try foundDec.decode(EscapedTarget.self, from: escapedData) == EscapedTarget(firstName: "Ada"))
    }

    @Test func snakeCaseKeepsDistinctMixedScriptKeys() throws {
        struct Payload: Decodable, Equatable {
            let user中文Name: String?
            let user中文name: String?
        }

        // If 文 continues the preceding word, both keys map to user中文name
        // and the second value is silently discarded.
        let data = Data(#"{"user_\u4e2d\u6587name":"Ada","user中文name":"Grace"}"#.utf8)
        var pop = PopJSONDecoder()
        pop.keyDecodingStrategy = .convertFromSnakeCase
        let foundation = JSONDecoder()
        foundation.keyDecodingStrategy = .convertFromSnakeCase

        let expected = try foundation.decode(Payload.self, from: data)
        #expect(expected == Payload(user中文Name: "Ada", user中文name: "Grace"))
        #expect(try pop.decode(Payload.self, from: data) == expected)
        #expect(try PopJSONDocument(data: data).decode(Payload.self, using: pop) == expected)
    }

    @Test func snakeCaseKeyEncodingMatchesFoundation() throws {
        let cases = [
            "", "_", "__", "___", "a", "A", "AB", "Ab", "aB", "camelCase",
            "simpleKey", "userID", "URLString", "getHTTPResponseCode", "HTMLParser",
            "_leadingUnderscore", "trailingUnderscore_", "_both_", "__double__Under__",
            "snake_case", "already_SNAKE_Case", "a1B2", "myURL2", "123ABC", "v2API",
            "fooBarBaz", "aBCd", "ABCd", "A_B", "foo_Bar", "fooBar_", "a1b2",
            "A_b", "ABC_d", "AB1c", "FOO_bar", "A1b", "A__b", "AB_cd", "a_B", "aB_c",
            "HTTP2Client", "URL2String", "aBC1d",
            "caféAuLait", "überDriver", "myJSONValue", "ipAddress", "iOSVersion", "macOS26",
            "userǅvalue", "userᾈVal", "aⅠbc", "aⒶbc", "aᵀbc", "aBⅰd", "aBⓐd",
            "userA\u{345}b", "userE\u{301}mail", "xA\u{0600}b", "\u{0600}Ab", "x\u{0600}Ab",
            "éÉ", "Éé", "ÉÉé", "ßA", "Aß", "a-B", "URL_String", "aB-c", "AB-c", "a_B_c",
            "foo1Bar", "foo1BAR", "foo1BARbaz", "X", "XY", "XYZ", "XYZ1",
            "1X", "1XY", "1XYz", "ÄÖÜa", "caféBar",
            String(repeating: "longCamelWord", count: 30),
        ]

        var popEnc = PopJSONEncoder()
        popEnc.keyEncodingStrategy = .convertToSnakeCase
        let foundEnc = JSONEncoder()
        foundEnc.keyEncodingStrategy = .convertToSnakeCase

        for swiftKey in cases {
            let popData = try popEnc.encode(DynamicKeyProbe([swiftKey: 1]))
            let foundData = try foundEnc.encode(DynamicKeyProbe([swiftKey: 1]))
            let popDict = try PopJSONDecoder().decode([String: Int].self, from: popData)
            let foundDict = try JSONDecoder().decode([String: Int].self, from: foundData)
            #expect(popDict == foundDict, "Mismatch for key \(swiftKey.debugDescription): pop=\(popDict) found=\(foundDict)")
        }
    }

    @Test func snakeCasePreservesPrependClustersAtAdjacentCaseMatches() throws {
        // Use explicit expectations here. Foundation can trap on this input.
        var encoder = PopJSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        for prefix in ["\u{0600}", "\u{0600}\u{0600}", "\u{110BD}"] {
            let input = "x\(prefix)A\(prefix)b"
            let data = try encoder.encode(DynamicKeyProbe([input: 1]))
            let decoded = try PopJSONDecoder().decode([String: Int].self, from: data)
            #expect(decoded == ["x_\(prefix)a\(prefix)b": 1])
        }
    }

    @Test func keyStrategiesHandleStructsDuplicatesDictionariesAndCustomPaths() throws {
        struct Child: Codable, Equatable {
            let itemName: String
            let itemCount: Int
            let optionalNote: String?
        }
        struct Envelope: Codable, Equatable {
            let userId: Int
            let primaryChild: Child
            let allChildren: [Child]
            let rawMetadata: [String: Child]
            let optionalMap: [String: Int?]
            let rawJson: JSONValue
        }

        let sample = Envelope(
            userId: 42,
            primaryChild: Child(itemName: "alpha", itemCount: 1, optionalNote: nil),
            allChildren: [
                Child(itemName: "beta", itemCount: 2, optionalNote: "note"),
            ],
            rawMetadata: [
                "keep_raw_Key": Child(itemName: "gamma", itemCount: 3, optionalNote: nil),
            ],
            optionalMap: ["raw_Nil": nil, "raw_Val": 9],
            rawJson: .object(["raw_JsonKey": .number(7)])
        )

        var popEnc = PopJSONEncoder()
        popEnc.keyEncodingStrategy = .convertToSnakeCase
        var popDec = PopJSONDecoder()
        popDec.keyDecodingStrategy = .convertFromSnakeCase
        let foundEnc = JSONEncoder()
        foundEnc.keyEncodingStrategy = .convertToSnakeCase
        let foundDec = JSONDecoder()
        foundDec.keyDecodingStrategy = .convertFromSnakeCase

        let popData = try popEnc.encode(sample)
        let foundData = try foundEnc.encode(sample)

        // Verify Dictionary<String, _> and JSONValue keys are exempt while nested struct keys ARE converted.
        let tree = try JSONValue.decode(from: popData)
        #expect(tree["user_id"] == .number(42))
        #expect(tree["raw_metadata"]?["keep_raw_Key"]?["item_name"] == .string("gamma"))
        #expect(tree["optional_map"]?["raw_Nil"] == .null)
        #expect(tree["optional_map"]?["raw_Val"] == .number(9))
        #expect(tree["raw_json"]?["raw_JsonKey"] == .number(7))

        #expect(try popDec.decode(Envelope.self, from: popData) == sample)
        #expect(try foundDec.decode(Envelope.self, from: popData) == sample)
        #expect(try popDec.decode(Envelope.self, from: foundData) == sample)

        // Duplicate keys after snake_case conversion: first occurrence wins & allKeys is deduplicated.
        struct DupTarget: Decodable, Equatable { let fooBar: Int }
        struct AllKeysCounter: Decodable {
            enum K: String, CodingKey { case fooBar }
            let keys: [String]
            let value: Int
            init(from decoder: Decoder) throws {
                let c = try decoder.container(keyedBy: K.self)
                keys = c.allKeys.map(\.stringValue)
                value = try c.decode(Int.self, forKey: .fooBar)
            }
        }
        let dup1 = Data(#"{"foo_bar":1,"fooBar":2}"#.utf8)
        let dup2 = Data(#"{"fooBar":2,"foo_bar":1}"#.utf8)
        #expect(try popDec.decode(DupTarget.self, from: dup1).fooBar == 1)
        #expect(try popDec.decode(DupTarget.self, from: dup2).fooBar == 2)
        let counted = try popDec.decode(AllKeysCounter.self, from: dup1)
        #expect(counted.keys == ["fooBar"])
        #expect(counted.value == 1)

        // Error codingPath uses converted Swift keys, not raw snake_case wire keys.
        do {
            _ = try popDec.decode(
                Envelope.self,
                from: Data(#"{"user_id":1,"primary_child":{"item_name":"ok","item_count":"bad"},"all_children":[],"raw_metadata":{},"optional_map":{},"raw_json":null}"#.utf8)
            )
            Issue.record("Expected typeMismatch error")
        } catch DecodingError.typeMismatch(_, let ctx) {
            #expect(ctx.codingPath.map(\.stringValue) == ["primaryChild", "itemCount"])
        }

        // Duplicate key overwrite (last-write-wins) after convertToSnakeCase on encode.
        struct CollideEncode: Encodable {
            let fooBar: Int
            let foo_bar: Int
        }
        let collided = try popEnc.encode(CollideEncode(fooBar: 1, foo_bar: 2))
        #expect(String(decoding: collided, as: UTF8.self) == #"{"foo_bar":2}"#)

        // Custom key decoding/encoding strategies preserve exact codingPath, superEncoder/superDecoder, and reopened nested containers.
        struct CustomKey: CodingKey {
            let stringValue: String
            let intValue: Int?
            init(stringValue: String) { self.stringValue = stringValue; self.intValue = nil }
            init?(intValue: Int) { self.stringValue = "Index \(intValue)"; self.intValue = intValue }
        }
        final class PathRecorder: @unchecked Sendable {
            var paths: [[String]] = []
        }

        struct ManualNested: Codable, Equatable {
            let a: Int
            let b: Int
            let sup: String
            enum K: String, CodingKey { case group, mySuper }
            enum G: String, CodingKey { case firstField, secondField }

            init(a: Int, b: Int, sup: String) { self.a = a; self.b = b; self.sup = sup }

            func encode(to encoder: Encoder) throws {
                var root = encoder.container(keyedBy: K.self)
                var g1 = root.nestedContainer(keyedBy: G.self, forKey: .group)
                try g1.encode(a, forKey: .firstField)
                var g2 = root.nestedContainer(keyedBy: G.self, forKey: .group)
                try g2.encode(b, forKey: .secondField)
                var s = root.superEncoder(forKey: .mySuper).singleValueContainer()
                try s.encode(sup)
            }

            init(from decoder: Decoder) throws {
                let root = try decoder.container(keyedBy: K.self)
                let g = try root.nestedContainer(keyedBy: G.self, forKey: .group)
                a = try g.decode(Int.self, forKey: .firstField)
                b = try g.decode(Int.self, forKey: .secondField)
                sup = try String(from: root.superDecoder(forKey: .mySuper))
            }
        }

        let encRecorder = PathRecorder()
        var customEnc = PopJSONEncoder()
        customEnc.keyEncodingStrategy = .custom { path in
            encRecorder.paths.append(path.map(\.stringValue))
            return CustomKey(stringValue: "x_" + path.last!.stringValue)
        }
        let manual = ManualNested(a: 10, b: 20, sup: "hello")
        let customEncoded = try customEnc.encode(manual)
        #expect(encRecorder.paths == [
            ["group"],
            ["group", "firstField"],
            ["group"],
            ["group", "secondField"],
            ["mySuper"],
        ])
        let customTree = try JSONValue.decode(from: customEncoded)
        #expect(customTree["x_group"]?["x_firstField"] == .number(10))
        #expect(customTree["x_group"]?["x_secondField"] == .number(20))
        #expect(customTree["x_mySuper"] == .string("hello"))

        let decRecorder = PathRecorder()
        var customDec = PopJSONDecoder()
        customDec.keyDecodingStrategy = .custom { path in
            decRecorder.paths.append(path.map(\.stringValue))
            let last = path.last!.stringValue
            let stripped = last.hasPrefix("x_") ? String(last.dropFirst(2)) : last
            return CustomKey(stringValue: stripped)
        }
        let customDecoded = try customDec.decode(ManualNested.self, from: customEncoded)
        #expect(customDecoded == manual)
        #expect(decRecorder.paths.contains(["x_group"]))
        #expect(decRecorder.paths.contains(["group", "x_firstField"]))
        #expect(decRecorder.paths.contains(["group", "x_secondField"]))
    }

    // MARK: - Output Formatting (.prettyPrinted, .indentationTwoSpaces, .sortedKeys, .escapeUnicode, .newlineAtEnd)

    @Test func outputFormattingOptionsWorkIndividuallyAndCombined() throws {
        struct Sample: Encodable {
            let z: [Int]
            let a: [String: Int]
            let emptyArr: [Int]
            let emptyObj: [String: Int]
        }
        let value = Sample(z: [1, 2], a: ["b": 2, "a": 1], emptyArr: [], emptyObj: [:])

        // 1. .prettyPrinted (4 spaces) + .sortedKeys
        var enc4 = PopJSONEncoder()
        enc4.outputFormatting = [.prettyPrinted, .sortedKeys]
        let out4 = String(decoding: try enc4.encode(value), as: UTF8.self)
        let expected4 = """
        {
            "a": {
                "a": 1,
                "b": 2
            },
            "emptyArr": [],
            "emptyObj": {},
            "z": [
                1,
                2
            ]
        }
        """
        #expect(out4 == expected4)

        // 2. .indentationTwoSpaces (implies prettyPrinted) + .sortedKeys + .newlineAtEnd
        var enc2 = PopJSONEncoder()
        enc2.outputFormatting = [.indentationTwoSpaces, .sortedKeys, .newlineAtEnd]
        let out2 = String(decoding: try enc2.encode(value), as: UTF8.self)
        let expected2 = """
        {
          "a": {
            "a": 1,
            "b": 2
          },
          "emptyArr": [],
          "emptyObj": {},
          "z": [
            1,
            2
          ]
        }
        """ + "\n"
        #expect(out2 == expected2)

        // 3. .prettyPrinted + .indentationTwoSpaces together -> 2 spaces
        var encBoth = PopJSONEncoder()
        encBoth.outputFormatting = [.prettyPrinted, .indentationTwoSpaces, .sortedKeys]
        let outBoth = String(decoding: try encBoth.encode(value), as: UTF8.self)
        #expect(outBoth + "\n" == expected2)

        // 4. .prettyPrinted without .sortedKeys (iterative linear pretty-printer path)
        var encPrettyOnly = PopJSONEncoder()
        encPrettyOnly.outputFormatting = [.indentationTwoSpaces]
        struct Ordered: Encodable { let b: String; let a: [Int]; let c: [String: Int] }
        let outPrettyOnly = String(decoding: try encPrettyOnly.encode(Ordered(b: "hi: {a, [b]}", a: [1, 2], c: [:])), as: UTF8.self)
        let expectedPrettyOnly = """
        {
          "b": "hi: {a, [b]}",
          "a": [
            1,
            2
          ],
          "c": {}
        }
        """
        #expect(outPrettyOnly == expectedPrettyOnly)

        // 5. .newlineAtEnd standalone (zero-copy append)
        var encNL = PopJSONEncoder()
        encNL.outputFormatting = [.newlineAtEnd]
        #expect(String(decoding: try encNL.encode([1, 2, 3]), as: UTF8.self) == "[1,2,3]\n")
        #expect(String(decoding: try encNL.encode("plain"), as: UTF8.self) == "\"plain\"\n")
        #expect(String(decoding: try encNL.encode([String: Int]()), as: UTF8.self) == "{}\n")

        // 6. .sortedKeys compact matches Foundation's key ordering including control chars, slashes, and Unicode.
        let sortDict = [
            "a b": 1, "a\tb": 2, "a\\b": 3, "B": 4, "a": 5,
            "é": 6, "z": 8, "😀": 9, "\u{FF01}": 10, "a/b": 11,
        ]
        var encSorted = PopJSONEncoder()
        encSorted.outputFormatting = [.sortedKeys]
        let popSorted = String(decoding: try encSorted.encode(sortDict), as: UTF8.self)
        let foundSortedEnc = JSONEncoder()
        foundSortedEnc.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let foundSorted = String(decoding: try foundSortedEnc.encode(sortDict), as: UTF8.self)
        #expect(popSorted == foundSorted)

        // 7. .escapeUnicode + .sortedKeys + .escapeSlashes -> pure ASCII output, still sorted by unescaped UTF-8!
        var encAscii = PopJSONEncoder()
        encAscii.outputFormatting = [.escapeUnicode, .escapeSlashes, .sortedKeys]
        let uniPayload: [String: String] = [
            "z": "中文/🚀",
            "é": "café/€",
            "a": "hello",
            "🚀": "surrogate_key",
        ]
        let asciiData = try encAscii.encode(uniPayload)
        #expect(asciiData.allSatisfy { $0 < 0x80 }, "escapeUnicode output must be 100% ASCII")
        let asciiText = String(decoding: asciiData, as: UTF8.self)
        #expect(asciiText == #"{"a":"hello","z":"\u4e2d\u6587\/\ud83d\ude80","\u00e9":"caf\u00e9\/\u20ac","\ud83d\ude80":"surrogate_key"}"#)
        #expect(try PopJSONDecoder().decode([String: String].self, from: asciiData) == uniPayload)
        #expect(try JSONDecoder().decode([String: String].self, from: asciiData) == uniPayload)

        // DirectJSONWriter & JSONValue.encodeDirect also honor escapeUnicode.
        let directUni = try JSONValue.object(["k": .string("日本🚀/ok")]).encodeDirect(escapeSlashes: true, escapeUnicode: true)
        #expect(directUni.allSatisfy { $0 < 0x80 })
        #expect(String(decoding: directUni, as: UTF8.self) == #"{"k":"\u65e5\u672c\ud83d\ude80\/ok"}"#)

        // 8. Lossless precision preservation (Decimal, Int128, UInt128, -0.0) and deep nesting under sorted + pretty.
        struct PrecisionBox: Codable, Equatable {
            let negZero: Double
            let exact: Decimal
            let bigSigned: Int128
            let bigUnsigned: UInt128
        }
        let pBox = PrecisionBox(
            negZero: -0.0,
            exact: try #require(Decimal(string: "12345678901234567890.123456789", locale: Locale(identifier: "en_US_POSIX"))),
            bigSigned: Int128.min,
            bigUnsigned: UInt128.max
        )
        let pEncoded = try enc2.encode(pBox)
        let pDecoded = try PopJSONDecoder().decode(PrecisionBox.self, from: pEncoded)
        #expect(pDecoded == pBox)
        #expect(pDecoded.negZero.bitPattern == (-0.0).bitPattern)

        // Deep nesting (depth 150) under sortedKeys + prettyPrinted (iterative formatter, zero stack overflow).
        var deep: JSONValue = .object(["b": .number(2), "a": .number(1)])
        for i in 0..<150 {
            deep = i.isMultiple(of: 2) ? .object(["z": deep, "a": .number(Double(i))]) : .array([deep])
        }
        let deepFormatted = try enc2.encode(deep)
        #expect(try JSONValue.decode(from: deepFormatted) == deep)
    }

    // MARK: - Non-Conforming Float Strategies

    @Test func nonConformingFloatStrategiesRoundTripAcrossAllContainers() throws {
        struct FloatRecord: Codable {
            let dPos: Double
            let dNeg: Double
            let dNan: Double
            let dOpt: Double?
            let dFin: Double
            let fPos: Float
            let fNeg: Float
            let fNan: Float
            let fOpt: Float?
            let dArr: [Double]
            let dMat: [[Double]]
            let fArr: [Float]
            let dict: [String: Double]
        }

        let record = FloatRecord(
            dPos: .infinity,
            dNeg: -.infinity,
            dNan: .nan,
            dOpt: .infinity,
            dFin: 3.25,
            fPos: .infinity,
            fNeg: -.infinity,
            fNan: .nan,
            fOpt: -.infinity,
            dArr: [1.0, .infinity, -.infinity, .nan],
            dMat: [[.nan, 2.5], [.infinity, -.infinity]],
            fArr: [.nan, .infinity, -.infinity, -0.5],
            dict: ["pos": .infinity, "neg": -.infinity, "nan": .nan, "ok": 4.0]
        )

        var enc = PopJSONEncoder()
        enc.nonConformingFloatEncodingStrategy = .convertToString(
            positiveInfinity: "+INF",
            negativeInfinity: "-INF",
            nan: "NaN/\"无\""
        )
        enc.outputFormatting = [.escapeUnicode, .escapeSlashes, .sortedKeys]

        var dec = PopJSONDecoder()
        dec.nonConformingFloatDecodingStrategy = .convertFromString(
            positiveInfinity: "+INF",
            negativeInfinity: "-INF",
            nan: "NaN/\"无\""
        )

        let data = try enc.encode(record)
        let decoded = try dec.decode(FloatRecord.self, from: data)
        #expect(decoded.dPos == .infinity)
        #expect(decoded.dNeg == -.infinity)
        #expect(decoded.dNan.isNaN)
        #expect(decoded.dOpt == .infinity)
        #expect(decoded.dFin == 3.25)
        #expect(decoded.fPos == .infinity)
        #expect(decoded.fNeg == -.infinity)
        #expect(decoded.fNan.isNaN)
        #expect(decoded.fOpt == -.infinity)
        #expect(decoded.dArr[0] == 1.0 && decoded.dArr[1] == .infinity && decoded.dArr[2] == -.infinity && decoded.dArr[3].isNaN)
        #expect(decoded.dMat[0][0].isNaN && decoded.dMat[0][1] == 2.5 && decoded.dMat[1][0] == .infinity && decoded.dMat[1][1] == -.infinity)
        #expect(decoded.fArr[0].isNaN && decoded.fArr[1] == .infinity && decoded.fArr[2] == -.infinity && decoded.fArr[3] == -0.5)
        #expect(decoded.dict["pos"] == .infinity && decoded.dict["neg"] == -.infinity && decoded.dict["nan"]?.isNaN == true && decoded.dict["ok"] == 4.0)

        // Cross-check standard tokens directly against Foundation.JSONDecoder & JSONEncoder!
        var plainEnc = PopJSONEncoder()
        plainEnc.nonConformingFloatEncodingStrategy = .convertToString(positiveInfinity: "+INF", negativeInfinity: "-INF", nan: "NaN")
        let plainData = try plainEnc.encode(record)
        let foundDec = JSONDecoder()
        foundDec.nonConformingFloatDecodingStrategy = .convertFromString(positiveInfinity: "+INF", negativeInfinity: "-INF", nan: "NaN")
        let foundDecoded = try foundDec.decode(FloatRecord.self, from: plainData)
        #expect(foundDecoded.dPos == .infinity && foundDecoded.dNeg == -.infinity && foundDecoded.dNan.isNaN && foundDecoded.fNan.isNaN)

        let foundEnc = JSONEncoder()
        foundEnc.nonConformingFloatEncodingStrategy = .convertToString(positiveInfinity: "+INF", negativeInfinity: "-INF", nan: "NaN")
        var plainDec = PopJSONDecoder()
        plainDec.nonConformingFloatDecodingStrategy = .convertFromString(positiveInfinity: "+INF", negativeInfinity: "-INF", nan: "NaN")
        let fromFound = try plainDec.decode(FloatRecord.self, from: try foundEnc.encode(record))
        #expect(fromFound.dPos == .infinity && fromFound.dNeg == -.infinity && fromFound.dNan.isNaN && fromFound.fPos == .infinity && fromFound.fNan.isNaN)

        // JSONValue.number non-finite encoding honors strategy.
        let jvEncoded = try enc.encode(JSONValue.array([.number(.infinity), .number(-.infinity), .number(.nan)]))
        #expect(try PopJSONDecoder().decode([String].self, from: jvEncoded) == ["+INF", "-INF", "NaN/\"无\""])

        // Top-level Double & Float single-value encode/decode.
        let topD = try enc.encode(Double.nan)
        #expect(try dec.decode(Double.self, from: topD).isNaN)
        let topF = try enc.encode(Float.infinity)
        #expect(try dec.decode(Float.self, from: topF) == .infinity)

        // Non-matching string still throws DecodingError.typeMismatch.
        do {
            _ = try dec.decode(Double.self, from: Data(#""not_a_float""#.utf8))
            Issue.record("Expected typeMismatch")
        } catch DecodingError.typeMismatch {}

        // Out-of-range numeric literal still throws DecodingError.dataCorrupted.
        do {
            _ = try dec.decode(Double.self, from: Data("1e400".utf8))
            Issue.record("Expected dataCorrupted")
        } catch DecodingError.dataCorrupted {}
        do {
            _ = try dec.decode(Float.self, from: Data("1e100".utf8))
            Issue.record("Expected dataCorrupted")
        } catch DecodingError.dataCorrupted {}
    }

    // MARK: - Date & Data Strategies (.custom, Pure-Swift ISO-8601 & Base64 Fast Paths)

    @Test func pureSwiftISO8601FastPathMatchesFoundationAndRejectsInvalidDates() throws {
        var popEnc = PopJSONEncoder(); popEnc.dateEncodingStrategy = .iso8601
        var popDec = PopJSONDecoder(); popDec.dateDecodingStrategy = .iso8601
        let foundEnc = JSONEncoder(); foundEnc.dateEncodingStrategy = .iso8601
        let foundDec = JSONDecoder(); foundDec.dateDecodingStrategy = .iso8601

        let testDates: [Date] = [
            Date(timeIntervalSince1970: 0),
            Date(timeIntervalSinceReferenceDate: 0),
            Date(timeIntervalSince1970: 1_760_000_000),
            Date(timeIntervalSince1970: 1_760_000_000.125),
            Date(timeIntervalSince1970: 1_760_000_000.999),
            Date(timeIntervalSince1970: -1),
            Date(timeIntervalSince1970: -0.5),
            Date(timeIntervalSince1970: -0.9),
            Date(timeIntervalSince1970: 951_782_400),        // 2000-02-29T00:00:00Z
            Date(timeIntervalSince1970: 1_709_251_199),      // 2024-02-29T23:59:59Z
            Date(timeIntervalSince1970: -12_212_553_600),    // 1583-01-01T00:00:00Z
            Date(timeIntervalSince1970: 253_402_300_799),    // 9999-12-31T23:59:59Z
            Date(timeIntervalSince1970: 253_402_300_800),    // 10000-01-01T00:00:00Z (fallback)
            Date(timeIntervalSince1970: -62_135_596_800),    // year 0001 (fallback)
        ]

        for date in testDates {
            let popOut = try popEnc.encode(date)
            let foundOut = try foundEnc.encode(date)
            #expect(popOut == foundOut, "ISO-8601 encode mismatch for \(date): pop=\(String(decoding: popOut, as: UTF8.self)) found=\(String(decoding: foundOut, as: UTF8.self))")
        }

        let validStrings = [
            "1970-01-01T00:00:00Z",
            "2001-01-01T00:00:00Z",
            "1969-12-31T23:59:59Z",
            "1969-12-31T23:59:59.5Z",
            "2026-01-01T00:00:00Z",
            "2026-01-01T00:00:00z",
            "2026-01-01T00:00:00.1Z",
            "2026-01-01T00:00:00.123Z",
            "2026-01-01T00:00:00.123456Z",
            "2026-01-01T00:00:00+08:00",
            "2026-01-01T00:00:00-05:30",
            "2026-01-01T00:00:00+0800",
            "2026-01-01T00:00:00-0530",
            "2026-01-01T00:00:00+08",
            "2024-02-29T23:59:59Z",
            "1583-01-01T00:00:00Z",
            "9999-12-31T23:59:59Z",
            "0001-01-01T00:00:00Z",
        ]
        for s in validStrings {
            let payload = Data("\"\(s)\"".utf8)
            let popDate = try popDec.decode(Date.self, from: payload)
            let foundDate = try foundDec.decode(Date.self, from: payload)
            #expect(abs(popDate.timeIntervalSinceReferenceDate - foundDate.timeIntervalSinceReferenceDate) < 1e-6, "Mismatch for \(s)")
        }

        // JSON-escaped ISO-8601 string (\u005a == 'Z').
        let escapedISO = Data(#""2026-01-01T00:00:00\u005a""#.utf8)
        #expect(try popDec.decode(Date.self, from: escapedISO) == foundDec.decode(Date.self, from: escapedISO))

        // Invalid ISO-8601 strings are rejected cleanly.
        let invalidStrings = [
            "",
            "not-a-date",
            "2026-01-01",
            "2026-13-01T00:00:00Z",
            "2026-00-01T00:00:00Z",
            "2026-01-32T00:00:00Z",
            "2026-02-29T00:00:00Z",
            "2026-01-01T25:00:00Z",
            "2026-01-01T00:60:00Z",
            "2026-01-01T00:00:00.Z",
            "2026-01-01T00:00:00Zextra",
            "2026-01-01T00:00:00+25:00",
            "2026-01-01T00:00:00+08:60",
            "2026-01-01T00:00:00.123abcZ",
        ]
        for bad in invalidStrings {
            #expect(throws: DecodingError.self, "Expected invalid ISO-8601 rejection for \(bad)") {
                _ = try popDec.decode(Date.self, from: Data("\"\(bad)\"".utf8))
            }
        }
    }

    @Test func iso8601SecondResolutionOffsets() throws {
        struct Event: Decodable { let timestamp: Date }
        var pop = PopJSONDecoder()
        pop.dateDecodingStrategy = .iso8601
        let foundation = JSONDecoder()
        foundation.dateDecodingStrategy = .iso8601

        // Historical time zones can have offsets that are not whole minutes.
        for stamp in [
            "1900-01-01T08:05:43+080543", "1900-01-01T08:05:43+08:05:43",
            "1899-12-31T23:59:59-000001", "1899-12-31T18:29:30-05:30:30",
            "1900-01-01T18:00:00+180000", "1899-12-31T06:00:00-18:00:00",
            "1900-01-01T08:00:30.125+08:00:30",
        ] {
            let data = try JSONEncoder().encode(["timestamp": stamp])
            let expected = try foundation.decode(Event.self, from: data).timestamp
            #expect(try pop.decode(Event.self, from: data).timestamp == expected)
            #expect(try PopJSONDocument(data: data).decode(Event.self, using: pop).timestamp == expected)
        }

        let escaped = Data(#""1900-01-01T08:05:43+08:05\u003a43""#.utf8)
        #expect(try pop.decode(Date.self, from: escaped) == Date(timeIntervalSince1970: -2_208_988_800))

        for suffix in ["+18", "-1800", "+18:00", "-180000", "+18:00:00"] {
            let data = try JSONEncoder().encode("2026-01-01T00:00:00" + suffix)
            #expect(try pop.decode(Date.self, from: data) == foundation.decode(Date.self, from: data))
        }
        for suffix in ["+19", "-1801", "+18:01", "-23:59", "+19:00:00", "+08:00:60", "+086000", "-18:00:01", "+180001", "+08:00:0", "+08:xx:30", "+080030x"] {
            let data = try JSONEncoder().encode("2026-01-01T00:00:00" + suffix)
            #expect(throws: DecodingError.self) { _ = try pop.decode(Date.self, from: data) }
        }
    }

    @Test func pureSwiftBase64FastPathMatchesFoundationAcrossAllBytePatterns() throws {
        let popEnc = PopJSONEncoder()
        var popEncSlash = PopJSONEncoder(); popEncSlash.outputFormatting = [.escapeSlashes]
        let popDec = PopJSONDecoder()
        let foundEnc = JSONEncoder() // escapes '/' by default
        let foundEncRaw = JSONEncoder(); foundEncRaw.outputFormatting = [.withoutEscapingSlashes]
        let foundDec = JSONDecoder()

        let lengths = [0, 1, 2, 3, 4, 5, 6, 15, 16, 17, 63, 64, 65, 255, 256, 257, 1024]
        for len in lengths {
            var bytes = [UInt8](repeating: 0, count: len)
            for i in 0..<len {
                bytes[i] = UInt8((i * 37 + 0xFB) & 0xFF) // ensures '+', '/', '=', and all byte values occur
            }
            let payload = Data(bytes)

            let popRaw = try popEnc.encode(payload)
            let foundRaw = try foundEncRaw.encode(payload)
            #expect(popRaw == foundRaw, "Base64 raw mismatch for len=\(len)")

            let popEsc = try popEncSlash.encode(payload)
            let foundEsc = try foundEnc.encode(payload)
            #expect(popEsc == foundEsc, "Base64 escapeSlashes mismatch for len=\(len)")

            #expect(try popDec.decode(Data.self, from: popRaw) == payload)
            #expect(try popDec.decode(Data.self, from: popEsc) == payload)
            #expect(try popDec.decode(Data.self, from: foundEsc) == payload)
            #expect(try foundDec.decode(Data.self, from: popRaw) == payload)
            #expect(try foundDec.decode(Data.self, from: popEsc) == payload)
        }

        // Strict RFC 4648 rejection of malformed Base64.
        let invalidBase64 = [
            "Zg", "Zg=", "A===", "====", "Zg===", "Zm9v====",
            "Zg==Zg==", "AA=A", "Zm9v\\n", "Zm 9v", "Zm-v", "Zm_v", "!!!=",
        ]
        for bad in invalidBase64 {
            #expect(throws: DecodingError.self, "Expected invalid Base64 rejection for \(bad)") {
                _ = try popDec.decode(Data.self, from: Data("\"\(bad)\"".utf8))
            }
        }
    }

    @Test func customDateAndDataStrategiesHandleObjectsNullsAndRollback() throws {
        struct CustomHolder: Codable, Equatable {
            let createdAt: Date
            let optionalDate: Date?
            let rawBytes: Data
            let optionalBytes: Data?
        }

        enum DateObjKey: String, CodingKey { case unixSeconds, tagName }

        var enc = PopJSONEncoder()
        enc.keyEncodingStrategy = .convertToSnakeCase
        enc.dateEncodingStrategy = .custom { date, encoder in
            var c = encoder.container(keyedBy: DateObjKey.self)
            try c.encode(Int64(date.timeIntervalSince1970), forKey: .unixSeconds)
            try c.encode("custom", forKey: .tagName)
        }
        enc.dataEncodingStrategy = .custom { data, encoder in
            var c = encoder.singleValueContainer()
            let hex = data.map { String(format: "%02x", $0) }.joined()
            try c.encode(hex)
        }

        var dec = PopJSONDecoder()
        dec.keyDecodingStrategy = .convertFromSnakeCase
        dec.dateDecodingStrategy = .custom { decoder in
            let c = try decoder.container(keyedBy: DateObjKey.self)
            let secs = try c.decode(Int64.self, forKey: .unixSeconds)
            return Date(timeIntervalSince1970: Double(secs))
        }
        dec.dataDecodingStrategy = .custom { decoder in
            let hex = try decoder.singleValueContainer().decode(String.self)
            var out = Data()
            var idx = hex.startIndex
            while idx < hex.endIndex {
                let next = hex.index(idx, offsetBy: 2)
                let byte = UInt8(hex[idx..<next], radix: 16)!
                out.append(byte)
                idx = next
            }
            return out
        }

        let item = CustomHolder(
            createdAt: Date(timeIntervalSince1970: 1_760_000_000),
            optionalDate: nil,
            rawBytes: Data([0xDE, 0xAD, 0xBE, 0xEF]),
            optionalBytes: nil
        )
        let encoded = try enc.encode(item)
        let tree = try JSONValue.decode(from: encoded)
        // Custom Date closure inherits enclosing keyEncodingStrategy!
        #expect(tree["created_at"]?["unix_seconds"] == .number(1_760_000_000))
        #expect(tree["created_at"]?["tag_name"] == .string("custom"))
        #expect(tree["raw_bytes"] == .string("deadbeef"))

        let decoded = try dec.decode(CustomHolder.self, from: encoded)
        #expect(decoded == item)

        // Explicit JSON null for optional Date?/Data? returns nil without invoking .custom.
        let withNulls = Data(#"{"created_at":{"unix_seconds":100,"tag_name":"ok"},"optional_date":null,"raw_bytes":"0102","optional_bytes":null}"#.utf8)
        let decodedNulls = try dec.decode(CustomHolder.self, from: withNulls)
        #expect(decodedNulls.optionalDate == nil)
        #expect(decodedNulls.optionalBytes == nil)

        // Non-optional Date with JSON null DOES invoke .custom (matching Foundation).
        var nullCustomDec = PopJSONDecoder()
        nullCustomDec.dateDecodingStrategy = .custom { decoder in
            let sv = try decoder.singleValueContainer()
            if sv.decodeNil() {
                return Date(timeIntervalSince1970: 12345)
            }
            return Date(timeIntervalSince1970: try sv.decode(Double.self))
        }
        #expect(try nullCustomDec.decode(Date.self, from: Data("null".utf8)) == Date(timeIntervalSince1970: 12345))

        // Empty custom Date/Data encoding closure emits "{}" (both top-level and nested, matching Foundation).
        var emptyCustomEnc = PopJSONEncoder()
        emptyCustomEnc.dateEncodingStrategy = .custom { _, _ in }
        emptyCustomEnc.dataEncodingStrategy = .custom { _, _ in }
        #expect(String(decoding: try emptyCustomEnc.encode(Date()), as: UTF8.self) == "{}")
        #expect(String(decoding: try emptyCustomEnc.encode(["d": Date()]), as: UTF8.self) == #"{"d":{}}"#)
        #expect(String(decoding: try emptyCustomEnc.encode(Data([1, 2])), as: UTF8.self) == "{}")

        // Throwing custom closure rolls back cleanly without corrupting enclosing JSON.
        struct CustomError: Error {}
        var throwEnc = PopJSONEncoder()
        throwEnc.dateEncodingStrategy = .custom { _, _ in throw CustomError() }
        struct RecoverDate: Encodable {
            enum K: String, CodingKey { case d, ok }
            func encode(to encoder: Encoder) throws {
                var c = encoder.container(keyedBy: K.self)
                do { try c.encode(Date(), forKey: .d) }
                catch { try c.encodeNil(forKey: .d) }
                try c.encode(true, forKey: .ok)
            }
        }
        #expect(String(decoding: try throwEnc.encode(RecoverDate()), as: UTF8.self) == #"{"d":null,"ok":true}"#)
    }

    // MARK: - userInfo Propagation & Strict Sendable Concurrency

    @Test func userInfoPropagatesAcrossAllContainersAndSuperDecoders() async throws {
        struct InfoChild: Codable, Equatable {
            let label: String
            let value: Int

            enum K: String, CodingKey { case label, value }

            init(label: String, value: Int) { self.label = label; self.value = value }

            func encode(to encoder: Encoder) throws {
                let prefix = encoder.userInfo[PopJSONStrategiesAndFormattingTests.prefixKey] as? String ?? ""
                let mult = encoder.userInfo[PopJSONStrategiesAndFormattingTests.multiplierKey] as? Int ?? 1
                var c = encoder.container(keyedBy: K.self)
                try c.encode(prefix + label, forKey: .label)
                try c.encode(value * mult, forKey: .value)
            }

            init(from decoder: Decoder) throws {
                let prefix = decoder.userInfo[PopJSONStrategiesAndFormattingTests.prefixKey] as? String ?? ""
                let mult = decoder.userInfo[PopJSONStrategiesAndFormattingTests.multiplierKey] as? Int ?? 1
                let c = try decoder.container(keyedBy: K.self)
                let rawLabel = try c.decode(String.self, forKey: .label)
                label = rawLabel.hasPrefix(prefix) ? String(rawLabel.dropFirst(prefix.count)) : rawLabel
                value = try c.decode(Int.self, forKey: .value) / mult
            }
        }

        struct MissingSuperUserInfoProbe: Decodable {
            let sawPrefix: String?
            enum K: String, CodingKey { case x }
            init(from decoder: Decoder) throws {
                let c = try decoder.container(keyedBy: K.self)
                let sup = try c.superDecoder()
                sawPrefix = sup.userInfo[PopJSONStrategiesAndFormattingTests.prefixKey] as? String
            }
        }

        struct InfoEnvelope: Codable, Equatable {
            let child: InfoChild
            let list: [InfoChild]
            let dict: [String: InfoChild]
            let date: Date
        }

        var enc = PopJSONEncoder()
        enc.userInfo[Self.prefixKey] = "env:"
        enc.userInfo[Self.multiplierKey] = 10
        enc.dateEncodingStrategy = .custom { date, encoder in
            let mult = encoder.userInfo[PopJSONStrategiesAndFormattingTests.multiplierKey] as? Int ?? 1
            var c = encoder.singleValueContainer()
            try c.encode(Int(date.timeIntervalSince1970) * mult)
        }

        var dec = PopJSONDecoder()
        dec.userInfo[Self.prefixKey] = "env:"
        dec.userInfo[Self.multiplierKey] = 10
        dec.dateDecodingStrategy = .custom { decoder in
            let mult = decoder.userInfo[PopJSONStrategiesAndFormattingTests.multiplierKey] as? Int ?? 1
            let raw = try decoder.singleValueContainer().decode(Int.self)
            return Date(timeIntervalSince1970: Double(raw / mult))
        }

        let env = InfoEnvelope(
            child: InfoChild(label: "root", value: 3),
            list: [InfoChild(label: "item", value: 4)],
            dict: ["k": InfoChild(label: "mapped", value: 5)],
            date: Date(timeIntervalSince1970: 1000)
        )

        let data = try enc.encode(env)
        let tree = try JSONValue.decode(from: data)
        #expect(tree["child"]?["label"] == .string("env:root"))
        #expect(tree["child"]?["value"] == .number(30))
        #expect(tree["date"] == .number(10000))
        #expect(try dec.decode(InfoEnvelope.self, from: data) == env)

        // Missing superDecoder() (PopNullDecoder) also preserves userInfo!
        let missingSuper = try dec.decode(MissingSuperUserInfoProbe.self, from: Data(#"{"x":1}"#.utf8))
        #expect(missingSuper.sawPrefix == "env:")

        // Compile-time Sendable check & concurrent TaskGroup sharing of configured encoder/decoder.
        func requireSendable<T: Sendable>(_: T) {}
        requireSendable(enc)
        requireSendable(dec)
        requireSendable(enc.keyEncodingStrategy)
        requireSendable(dec.keyDecodingStrategy)
        requireSendable(enc.nonConformingFloatEncodingStrategy)
        requireSendable(dec.nonConformingFloatDecodingStrategy)
        requireSendable(enc.outputFormatting)

        let sharedEnc = enc
        let sharedDec = dec
        try await withThrowingTaskGroup(of: InfoEnvelope.self) { group in
            for _ in 0..<8 {
                group.addTask {
                    let bytes = try sharedEnc.encode(env)
                    return try sharedDec.decode(InfoEnvelope.self, from: bytes)
                }
            }
            for try await decoded in group {
                #expect(decoded == env)
            }
        }
    }

    @Test func strategyMutationLifecycleResetSuperAndNonStringDictionaries() throws {
        // 1. Value semantics & full option lifecycle (default -> rare -> mutated -> reset -> default).
        struct SimplePair: Codable, Equatable {
            let firstName: String
            let createdAt: Date
            let payload: Data
            let ratio: Double
        }
        let sample = SimplePair(
            firstName: "Ada",
            createdAt: Date(timeIntervalSince1970: 1_760_000_000),
            payload: Data([1, 2, 3]),
            ratio: 1.5
        )

        var enc = PopJSONEncoder()
        enc.dateEncodingStrategy = .custom { _, e in
            var c = e.singleValueContainer()
            try c.encode("custom-date")
        }
        enc.dataEncodingStrategy = .custom { _, e in
            var c = e.singleValueContainer()
            try c.encode("custom-data")
        }
        enc.keyEncodingStrategy = .convertToSnakeCase
        enc.nonConformingFloatEncodingStrategy = .convertToString(positiveInfinity: "+INF", negativeInfinity: "-INF", nan: "NaN")
        enc.userInfo[Self.prefixKey] = "v1"

        // Value copy keeps its original rare options even after mutating original back to defaults.
        let frozenEnc = enc
        enc.dateEncodingStrategy = .iso8601
        enc.dataEncodingStrategy = .base64
        enc.keyEncodingStrategy = .useDefaultKeys
        enc.nonConformingFloatEncodingStrategy = .throw
        enc.userInfo = [:]

        let frozenTree = try JSONValue.decode(from: try frozenEnc.encode(sample))
        #expect(frozenTree["first_name"] == .string("Ada"))
        #expect(frozenTree["created_at"] == .string("custom-date"))
        #expect(frozenTree["payload"] == .string("custom-data"))

        let resetData = try enc.encode(sample)
        let resetTree = try JSONValue.decode(from: resetData)
        #expect(resetTree["firstName"] == .string("Ada"))
        #expect(resetTree["createdAt"] == .string("2025-10-09T08:53:20Z"))
        #expect(resetTree["payload"] == .string("AQID"))
        #expect(enc.userInfo.isEmpty)

        var dec = PopJSONDecoder()
        dec.dateDecodingStrategy = .custom { _ in Date(timeIntervalSince1970: 42) }
        dec.dataDecodingStrategy = .custom { _ in Data([9]) }
        dec.keyDecodingStrategy = .convertFromSnakeCase
        dec.nonConformingFloatDecodingStrategy = .convertFromString(positiveInfinity: "+INF", negativeInfinity: "-INF", nan: "NaN")
        dec.userInfo[Self.prefixKey] = "v1"

        let frozenDec = dec
        dec.dateDecodingStrategy = .iso8601
        dec.dataDecodingStrategy = .base64
        dec.keyDecodingStrategy = .useDefaultKeys
        dec.nonConformingFloatDecodingStrategy = .throw
        dec.userInfo = [:]

        let frozenDecoded = try frozenDec.decode(SimplePair.self, from: try frozenEnc.encode(sample))
        #expect(frozenDecoded.createdAt == Date(timeIntervalSince1970: 42))
        #expect(frozenDecoded.payload == Data([9]))
        #expect(try dec.decode(SimplePair.self, from: resetData) == sample)
        #expect(dec.userInfo.isEmpty)

        // 2. Dictionary key exemption matches Foundation: only Dictionary<String, _> is exempt,
        //    while CodingKeyRepresentable and Int dictionaries apply key strategies.
        struct Inner: Codable, Equatable { let firstName: String }
        enum TagKey: String, Codable, CodingKeyRepresentable, Hashable { case userTag = "userTag" }

        var snakeEnc = PopJSONEncoder(); snakeEnc.keyEncodingStrategy = .convertToSnakeCase
        var snakeDec = PopJSONDecoder(); snakeDec.keyDecodingStrategy = .convertFromSnakeCase
        let foundSnakeEnc = JSONEncoder(); foundSnakeEnc.keyEncodingStrategy = .convertToSnakeCase

        let tagDict: [TagKey: Inner] = [.userTag: Inner(firstName: "A")]
        let tagPopData = try snakeEnc.encode(tagDict)
        let tagFoundData = try foundSnakeEnc.encode(tagDict)
        #expect(tagPopData == tagFoundData)
        #expect(try snakeDec.decode([TagKey: Inner].self, from: tagPopData) == tagDict)

        struct KeyBox: CodingKey {
            let stringValue: String; let intValue: Int?
            init(stringValue: String) { self.stringValue = stringValue; self.intValue = nil }
            init?(intValue: Int) { self.stringValue = "\(intValue)"; self.intValue = intValue }
        }
        var prefixEnc = PopJSONEncoder()
        prefixEnc.keyEncodingStrategy = .custom { path in KeyBox(stringValue: "p_" + path.last!.stringValue) }
        var prefixDec = PopJSONDecoder()
        prefixDec.keyDecodingStrategy = .custom { path in
            let s = path.last!.stringValue
            return KeyBox(stringValue: s.hasPrefix("p_") ? String(s.dropFirst(2)) : s)
        }
        let intDict: [Int: Inner] = [1: Inner(firstName: "B")]
        let intEncoded = try prefixEnc.encode(intDict)
        let intTree = try JSONValue.decode(from: intEncoded)
        #expect(intTree["p_1"]?["p_firstName"] == .string("B"))
        #expect(try prefixDec.decode([Int: Inner].self, from: intEncoded) == intDict)

        // 3. Default superEncoder() / superDecoder() ("super" key) under .custom key strategies.
        struct SuperRoundTrip: Codable, Equatable {
            let baseVal: Int
            let subVal: String
            enum K: String, CodingKey { case subVal }
            init(baseVal: Int, subVal: String) { self.baseVal = baseVal; self.subVal = subVal }
            func encode(to encoder: Encoder) throws {
                var c = encoder.container(keyedBy: K.self)
                try c.encode(subVal, forKey: .subVal)
                var s = c.superEncoder().singleValueContainer()
                try s.encode(baseVal)
            }
            init(from decoder: Decoder) throws {
                let c = try decoder.container(keyedBy: K.self)
                subVal = try c.decode(String.self, forKey: .subVal)
                baseVal = try Int(from: c.superDecoder())
            }
        }
        let supVal = SuperRoundTrip(baseVal: 77, subVal: "ok")
        let supData = try prefixEnc.encode(supVal)
        let supTree = try JSONValue.decode(from: supData)
        #expect(supTree["p_super"] == .number(77))
        #expect(supTree["p_subVal"] == .string("ok"))
        #expect(try prefixDec.decode(SuperRoundTrip.self, from: supData) == supVal)

        // 4. Date decoding with .secondsSince1970 + nonConformingFloatDecodingStrategy.
        var infDateDec = PopJSONDecoder()
        infDateDec.dateDecodingStrategy = .secondsSince1970
        infDateDec.nonConformingFloatDecodingStrategy = .convertFromString(
            positiveInfinity: "+INF",
            negativeInfinity: "-INF",
            nan: "NaN"
        )
        let infDate = try infDateDec.decode(Date.self, from: Data(#""+INF""#.utf8))
        #expect(infDate.timeIntervalSince1970 == .infinity)

        // 5. Formatter edge cases: top-level scalars/empty containers & >256-byte escaped keys under .sortedKeys.
        var fmtEnc = PopJSONEncoder()
        fmtEnc.outputFormatting = [.sortedKeys, .prettyPrinted, .newlineAtEnd, .escapeUnicode]
        #expect(String(decoding: try fmtEnc.encode(42), as: UTF8.self) == "42\n")
        #expect(String(decoding: try fmtEnc.encode([String: Int]()), as: UTF8.self) == "{}\n")
        #expect(String(decoding: try fmtEnc.encode([Int]()), as: UTF8.self) == "[]\n")

        let longPrefix = String(repeating: "k", count: 270)
        let longEscapedDict: [String: Int] = [
            longPrefix + "🚀b": 2,
            longPrefix + "🚀a": 1,
            longPrefix + "plain": 0,
        ]
        let popLongSorted = try fmtEnc.encode(longEscapedDict)
        #expect(popLongSorted.allSatisfy { $0 < 0x80 })
        let popLongText = String(decoding: popLongSorted, as: UTF8.self)
        let idxPlain = try #require(popLongText.range(of: "plain")?.lowerBound)
        let idxA = try #require(popLongText.range(of: "\\ud83d\\ude80a")?.lowerBound)
        let idxB = try #require(popLongText.range(of: "\\ud83d\\ude80b")?.lowerBound)
        #expect(idxPlain < idxA && idxA < idxB)
        #expect(try PopJSONDecoder().decode([String: Int].self, from: popLongSorted) == longEscapedDict)
    }
}
