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
}
