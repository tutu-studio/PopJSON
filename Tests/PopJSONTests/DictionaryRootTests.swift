import Foundation
import PopJSON
import Testing

@Suite struct DictionaryRootTests {
    @Test func optInOnlyAndObjectRootRequired() throws {
        var pop = PopJSONDecoder()
        let input = Data(#""name":"Ada""#.utf8)
        #expect(!pop.assumesTopLevelDictionary)
        #expect(throws: DirectJSONError.self) { _ = try pop.decode([String: String].self, from: input) }
        pop.assumesTopLevelDictionary = true
        let foundation = JSONDecoder()
        foundation.assumesTopLevelDictionary = true
        for raw in ["", "   ", "{}", #""name":"Ada""#, #" {"name":"Ada"} "#, #""name":"Ada","name":"Bea""#] {
            let data = Data(raw.utf8)
            let expected = try foundation.decode([String: String].self, from: data)
            #expect(try pop.decode([String: String].self, from: data) == expected)
        }
        for raw in ["[]", "true", "42", "null", "}", "{", "a:1", #""a":1}"#, #""a":1,"#, #""a":{"b":1"#, #"{"a":1} extra"#] {
            #expect(throws: DirectJSONError.self) { _ = try pop.decode(JSONValue.self, from: Data(raw.utf8)) }
        }
        pop.assumesTopLevelDictionary = false
        #expect(try pop.decode([Int].self, from: Data("[42]".utf8)) == [42])
    }

    @Test func allRootTypesRespectSyntaxAndMode() throws {
        var pop = PopJSONDecoder()
        pop.assumesTopLevelDictionary = true
        for json5 in [false, true] {
            pop.allowsJSON5 = json5
            #expect(try pop.decode(JSONValue.self, from: Data()) == .object([:]))
            #expect(try pop.decode([String: JSONValue].self, from: Data()) == [:])
            #expect(throws: DirectJSONError.self) { _ = try pop.decode([JSONValue].self, from: Data("[1]".utf8)) }
            #expect(throws: DirectJSONError.self) { _ = try pop.decode([Int].self, from: Data("[1]".utf8)) }
            #expect(throws: DirectJSONError.self) { _ = try pop.decode(Int.self, from: Data("42".utf8)) }
            for raw in ["\u{FEFF}{\"id\":1}", "\u{FEFF}\"id\":1", #""id":1,"#, #"{"id":1,}"#] {
                let data = Data(raw.utf8)
                if json5 {
                    #expect(try pop.decode([String: Int].self, from: data) == ["id": 1])
                } else {
                    #expect(throws: DirectJSONError.self) { _ = try pop.decode(JSONValue.self, from: data) }
                }
            }
        }
    }

    @Test func strategyAndTreePaths() throws {
        struct Record: Decodable, Equatable { let eventTime: Date; let rawMap: [String: Int] }
        var pop = PopJSONDecoder()
        pop.assumesTopLevelDictionary = true
        pop.keyDecodingStrategy = .convertFromSnakeCase
        pop.dateDecodingStrategy = .iso8601
        let data = Data(#""event_time":"1970-01-01T00:00:00Z","raw_map":{"key_name":7},"x":1,"x":2"#.utf8)
        let expected = Record(eventTime: Date(timeIntervalSince1970: 0), rawMap: ["key_name": 7])
        #expect(try pop.decode(Record.self, from: data) == expected)
        #expect(try pop.decode(JSONValue.self, from: data)["x"] == .number(1))
        #expect(try pop.decode([String: JSONValue].self, from: data)["x"] == .number(1))
        let doc = try PopJSONDocument(data: Data(#"{"n":7}"#.utf8))
        #expect(try doc["n"]?.decode(Int.self, using: pop) == 7)
    }

    @Test func json5CommentsAndFragments() throws {
        var pop = PopJSONDecoder()
        pop.assumesTopLevelDictionary = true
        pop.allowsJSON5 = true
        let foundation = JSONDecoder()
        foundation.assumesTopLevelDictionary = true
        foundation.allowsJSON5 = true
        for raw in ["", "// comment", "/* c */ { a:1, }", "a:1 // tail", "/* hello */ a:1, b:2, // tail", "'a':1, a:2", "\u{FEFF} a:1"] {
            let data = Data(raw.utf8)
            let expected = try foundation.decode([String: Int].self, from: data)
            #expect(try pop.decode([String: Int].self, from: data) == expected)
        }
        for raw in ["a:1}", "a:{x:1", "a:1,,", "a:1 /*", "[1]", "42", "/* c */ { a:1"] {
            #expect(throws: DirectJSONError.self) { _ = try pop.decode(JSONValue.self, from: Data(raw.utf8)) }
        }
    }

    @Test func implicitObjectCountsTowardsDepth() throws {
        var pop = PopJSONDecoder()
        pop.assumesTopLevelDictionary = true
        for json5 in [true, false] {
            pop.allowsJSON5 = json5
            pop.maxDepth = 1
            #expect(try pop.decode([String: Int].self, from: Data(#""id":42"#.utf8)) == ["id":42])
            #expect(throws: DirectJSONError.depthLimitExceeded) {
                _ = try pop.decode(JSONValue.self, from: Data(#""a":{"b":1}"#.utf8))
            }
            pop.maxDepth = 0
            #expect(throws: DirectJSONError.depthLimitExceeded) {
                _ = try pop.decode(JSONValue.self, from: Data())
            }
        }
    }
}
