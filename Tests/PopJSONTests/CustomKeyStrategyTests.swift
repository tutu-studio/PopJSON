import Foundation
import Testing
import PopJSON

@Suite struct CustomKeyStrategyTests {
    private struct Item: Codable, Equatable {
        let userId: Int?
    }

    private struct Catalog: Codable, Equatable {
        let featured: Item
        let products: [String: Item]?
        let rows: [Item]
        enum CodingKeys: String, CodingKey { case featured, products, rows }
    }

    @Test func decodingPreservesTheModelsParentKey() throws {
        // The transform receives raw JSON keys but ancestors are the keys the model used.
        let transform: @Sendable ([any CodingKey]) -> any CodingKey = { path in
            if path.first is Catalog.CodingKeys, path.last?.stringValue == "user_id" {
                return Name(stringValue: "userId")
            }
            return path.last!
        }
        let data = Data(#"{"featured":{"user_id":1},"products":{"sku":{"user_id":2}},"rows":[{"user_id":3}]}"#.utf8)
        let foundation = JSONDecoder()
        foundation.keyDecodingStrategy = .custom(transform)
        let expected = try foundation.decode(Catalog.self, from: data)
        #expect(expected == Catalog(featured: Item(userId: 1), products: ["sku": Item(userId: 2)], rows: [Item(userId: 3)]))

        var decoder = PopJSONDecoder()
        decoder.keyDecodingStrategy = .custom(transform)
        #expect(try decoder.decode(Catalog.self, from: data) == expected)
        #expect(try PopJSONDocument(data: data).decode(Catalog.self, using: decoder) == expected)
        decoder.assumesTopLevelDictionary = true
        let fragment = Data(data.dropFirst().dropLast())
        #expect(try decoder.decode(Catalog.self, from: fragment) == expected)
        decoder.allowsJSON5 = true
        #expect(try decoder.decode(Catalog.self, from: data) == expected)
    }

    @Test func decodingKeepsOverlappingContainerPathsIndependent() throws {
        struct Branches: Decodable, Equatable {
            enum Key: String, CodingKey { case first, second, items, inherited }
            let values: [Int?]

            init(from decoder: Decoder) throws {
                let root = try decoder.container(keyedBy: Key.self)
                let first = try root.nestedContainer(keyedBy: Key.self, forKey: .first)
                let second = try root.nestedContainer(keyedBy: Key.self, forKey: .second)
                var items = try root.nestedUnkeyedContainer(forKey: .items)
                let inherited = try root.superDecoder(forKey: .inherited)
                values = try [
                    first.decode(Item.self, forKey: .items).userId,
                    second.decode(Item.self, forKey: .items).userId,
                    items.decode(Item.self).userId,
                    Item(from: inherited).userId,
                    Item(from: root.superDecoder()).userId,
                ]
            }
        }
        let data = Data("""
        {"first":{"items":{"first_id":1}},"second":{"items":{"second_id":2}},
         "items":[{"items_id":3}],"inherited":{"inherited_id":4},"base":{"base_id":5}}
        """.utf8)
        let transform: @Sendable ([any CodingKey]) -> any CodingKey = { path in
            if path.last?.stringValue == "base" { return Name(stringValue: "super", intValue: 999) }
            if path.first?.stringValue == "super", path.first?.intValue == nil, path.last?.stringValue == "base_id" {
                return Name(stringValue: "userId")
            }
            if let parent = path.first as? Branches.Key, path.last?.stringValue == parent.rawValue + "_id" {
                return Name(stringValue: "userId")
            }
            return path.last!
        }
        let foundation = JSONDecoder()
        foundation.keyDecodingStrategy = .custom(transform)
        let expected = try foundation.decode(Branches.self, from: data)
        #expect(expected.values == [1, 2, 3, 4, 5])
        var decoder = PopJSONDecoder()
        decoder.keyDecodingStrategy = .custom(transform)
        #expect(try decoder.decode(Branches.self, from: data) == expected)
    }

    private struct Name: CodingKey {
        let stringValue: String
        let intValue: Int?
        init(stringValue: String) { self.init(stringValue: stringValue, intValue: nil) }
        init(stringValue: String, intValue: Int?) {
            self.stringValue = stringValue
            self.intValue = intValue
        }
        init?(intValue: Int) { nil }
    }

    @Test func dictionaryKeyStrategyDoesNotShortenOtherEncoderPaths() throws {
        struct Box<T: Encodable>: Encodable { let catalog: [String: T] }
        var encoder = PopJSONEncoder()
        encoder.keyEncodingStrategy = .custom { $0.last! }
        encoder.dateEncodingStrategy = .custom { _, encoder in
            var single = encoder.singleValueContainer()
            try single.encode(encoder.codingPath.map(\.stringValue).joined(separator: "."))
        }
        let data = try encoder.encode(Box(catalog: ["sku": Date(timeIntervalSince1970: 0)]))
        #expect(try JSONValue.decode(from: data)["catalog"]?["sku"] == .string("catalog.sku"))
        do {
            _ = try encoder.encode(Box(catalog: ["sku": Double.nan]))
            Issue.record("Expected a non-finite value error")
        } catch EncodingError.invalidValue(_, let context) {
            #expect(context.codingPath.map(\.stringValue) == ["catalog", "sku"])
        }
    }

    @Test func encodingStringDictionaryValuesMatchesFoundation() throws {
        // Make every ancestor visible in the emitted key, including array indices.
        let transform: @Sendable ([any CodingKey]) -> any CodingKey = { path in
            guard path.last?.stringValue == "userId" else { return path.last! }
            return Name(stringValue: path.map(\.stringValue).joined(separator: "."))
        }
        let foundation = JSONEncoder()
        foundation.keyEncodingStrategy = .custom(transform)
        var encoder = PopJSONEncoder()
        encoder.keyEncodingStrategy = .custom(transform)
        func compare<T: Encodable>(_ value: T) throws {
            let expected = try JSONValue.decode(from: foundation.encode(value))
            let actual = try JSONValue.decode(from: encoder.encode(value))
            #expect(actual == expected)
        }

        struct Box<T: Encodable>: Encodable { let group: T }
        struct Wrapped<T: Encodable>: Encodable {
            let value: T
            func encode(to encoder: Encoder) throws {
                var single = encoder.singleValueContainer()
                try single.encode(value)
            }
        }
        let item = Item(userId: 1)
        let products = ["sku": item]
        try compare(Catalog(featured: item, products: products, rows: [item]))
        try compare(Box(group: [products]))
        try compare([Box(group: products)])
        try compare(Box(group: ["region": products]))
        try compare(Box(group: [42: item]))
        try compare(Box(group: Wrapped(value: products)))
        try compare(products)
    }
}
