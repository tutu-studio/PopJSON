#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
#endif
import Testing
import PopJSON

@Suite("FoundationEssentialsConsumer")
struct PopJSONFoundationEssentialsTests {
    private struct Payload: Codable, Equatable {
        let title: String
        let createdAt: Date
        let binary: Data
        let homepage: URL
        let amount: Decimal
    }

    @Test func publicAPIsWorkWithoutFullFoundationImport() throws {
        let expected = Payload(
            title: "PopJSON",
            createdAt: Date(timeIntervalSince1970: 1_760_000_000),
            binary: Data([0x00, 0x01, 0xFE, 0xFF]),
            homepage: try #require(URL(string: "https://popagent.ai/json")),
            amount: try #require(Decimal(string: "12345678901234567890.12345", locale: Locale(identifier: "en_US_POSIX")))
        )

        var encoder = PopJSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.indentationTwoSpaces, .sortedKeys, .newlineAtEnd]

        var decoder = PopJSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        decoder.dateDecodingStrategy = .iso8601

        let encoded = try encoder.encode(expected)
        let decoded = try decoder.decode(Payload.self, from: encoded)
        #expect(decoded == expected)

        // PopJSONDocument lazy DOM, Decimal accessor, compactJSONData, and zero-reparse subtree decode
        let doc = try PopJSONDocument(data: encoded)
        #expect(doc["amount"]?.decimalValue == expected.amount)
        #expect(doc["title"]?.utf8Equals("PopJSON") == true)
        #expect(try doc.decode(Payload.self, using: decoder) == expected)

        let compact = doc.compactJSONData()
        #expect(try decoder.decode(Payload.self, from: compact) == expected)

        let formatted = doc.formattedJSONData(options: [.indentationTwoSpaces, .sortedKeys, .newlineAtEnd])
        #expect(formatted == encoded)

        // ISO-8601 fallback path (week-date or pre-1583 date via Date.ISO8601FormatStyle)
        let earlyJSON = Data(#""1500-01-01T00:00:00Z""#.utf8)
        let earlyDate = try decoder.decode(Date.self, from: earlyJSON)
        #expect(earlyDate < Date(timeIntervalSince1970: 0))

        // Opt-in JSON5 decoding + PopJSONDocument
        let json5 = #"""
        {
          // JSON5 input consumed with FoundationEssentials-only imports
          title: 'PopJSON',
          created_at: '2025-10-09T08:53:20Z',
          binary: 'AAH+/w==',
          homepage: 'https://popagent.ai/json',
          amount: 12345678901234567890.12345,
        }
        """#
        decoder.allowsJSON5 = true
        let fromJSON5 = try decoder.decode(Payload.self, from: Data(json5.utf8))
        #expect(fromJSON5 == expected)
        let json5Doc = try PopJSONDocument(utf8: json5, allowsJSON5: true)
        #expect(json5Doc["amount"]?.decimalValue == expected.amount)

        decoder.assumesTopLevelDictionary = true
        let fragment = Data("id: 42 // end".utf8)
        #expect(try decoder.decode([String: Int].self, from: fragment) == ["id": 42])

        // DirectJSONWriter, DirectJSONParser, and JSONValueEncoder/JSONValueDecoder
        let writer = DirectJSONWriter()
        writer.writeRawASCII("{\"ok\":")
        writer.writeBool(true)
        writer.writeRawASCII(",\"raw\":")
        writer.writeRawJSON(Data("[1,2]".utf8))
        writer.writeRawASCII(",\"doc\":")
        writer.writeDocument(doc)
        writer.writeByte(0x7D)
        let directData = writer.finishData()
        let directDoc = try PopJSONDocument(data: directData)
        #expect(directDoc["ok"]?.boolValue == true)
        #expect(directDoc["raw"]?[1]?.intValue == 2)
        #expect(directDoc["doc"]?["amount"]?.decimalValue == expected.amount)

        let ast = try JSONValueEncoder().encode(expected)
        let roundTripped = try JSONValueDecoder().decode(Payload.self, from: ast)
        #expect(roundTripped.title == expected.title)
        #expect(roundTripped.binary == expected.binary)
        #expect(roundTripped.homepage == expected.homepage)
    }
}
