import XCTest
@testable import YabCoreClient
final class ProtocolTests: XCTestCase {
    func testJSONRoundTripPreservesBooleanNullAndUnicode() throws {
        let value: JSONValue = .object(["bool": .bool(true), "null": .null,
            "text": .string("a\n\"日本語"), "array": .array([.number(42), .object([:])])])
        XCTAssertEqual(try JSONDecoder().decode(JSONValue.self, from: JSONEncoder().encode(value)), value)
    }
    func testRejectsNonJSONNumbers() {
        XCTAssertThrowsError(try JSONEncoder().encode(JSONValue.number(.nan)))
        XCTAssertThrowsError(try JSONEncoder().encode(JSONValue.number(.infinity)))
    }
    func testRequestFramingDoesNotInjectLines() throws {
        let data = try JSONEncoder().encode(Request(id: "1", method: "script.evaluate", params: ["function": .string("a\nb")]))
        XCTAssertFalse(data.contains(10))
        let object = try JSONSerialization.jsonObject(with: data) as! [String: Any]
        XCTAssertEqual(object["v"] as? Int, 1)
    }
    /// The wire's envelope, read without Codable, reads as JSONDecoder did.
    func testEnvelopeReadsAsJSONDecoderDid() throws {
        let lines = [
            #"{"v":1,"event":"page.state","params":{"tab":"tab-1","loading":true,"progress":0.5,"title":"日本語","list":[1,false,null,{"a":"b"}],"none":null}}"#,
            #"{"v":1,"id":"r1","result":{"n":42,"ok":true}}"#,
            #"{"v":1,"id":"r2","error":{"message":"no"}}"#,
            #"{"v":1,"id":"r3","result":[]}"#,
            #"{"v":1,"id":"r4","result":0,"params":null}"#,
        ]
        for line in lines {
            let data = Data(line.utf8)
            let fast = try Envelope(wire: data), slow = try JSONDecoder().decode(Envelope.self, from: data)
            XCTAssertEqual(fast.v, slow.v); XCTAssertEqual(fast.id, slow.id); XCTAssertEqual(fast.event, slow.event)
            XCTAssertEqual(fast.params, slow.params); XCTAssertEqual(fast.result, slow.result); XCTAssertEqual(fast.error, slow.error)
        }
        // A boolean is never a number, nor a number a boolean.
        let flags = try Envelope(wire: Data(#"{"v":1,"id":"x","result":[true,1,0,false]}"#.utf8))
        XCTAssertEqual(flags.result, .array([.bool(true), .number(1), .number(0), .bool(false)]))
        for bad in [#"{"v":true,"id":"x"}"#, #"{"v":1,"id":7}"#, #"{"v":1,"params":[]}"#, #"[1]"#, #"{"id":"x"}"#] {
            XCTAssertThrowsError(try Envelope(wire: Data(bad.utf8)), bad)
        }
    }
    func testFoundationRoundTrip() throws {
        let value: JSONValue = .object(["bool": .bool(false), "n": .number(2), "s": .string("x"), "a": .array([.null, .number(1.5)])])
        let object = try XCTUnwrap(value.foundation as? [String: Any])
        XCTAssertEqual(object["n"] as? Int, 2)
        XCTAssertEqual(object["bool"] as? Bool, false)
        XCTAssertEqual(JSONValue(foundation: value.foundation), value)
        let serialized = try JSONSerialization.jsonObject(with: JSONEncoder().encode(value))
        XCTAssertEqual(JSONValue(foundation: serialized), value)
        XCTAssertNil(JSONValue(foundation: Date()))
    }
    /// A set asked about again is known without encoding it again.
    func testScriptBundleIdentityIsRemembered() throws {
        let bundles = ScriptBundles()
        let one: JSONValue = .array([.object(["source": .string("a()"), "world": .string("w")])])
        let two: JSONValue = .array([.object(["source": .string("b()"), "world": .string("w")])])
        let first = try bundles.identity(of: one)
        XCTAssertEqual(first, try ScriptBundles.identity(one))
        XCTAssertEqual(try bundles.identity(of: two), try ScriptBundles.identity(two))
        XCTAssertEqual(try bundles.identity(of: one), first)
        XCTAssertNotEqual(first, try bundles.identity(of: two))
    }
}
